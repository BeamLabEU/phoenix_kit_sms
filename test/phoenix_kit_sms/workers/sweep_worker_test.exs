defmodule PhoenixKitSms.Workers.SweepWorkerTest do
  use PhoenixKitSms.SmsCase

  import Ecto.Query

  alias PhoenixKitSms.Messages
  alias PhoenixKitSms.Workers.{SendWorker, SweepWorker}

  setup do
    live!()
    :ok
  end

  defp sweep, do: perform_job(SweepWorker, %{})

  defp jobs,
    do: Repo.all(from(j in Oban.Job, where: j.worker == ^"PhoenixKitSms.Workers.SendWorker"))

  defp held!(attrs),
    do:
      insert_message!(
        Map.merge(%{status: "held", tags: Messages.respect_window_tags(%{})}, attrs)
      )

  describe "rows stuck in sending" do
    test "after an hour they fail as unknown_outcome; younger ones are left" do
      stuck = insert_message!(%{status: "sending"}) |> age!(3700)
      young = insert_message!(%{status: "sending"}) |> age!(600)

      assert :ok = sweep()

      assert %Message{status: "failed", error_code: "unknown_outcome", failed_at: %DateTime{}} =
               reload(stuck)

      assert reload(young).status == "sending"
    end

    test "an hour in sending with the provider's id: it was accepted, so it is sent (and keeps counting)" do
      msg =
        insert_message!(%{status: "sending", provider: "twilio", provider_message_id: "SM1"})
        |> age!(3700)

      assert :ok = sweep()
      assert %Message{status: "sent", error_code: nil} = reload(msg)
      assert PhoenixKitSms.Messages.count_recent({:to, msg.to}) == 1
    end

    test "a callback that already settled the row is not overwritten" do
      msg = insert_message!(%{status: "delivered"}) |> age!(7200)
      assert :ok = sweep()
      assert reload(msg).status == "delivered"
    end
  end

  describe "queued rows that no job is looking after" do
    test "a queued row older than ten minutes gets a job; a fresh one does not" do
      orphan = insert_message!() |> age!(900)
      fresh = insert_message!()

      assert :ok = sweep()

      assert [%Oban.Job{args: %{"message_uuid" => uuid}}] = jobs()
      assert uuid == orphan.uuid
      refute_enqueued(worker: SendWorker, args: %{message_uuid: fresh.uuid})
    end

    test "a row that already has a live job gets no second one (and sweeping twice is the same)" do
      {:ok, msg} = PhoenixKitSms.send("+37255551234", "Tere", [])
      age!(msg, 900)

      assert :ok = sweep()
      assert :ok = sweep()

      assert length(jobs()) == 1
    end

    test "a row whose job was discarded is picked up again" do
      {:ok, msg} = PhoenixKitSms.send("+37255551234", "Tere", [])
      age!(msg, 900)
      Repo.update_all(from(j in Oban.Job), set: [state: "discarded"])

      assert :ok = sweep()

      assert Enum.count(jobs(), &(&1.state == "available")) == 1
    end
  end

  describe "held rows" do
    test "a row without a user whose time has come is released: queued with a job" do
      msg = held!(%{hold_until: DateTime.add(DateTime.utc_now(), -60, :second)})

      assert :ok = sweep()

      assert reload(msg).status == "queued"
      assert_enqueued(worker: SendWorker, args: %{message_uuid: msg.uuid})
    end

    test "a row whose time has not come is left" do
      msg = held!(%{hold_until: DateTime.add(DateTime.utc_now(), 3600, :second)})
      assert :ok = sweep()
      assert reload(msg).status == "held"
      assert jobs() == []
    end

    test "released only if the gate still says send: window closed again -> held with the new time" do
      msg = held!(%{hold_until: DateTime.add(DateTime.utc_now(), -60, :second)})
      closed_window!()

      assert :ok = sweep()

      assert %Message{status: "held", hold_until: %DateTime{} = until} = reload(msg)
      assert DateTime.compare(until, DateTime.utc_now()) == :gt
      assert jobs() == []
    end

    # Called directly: the cron job stops at the switch when nothing can be read.
    test "a mode that cannot be read leaves the row for the next pass" do
      msg = held!(%{hold_until: DateTime.add(DateTime.utc_now(), -60, :second)})
      settings_unreadable!()

      PhoenixKitSms.Held.due(DateTime.utc_now())

      assert reload(msg).status == "held"
      assert jobs() == []

      settings_readable!()
      PhoenixKitSms.Held.due(DateTime.utc_now())

      assert reload(msg).status == "queued"
    end

    test "log_only now: the held row is logged, allowlist miss: blocked" do
      a = held!(%{hold_until: DateTime.add(DateTime.utc_now(), -60, :second)})
      put_config!(:mode, "log_only")
      assert :ok = sweep()
      assert reload(a).status == "logged"

      b = held!(%{hold_until: DateTime.add(DateTime.utc_now(), -60, :second), to: "+37255559999"})
      put_config!(:mode, "allowlist")
      assert :ok = sweep()
      assert %Message{status: "blocked", error_code: "not_allowed"} = reload(b)
    end

    test "a row without a release time gets one when the zone is set" do
      msg = held!(%{hold_until: nil})
      closed_window!()

      assert :ok = sweep()
      assert %Message{status: "held", hold_until: %DateTime{}} = reload(msg)
    end

    test "a row without a release time, still without a zone after a day: blocked as no_timezone" do
      msg = held!(%{hold_until: nil}) |> age!(25 * 3600)
      put_config!(:window_enabled, true)
      put_config!(:timezone, "")
      legacy_site_zone!()

      assert :ok = sweep()
      assert %Message{status: "blocked", error_code: "no_timezone"} = reload(msg)
    end

    test "a row held over a weekend is released when its time comes, however old it is" do
      msg =
        held!(%{hold_until: DateTime.add(DateTime.utc_now(), -60, :second)})
        |> age!(62 * 3600, [:inserted_at, :updated_at])

      assert :ok = sweep()
      assert reload(msg).status == "queued"
      assert_enqueued(worker: SendWorker, args: %{message_uuid: msg.uuid})
    end

    test "a row overdue for more than a day (module off, queue stalled) is blocked as stale" do
      msg =
        held!(%{hold_until: DateTime.add(DateTime.utc_now(), -25 * 3600, :second)})
        |> age!(80 * 3600, [:inserted_at, :updated_at])

      assert :ok = sweep()
      assert %Message{status: "blocked", error_code: "stale"} = reload(msg)
    end

    test "Held.due/1 reads every page once, whatever the page size" do
      user = user_uuid!()
      past = DateTime.add(DateTime.utc_now(), -60, :second)
      rows = for _ <- 1..7, do: held!(%{user_uuid: user, hold_until: past})
      last = held!(%{hold_until: past})

      assert PhoenixKitSms.Held.due(DateTime.utc_now(), page_size: 3) == 8
      assert Enum.all?(rows, &(reload(&1).status == "held"))
      assert reload(last).status == "queued"
    end

    test "rows that cannot progress do not starve the due ones behind them" do
      user = user_uuid!()
      past = DateTime.add(DateTime.utc_now(), -60, :second)
      for _ <- 1..520, do: held!(%{user_uuid: user, hold_until: past})
      last = held!(%{hold_until: past})

      assert :ok = sweep()
      assert reload(last).status == "queued"
    end

    test "a row of a user is left for the per-user release (the hook), not sent one by one" do
      user = user_uuid!()
      msg = held!(%{user_uuid: user, hold_until: DateTime.add(DateTime.utc_now(), -60, :second)})

      assert :ok = sweep()
      assert reload(msg).status == "held"
      assert jobs() == []
    end

    # Written while the window could not be evaluated (`{:held, nil}`); the
    # window was then switched off, so the gate answers `:send` on every pass.
    test "a user's row held without a time is handed to the release once the gate lets it go" do
      user = user_uuid!()
      msg = held!(%{user_uuid: user, hold_until: nil})
      open_window!()

      assert :ok = sweep()

      assert %Message{status: "held", hold_until: %DateTime{}} = reload(msg)

      assert_enqueued(
        worker: PhoenixKitSms.Workers.ReleaseWorker,
        args: %{user_uuid: user}
      )
    end
  end

  test "an interrupted verification never gets a background send job" do
    msg = insert_message!(%{source: "verification", body: "Code ••••••"}) |> age!(900)
    assert :ok = sweep()
    assert jobs() == []
    assert %Message{status: "failed", error_code: "verification_not_sync"} = reload(msg)
  end

  test "unreadable settings fail the sweep for retry" do
    settings_unreadable!()
    assert {:error, _} = sweep()
  end

  test "while the module is off the sweep does nothing" do
    stuck = insert_message!(%{status: "sending"}) |> age!(3700)
    orphan = insert_message!() |> age!(900)
    {:ok, _} = PhoenixKitSms.disable_system()

    assert :ok = sweep()

    assert reload(stuck).status == "sending"
    assert reload(orphan).status == "queued"
    assert jobs() == []
  end
end
