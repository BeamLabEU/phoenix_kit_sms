defmodule PhoenixKitSms.ConcurrencyTest do
  @moduledoc """
  The caps and the dedup key under real concurrency. The sandbox serialises everything on one
  connection, so these tests leave it (`:auto` mode, real commits, several
  connections) and clean up after themselves: every row and setting they write
  is deleted again, the sandbox is switched back to `:manual`.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Notifications.Notification
  alias PhoenixKitSms.{Alerts, Config, Limits, Messages}
  alias PhoenixKitSms.Schemas.Message
  alias PhoenixKitSms.Test.Repo

  @moduletag :concurrency
  @moduletag :integration
  @to "+37299900001"

  setup do
    Sandbox.mode(Repo, :auto)
    cleanup()

    on_exit(fn ->
      cleanup()
      Sandbox.mode(Repo, :manual)
    end)

    :ok
  end

  defp cleanup do
    Repo.delete_all(from(m in Message, where: m.to == ^@to))
    Repo.delete_all(from(m in Message, where: like(m.to, "+3729990001_")))
    Repo.delete_all(from(s in "phoenix_kit_settings", where: like(s.key, "sms_%")))
  end

  defp row!(attrs) do
    %{
      to: @to,
      body: "Tere",
      status: "queued",
      source: "api",
      mode: "live",
      queued_at: DateTime.utc_now()
    }
    |> Map.merge(attrs)
    |> Message.create_changeset()
    |> Repo.insert!()
  end

  defp statuses, do: Repo.all(from(m in Message, where: m.to == ^@to, select: m.status))

  test "a burst of queued messages to one number sends exactly as many as the cap allows" do
    {:ok, _} = Config.put(:limit_user_day, 3)
    rows = for _ <- 1..12, do: row!(%{})

    rows
    |> Task.async_stream(&Limits.check_and_mark_sending/1, max_concurrency: 12, timeout: 30_000)
    |> Stream.run()

    counts = Enum.frequencies(statuses())
    assert counts["sending"] == 3
    assert counts["blocked"] == 9
  end

  # Two numbers, so only the global lock can serialise them. Without it the
  # race is: B counts (the held row A is not counted) and, still uncommitted,
  # sleeps in its update (a trigger of this test); A is released and counts: B is
  # queued as far as A can see, and a queued row behind A is not counted.
  describe "the global cap across numbers" do
    @slow "+37299900012"
    @quick "+37299900011"

    setup do
      Repo.query!("""
      CREATE OR REPLACE FUNCTION pk_sms_race_sleep() RETURNS trigger AS $$
      BEGIN
        IF NEW.status = 'sending' AND NEW."to" = '#{@slow}' THEN PERFORM pg_sleep(0.4); END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!("DROP TRIGGER IF EXISTS pk_sms_race_sleep ON phoenix_kit_sms_messages")

      Repo.query!(
        "CREATE TRIGGER pk_sms_race_sleep BEFORE UPDATE ON phoenix_kit_sms_messages FOR EACH ROW EXECUTE FUNCTION pk_sms_race_sleep()"
      )

      on_exit(fn ->
        Repo.query!("DROP TRIGGER IF EXISTS pk_sms_race_sleep ON phoenix_kit_sms_messages")
        Repo.query!("DROP FUNCTION IF EXISTS pk_sms_race_sleep()")
        Repo.delete_all(from(m in Message, where: m.to in [^@slow, ^@quick]))
      end)

      {:ok, _} = Config.put(:limit_user_day, 1_000)
      {:ok, _} = Config.put(:limit_global_day, 1)
      :ok
    end

    test "a held row released while another number's send is in flight cannot take the cap too" do
      Repo.delete_all(from(m in Message, where: m.to in [^@slow, ^@quick]))
      older = row!(%{to: @quick, status: "held"})
      newer = row!(%{to: @slow})

      in_flight = Task.async(fn -> Limits.check_and_mark_sending(newer) end)
      await_sleeping!()

      {:ok, queued} = Messages.transition(older, "queued", %{})
      assert {:blocked, "limit_global"} = Limits.check_and_mark_sending(queued)
      assert {:ok, %Message{status: "sending"}} = Task.await(in_flight, 30_000)

      statuses = Repo.all(from(m in Message, where: m.to in [^@slow, ^@quick], select: m.status))
      assert Enum.sort(statuses) == ["blocked", "sending"]
    end

    # The in-flight update is asleep in the trigger: it has counted already.
    defp await_sleeping!(tries \\ 200) do
      %{rows: rows} =
        Repo.query!("SELECT 1 FROM pg_stat_activity WHERE wait_event = 'PgSleep'")

      cond do
        rows != [] ->
          :ok

        tries == 0 ->
          flunk("the in-flight send never reached the trigger")

        true ->
          Process.sleep(10)
          await_sleeping!(tries - 1)
      end
    end
  end

  test "a held row released at the same moment as a newer one cannot take both under a cap of one" do
    {:ok, _} = Config.put(:limit_user_day, 1)
    {:ok, _} = Config.put(:limit_global_day, 1_000)

    for round <- 1..15 do
      Repo.delete_all(from(m in Message, where: m.to == ^@to))
      older = row!(%{status: "held"})
      newer = row!(%{})

      release = fn ->
        {:ok, queued} = Messages.transition(older, "queued", %{})
        Limits.check_and_mark_sending(queued)
      end

      [Task.async(release), Task.async(fn -> Limits.check_and_mark_sending(newer) end)]
      |> Task.await_many(30_000)

      assert Enum.count(statuses(), &(&1 == "sending")) == 1,
             "round #{round}: #{inspect(statuses())}"
    end
  end

  # Both look before either has written: the first is held in its insert (a
  # trigger of this test) long enough for the second to look.
  describe "the same alert from two workers at once" do
    setup do
      delete_alert_entries()

      Repo.query!("""
      CREATE OR REPLACE FUNCTION pk_sms_alert_sleep() RETURNS trigger AS $$
      BEGIN
        IF NEW.action = 'sms.no_connection' THEN PERFORM pg_sleep(0.4); END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!("DROP TRIGGER IF EXISTS pk_sms_alert_sleep ON phoenix_kit_activities")

      Repo.query!(
        "CREATE TRIGGER pk_sms_alert_sleep BEFORE INSERT ON phoenix_kit_activities FOR EACH ROW EXECUTE FUNCTION pk_sms_alert_sleep()"
      )

      watchers = [user!(), user!()]
      {:ok, _} = Config.put_alert_watchers(watchers, history: false)

      on_exit(fn ->
        Repo.query!("DROP TRIGGER IF EXISTS pk_sms_alert_sleep ON phoenix_kit_activities")
        Repo.query!("DROP FUNCTION IF EXISTS pk_sms_alert_sleep()")
        delete_alert_entries()
        Repo.delete_all(from(n in Notification, where: n.recipient_uuid in ^watchers))

        Repo.delete_all(
          from(u in "phoenix_kit_users", where: u.uuid in type(^watchers, {:array, Ecto.UUID}))
        )
      end)

      %{watchers: watchers}
    end

    # Just enough of a user to be a recipient: no role, nothing else to clean up.
    defp user! do
      %{rows: [[uuid]]} =
        Repo.query!(
          "INSERT INTO phoenix_kit_users (email, hashed_password, inserted_at, updated_at) " <>
            "VALUES ($1, 'x', now(), now()) RETURNING uuid",
          ["sms-race-#{System.unique_integer([:positive])}@example.test"]
        )

      Ecto.UUID.load!(uuid)
    end

    defp alert_entries,
      do: from(e in Entry, where: e.module == "sms" and e.action == "sms.no_connection")

    defp delete_alert_entries, do: Repo.delete_all(alert_entries())

    test "is one entry, and one notification for each watcher", %{watchers: watchers} do
      for _ <- 1..2 do
        Task.async(fn -> Alerts.notice("no_connection") end)
      end
      |> Task.await_many(30_000)

      assert Repo.aggregate(alert_entries(), :count) == 1

      for uuid <- watchers do
        told = from(n in Notification, where: n.recipient_uuid == ^uuid)
        assert Repo.aggregate(told, :count) == 1
      end
    end
  end

  test "simultaneous test sends share one person's minute budget" do
    actor = Ecto.UUID.generate()

    results =
      1..10
      |> Task.async_stream(
        fn _ ->
          Messages.create(%{
            to: @to,
            body: "Test",
            source: "test",
            mode: "log_only",
            status: "logged",
            tags: %{"_test_actor" => actor},
            guard: fn -> Limits.check_test_send(actor) end
          })
        end,
        max_concurrency: 10,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, %Message{}}, &1)) == 5
    assert Enum.count(results, &(&1 == {:error, :test_minute})) == 5
    assert Messages.count_test_sends(actor, 60) == 5
  end

  describe "dedup_key without the sandbox" do
    setup do
      start_supervised!({Oban, name: Oban, repo: Repo, testing: :manual, queues: [], plugins: []})
      Repo.delete_all(from(j in Oban.Job, where: j.worker == "PhoenixKitSms.Workers.SendWorker"))

      on_exit(fn ->
        Repo.delete_all(
          from(j in Oban.Job, where: j.worker == "PhoenixKitSms.Workers.SendWorker")
        )
      end)

      :ok
    end

    defp create(key) do
      Messages.create(%{
        to: @to,
        body: "Tere",
        status: "queued",
        source: "api",
        mode: "live",
        dedup_key: key
      })
    end

    defp jobs,
      do:
        Repo.aggregate(
          from(j in Oban.Job, where: j.worker == "PhoenixKitSms.Workers.SendWorker"),
          :count
        )

    test "a conflict does not abort a real transaction the caller has open" do
      assert {:ok, :still_usable} =
               Repo.transaction(fn ->
                 {:ok, first} = create("real-tx-key")
                 {:ok, again} = create("real-tx-key")
                 assert again.uuid == first.uuid
                 # a poisoned transaction would fail here
                 assert Repo.aggregate(from(m in Message, where: m.to == ^@to), :count) == 1
                 :still_usable
               end)

      assert jobs() == 1
    end

    test "the same key created from many processes at once is one row and one job" do
      rows =
        1..10
        |> Task.async_stream(fn _ -> create("race-key") end, max_concurrency: 10, timeout: 30_000)
        |> Enum.map(fn {:ok, {:ok, row}} -> row.uuid end)

      assert rows |> Enum.uniq() |> length() == 1
      assert Repo.aggregate(from(m in Message, where: m.to == ^@to), :count) == 1
      assert jobs() == 1
    end
  end
end
