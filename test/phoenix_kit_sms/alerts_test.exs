defmodule PhoenixKitSms.AlertsTest do
  @moduledoc """
  When the site's SMS stop going out, the module's watchers (the
  `sms_alert_watchers` setting; empty: every Owner) get an in-app notification,
  once a day per kind, each in their own language.
  """

  use PhoenixKitSms.SmsCase

  import Ecto.Query, only: [from: 2]
  import PhoenixKitSms.Fixtures

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Notifications.{Notification, Prefs, Render, Types}
  alias PhoenixKit.Users.{Auth, RoleAssignment, Roles}
  alias PhoenixKitSms.{Alerts, Config}
  alias PhoenixKitSms.Workers.SendWorker

  defmodule ExitingRepo do
    @moduledoc false
    def exists?(_query), do: exit(:timeout)
  end

  defmodule ThrowingRepo do
    @moduledoc false
    def exists?(_query), do: throw({:secret, "boom@example.test"})
  end

  # The test repo, except that telling one chosen person fails: `fail_for/2`.
  defmodule FaultyRepo do
    @moduledoc false
    alias PhoenixKitSms.Test.Repo

    for {name, arity} <- Repo.__info__(:functions), name not in [:all, :insert] do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Repo.unquote(name)(unquote_splicing(args))
    end

    # `:raise` — a watcher row without a uuid comes first (core's `create/1`
    # swallows its own raises, so only one outside it gets out). `:throw` and
    # `:exit` — writing that person's notification does that.
    def fail_for(fault, user), do: Process.put(__MODULE__, {fault, user.uuid, user.email})

    def all(queryable, opts \\ []) do
      rows = Repo.all(queryable, opts)

      case {Process.get(__MODULE__), rows} do
        {{:raise, _, email}, [%PhoenixKit.Users.Auth.User{} | _]} ->
          [%{is_active: true, custom_fields: %{}, email: email} | rows]

        _ ->
          rows
      end
    end

    def insert(changeset, opts \\ []) do
      case {Process.get(__MODULE__), changeset} do
        {{fault, uuid, email}, %{data: %Notification{}, changes: %{recipient_uuid: uuid}}}
        when fault == :throw ->
          throw({:secret, uuid, email})

        {{:exit, uuid, email}, %{data: %Notification{}, changes: %{recipient_uuid: uuid}}} ->
          exit({:secret, uuid, email})

        _ ->
          Repo.insert(changeset, opts)
      end
    end
  end

  defp notifications(%{uuid: uuid}) do
    Repo.all(from(n in Notification, where: n.recipient_uuid == ^uuid))
  end

  defp texts(user), do: Enum.map(notifications(user), & &1.metadata["notification_text"])

  defp speaking(user, locale) do
    {:ok, _} =
      Auth.merge_user_custom_fields(user, %{"preferred_locale" => locale},
        ensure_definitions: false
      )

    Repo.get!(Auth.User, user.uuid)
  end

  defp deactivate!(%{uuid: uuid}) do
    Repo.update_all(from(u in Auth.User, where: u.uuid == ^uuid), set: [is_active: false])
  end

  # The advisory locks `fun` asks the database for.
  defp locks_taken(fun) do
    test = self()
    handler = "alert-locks-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:phoenix_kit_sms, :test, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and meta.query =~ "pg_advisory_xact_lock", do: send(test, handler)
      end,
      nil
    )

    fun.()
    :telemetry.detach(handler)
    count_messages(handler, 0)
  end

  defp count_messages(message, count) do
    receive do
      ^message -> count_messages(message, count + 1)
    after
      0 -> count
    end
  end

  # Core and the module reach the database through this one from here on. Core
  # reads settings only when a process is registered under the repo's name.
  defp use_repo!(repo) do
    start_supervised!(%{id: repo, start: {Agent, :start_link, [fn -> nil end, [name: repo]]}})
    Application.put_env(:phoenix_kit, :repo, repo)
    on_exit(fn -> Application.put_env(:phoenix_kit, :repo, Repo) end)
  end

  defp watch!(users) do
    {:ok, _} = Config.put_alert_watchers(Enum.map(users, & &1.uuid))
    :ok
  end

  describe "the setting" do
    test "is empty until someone is chosen" do
      assert Config.alert_watchers() == []
    end

    test "keeps the chosen users once each, in sms_alert_watchers" do
      user = user_fixture()

      assert {:ok, _} = Config.put_alert_watchers([user.uuid, user.uuid])

      assert Config.alert_watchers() == [user.uuid]

      assert PhoenixKit.Settings.get_json_setting("sms_alert_watchers") ==
               %{"uuids" => [user.uuid]}
    end

    test "refuses what is not a uuid and writes nothing" do
      user = user_fixture()
      watch!([user])

      assert {:error, :invalid_uuid} = Config.put_alert_watchers(["nope"])
      assert Config.alert_watchers() == [user.uuid]
    end

    test "a stored entry that is not a uuid is not read" do
      user = user_fixture()

      {:ok, _} =
        PhoenixKit.Settings.update_json_setting_with_module(
          "sms_alert_watchers",
          %{"uuids" => ["nope", 7, user.uuid]},
          "sms"
        )

      assert Config.alert_watchers() == [user.uuid]
    end

    test "a user is taken out; one who is not in it changes nothing" do
      [a, b] = [user_fixture(), user_fixture()]
      watch!([a, b])

      assert {:ok, _} = Config.remove_alert_watcher(a.uuid)
      assert Config.alert_watchers() == [b.uuid]
      assert {:ok, :unchanged} = Config.remove_alert_watcher(a.uuid)
    end
  end

  describe "who is told" do
    test "the chosen users, and no Owner who was not chosen" do
      owner = owner_fixture()
      chosen = user_fixture("chosen")
      watch!([chosen])

      assert :ok = Alerts.notice("no_connection")

      assert [_] = notifications(chosen)
      assert notifications(owner) == []
    end

    test "nobody chosen: every Owner" do
      owner = owner_fixture()
      second = user_fixture("owner2")

      # Core's `assign_role/2` refuses the Owner role; written directly.
      %RoleAssignment{}
      |> RoleAssignment.changeset(%{
        user_uuid: second.uuid,
        role_uuid: Roles.get_role_by_name("Owner").uuid
      })
      |> Repo.insert!()

      other = user_fixture("other")

      assert :ok = Alerts.notice("no_connection")

      assert [_] = notifications(owner)
      assert [_] = notifications(second)
      assert notifications(other) == []
    end

    test "only users who are gone are chosen: every Owner" do
      owner = owner_fixture()
      {:ok, _} = Config.put_alert_watchers([Ecto.UUID.generate()])

      assert :ok = Alerts.notice("no_connection")

      assert [_] = notifications(owner)
    end

    test "a deactivated Owner is not told" do
      owner = owner_fixture()
      former = user_fixture("former")

      %RoleAssignment{}
      |> RoleAssignment.changeset(%{
        user_uuid: former.uuid,
        role_uuid: Roles.get_role_by_name("Owner").uuid
      })
      |> Repo.insert!()

      deactivate!(former)

      assert :ok = Alerts.notice("no_connection")

      assert [_] = notifications(owner)
      assert notifications(former) == []
    end

    test "chosen users who are all deactivated: every Owner" do
      owner = owner_fixture()
      gone = user_fixture("gone")
      watch!([gone])
      deactivate!(gone)

      assert :ok = Alerts.notice("no_connection")

      assert [_] = notifications(owner)
      assert notifications(gone) == []
    end

    test "a deactivated watcher among others is left out" do
      owner = owner_fixture()
      [active, inactive] = [user_fixture("active"), user_fixture("inactive")]
      watch!([active, inactive])
      deactivate!(inactive)

      assert :ok = Alerts.notice("no_connection")

      assert [_] = notifications(active)
      assert notifications(inactive) == []
      assert notifications(owner) == []
    end

    test "a watcher who switched the notification type off gets none" do
      muted = user_fixture("muted")
      told = user_fixture("told")
      {:ok, _} = Prefs.merge(muted, %{"sms_alerts" => false})
      watch!([muted, told])

      assert :ok = Alerts.notice("no_connection")

      assert notifications(muted) == []
      assert [_] = notifications(told)
    end

    test "a deleted user is taken out of the watchers" do
      [gone, stays] = [user_fixture("gone"), user_fixture("stays")]
      watch!([gone, stays])

      assert :ok = PhoenixKitSms.before_user_delete(gone.uuid)

      assert Config.alert_watchers() == [stays.uuid]
    end
  end

  describe "once a day per kind" do
    test "the same kind again tells nobody; another kind does" do
      user = user_fixture()
      watch!([user])

      Alerts.notice("limit_user")
      Alerts.notice("limit_user")
      assert [_] = notifications(user)

      Alerts.notice("limit_global")
      assert length(notifications(user)) == 2
    end

    # Every message after the first meets the same kind: none of them waits for
    # a lock to learn that.
    test "once today's entry is there, no lock is taken" do
      watch!([user_fixture()])

      assert locks_taken(fn -> Alerts.notice("no_connection") end) == 1
      assert locks_taken(fn -> Alerts.notice("no_connection") end) == 0
    end

    test "again the next day" do
      user = user_fixture()
      watch!([user])
      Alerts.notice("no_connection")

      yesterday = DateTime.add(DateTime.utc_now(), -86_400, :second)

      Repo.update_all(from(e in Entry, where: e.module == "sms"),
        set: [inserted_at: DateTime.truncate(yesterday, :second)]
      )

      Alerts.notice("no_connection")

      assert length(notifications(user)) == 2
    end

    # Told without an entry, the next message would find none and tell again.
    test "an entry that cannot be written tells nobody" do
      user = user_fixture()
      watch!([user])

      Repo.query!("""
      CREATE FUNCTION pk_sms_no_entry() RETURNS trigger AS $$
      BEGIN RAISE EXCEPTION 'no entry'; END $$ LANGUAGE plpgsql
      """)

      Repo.query!(
        "CREATE TRIGGER pk_sms_no_entry BEFORE INSERT ON phoenix_kit_activities FOR EACH ROW EXECUTE FUNCTION pk_sms_no_entry()"
      )

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = Alerts.notice("no_connection") end)

      assert notifications(user) == []
    end

    test "an unknown kind tells nobody" do
      user = user_fixture()
      watch!([user])

      assert :ok = Alerts.notice("something_else")
      assert notifications(user) == []
    end

    test "a cap met while sending tells the watchers once, without a number or a text" do
      live!()
      put_config!(:limit_user_day, 1)
      user = user_fixture()
      watch!([user])

      for _ <- 1..3 do
        {:ok, msg} = PhoenixKitSms.send("+37255551234", "Tere salajane", [])
        :ok = perform_job(SendWorker, %{"message_uuid" => msg.uuid})
      end

      assert [%{metadata: metadata}] = notifications(user)

      assert metadata["notification_text"] ==
               "SMS to one number are not being sent: its daily limit was reached"

      refute inspect(metadata) =~ "5555"
      refute inspect(metadata) =~ "salajane"
    end
  end

  describe "what the notification says" do
    @english %{
      "limit_user" => "SMS to one number are not being sent: its daily limit was reached",
      "limit_global" => "SMS are not being sent: the site's daily SMS limit was reached",
      "no_connection" => "SMS are not being sent: there is no working SMS connection",
      "account_failure" =>
        "SMS are not being sent: the SMS provider refused a message (check the account)"
    }

    test "a sentence for each kind, an icon and the SMS settings" do
      for {kind, sentence} <- @english do
        user = user_fixture()
        watch!([user])

        Alerts.notice(kind)

        assert [%{metadata: metadata}] = notifications(user)
        assert metadata["notification_text"] == sentence
        assert metadata["notification_icon"] == "hero-device-phone-mobile"
        assert metadata["notification_link"] =~ ~r"/admin/settings/sms\z"
      end
    end

    test "names the setting that sent it, so the reader can switch it off" do
      user = user_fixture()
      watch!([user])

      Alerts.notice("no_connection")

      assert [notification] = notifications(user)
      assert %{key: "sms_alerts"} = Render.reason(notification, user)
    end

    test "each watcher reads it in their own language, whatever the process speaks" do
      et = speaking(user_fixture(), "et")
      ru = speaking(user_fixture(), "ru")
      plain = user_fixture()
      watch!([et, ru, plain])
      Gettext.put_locale(PhoenixKitSms.Gettext, "ru")

      Alerts.notice("no_connection")

      assert texts(et) == ["SMS-e ei saadeta: töötav SMS-ühendus puudub"]
      assert texts(ru) == ["SMS не отправляются: нет работающего SMS-подключения"]
      assert texts(plain) == [@english["no_connection"]]
      assert Gettext.get_locale(PhoenixKitSms.Gettext) == "ru"
    end

    test "on a multilingual site the link is in the watcher's language too" do
      {:ok, _} = Languages.enable_system()
      ru = speaking(user_fixture(), "ru")
      watch!([ru])

      Alerts.notice("no_connection")

      assert [%{metadata: %{"notification_link" => "/ru/admin/settings/sms"}}] =
               notifications(ru)
    end

    test "an underscore dialect in a watcher's preference uses the site's URL spelling" do
      {:ok, _} = Languages.enable_system()
      watcher = speaking(user_fixture(), "DE_at")
      watch!([watcher])

      Alerts.notice("no_connection")

      assert [%{metadata: %{"notification_link" => "/de/admin/settings/sms"}}] =
               notifications(watcher)
    end

    test "every language has every sentence" do
      for locale <- ~w(et ru uk de fr) do
        user = speaking(user_fixture(), locale)
        watch!([user])

        Repo.delete_all(from(e in Entry, where: e.module == "sms"))
        for {kind, _} <- @english, do: Alerts.notice(kind)

        said = texts(user)
        assert length(Enum.uniq(said)) == 4
        refute Enum.any?(said, &(&1 in Map.values(@english)))
      end
    end

    test "a notification that cannot be written does not fail the notice" do
      user = user_fixture()
      watch!([user])

      Repo.query!(
        "ALTER TABLE phoenix_kit_notifications RENAME TO phoenix_kit_notifications_gone"
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Alerts.notice("no_connection")
        end)

      assert log =~ "Notifications.create failed"
      assert Repo.aggregate(from(e in Entry, where: e.action == "sms.no_connection"), :count) == 1
    end
  end

  describe "a notice that fails" do
    # The day's entry is written by then, so it is not told again: the log is
    # the only trace.
    test "says so in the log, naming only the kind of the error" do
      Repo.query!("ALTER TABLE phoenix_kit_users RENAME TO phoenix_kit_users_gone")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Alerts.notice("no_connection")
        end)

      assert log =~ "an alert was not given (Postgrex.Error)"
    end

    # A database pool that cannot answer exits instead of raising.
    test "says so when the database pool gives up" do
      use_repo!(ExitingRepo)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Alerts.notice("no_connection")
        end)

      assert log =~ "an alert was not given (exit)"
    end

    test "does not raise on a throw either, and does not print what was thrown" do
      use_repo!(ThrowingRepo)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Alerts.notice("no_connection")
        end)

      assert log =~ "an alert was not given (throw)"
      refute log =~ "boom@example.test"
    end
  end

  describe "a watcher who cannot be told" do
    for {fault, named} <- [raise: "KeyError", throw: "throw", exit: "exit"] do
      test "(#{fault}) does not keep the others from being told" do
        watch!([user_fixture("a"), user_fixture("b"), user_fixture("c")])
        # The first one told, so that two are still waiting when it fails.
        [first | others] = Alerts.watchers()

        FaultyRepo.fail_for(unquote(fault), first)
        use_repo!(FaultyRepo)

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert :ok = Alerts.notice("no_connection")
          end)

        assert Enum.all?(others, &match?([_], notifications(&1)))
        assert log =~ "a watcher was not told (#{unquote(named)})"
        refute log =~ first.uuid
        refute log =~ first.email
      end
    end
  end

  describe "the notification type" do
    test "is offered to each person, on by default, in their language" do
      type = Types.find("sms_alerts")

      assert %{actions: [], default: true, sub_types: []} = type
      assert type.label == "SMS sending problems"
      assert type.example == "SMS are not being sent: there is no working SMS connection"

      for locale <- ~w(et ru uk de fr), field <- [:label, :description, :example] do
        Gettext.with_locale(PhoenixKitSms.Gettext, locale, fn ->
          assert Types.translate(type, field) != Map.fetch!(type, field)
        end)
      end
    end
  end
end
