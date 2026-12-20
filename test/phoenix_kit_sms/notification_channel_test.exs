defmodule PhoenixKitSms.NotificationChannelTest do
  use PhoenixKitSms.SmsCase

  alias PhoenixKitSms.Messages

  import ExUnit.CaptureLog
  import Ecto.Query
  import PhoenixKitSms.Fixtures

  alias PhoenixKitSms.NotificationChannel
  alias PhoenixKitSms.Workers.{ReleaseWorker, SendWorker}

  setup do
    {:ok, user: sms_user()}
  end

  defp configured?(user), do: NotificationChannel.configured?(user.uuid, sms_config(user))

  defp rows(user), do: Repo.all(from(m in Message, where: m.user_uuid == ^user.uuid))

  defp wording!(template) do
    parts = %{"text" => template}

    {:ok, _} =
      PhoenixKit.Settings.update_json_setting_with_module(
        "notification_message:test.type:sms:en",
        parts,
        "notifications"
      )

    parts
  end

  # The whole database unreadable: core's setting reads answer their defaults
  # then, the same as for a module that is off.
  defp database_down! do
    Application.put_env(:phoenix_kit, :repo, PhoenixKitSms.Test.NoSuchRepo)
    on_exit(fn -> Application.put_env(:phoenix_kit, :repo, Repo) end)
  end

  # Only the user lookup fails (rolled back with the sandbox).
  defp users_unreadable! do
    Repo.query!("ALTER TABLE phoenix_kit_users RENAME TO phoenix_kit_users_unreadable")
  end

  describe "identity" do
    test "key, label, icon and the connect path" do
      assert NotificationChannel.key() == "sms"
      assert NotificationChannel.label() == "SMS"
      assert NotificationChannel.icon() == "hero-device-phone-mobile"
      assert NotificationChannel.connect_path() == url_prefix() <> "/profile/settings/sms"
    end

    test "the label follows the process locale (core calls it at render time)" do
      Gettext.with_locale(PhoenixKitSms.Gettext, "ru", fn ->
        assert is_binary(NotificationChannel.label())
      end)
    end

    test "the channel is registered through notification_channels/0" do
      assert NotificationChannel in PhoenixKitSms.notification_channels()
    end

    test "the profile tab, as core reads it" do
      assert [tab] = PhoenixKit.ProfileSettingsTab.from_module(PhoenixKitSms)
      assert tab.id == "sms"
      assert tab.after == "notifications"
      assert match?({PhoenixKitSms.Web.ProfileLive, _}, tab.live_view)
      assert tab.icon == "hero-device-phone-mobile"
      # the label is computed at render time, after the locale is set
      assert is_function(tab.label, 0) or is_binary(tab.label)
      # and the page the channel sends people to is this tab
      assert NotificationChannel.connect_path() =~ "/profile/settings/#{tab.id}"
    end

    test "connect_path/0 is nil while the module is off" do
      {:ok, _} = PhoenixKitSms.disable_system()
      assert NotificationChannel.connect_path() == nil
    end
  end

  describe "Account.fetch/1" do
    test "tells a user who is gone from a lookup that failed", %{user: user} do
      assert {:ok, %{uuid: uuid}} = PhoenixKitSms.Account.fetch(user.uuid)
      assert uuid == user.uuid
      assert PhoenixKitSms.Account.fetch(Ecto.UUID.generate()) == :missing
      assert {:error, :lookup} = PhoenixKitSms.Account.fetch(nil)
      assert PhoenixKitSms.Account.load(nil) == nil
      assert PhoenixKitSms.Account.load(Ecto.UUID.generate()) == nil
    end
  end

  describe "configured?/2" do
    test "true for a number confirmed by SMS, in any mode", %{user: user} do
      for mode <- ["log_only", "allowlist", "live"] do
        put_config!(:mode, mode)
        assert configured?(user), mode
      end
    end

    test "false when the module is off", %{user: user} do
      {:ok, _} = PhoenixKitSms.disable_system()
      refute configured?(user)
    end

    test "false without a sending connection", %{user: user} do
      put_config!(:integration_uuid, nil)
      refute configured?(user)
    end

    test "false without a number or an unconfirmed one", %{user: user} do
      refute NotificationChannel.configured?(user.uuid, %{})
      refute NotificationChannel.configured?(user.uuid, %{"phone" => "+37255551234"})

      refute NotificationChannel.configured?(user.uuid, %{
               "phone_verified_at" => "2026-12-02T10:00:00Z"
             })

      pending = put_sms_config(user, %{"phone_verified_at" => nil, "phone_pending" => "+372555"})
      refute configured?(pending)
    end

    test "a number confirmed in test mode counts only while the mode is log_only (R24)" do
      user = sms_user(via: "log_only")
      put_config!(:mode, "log_only")
      assert configured?(user)

      put_config!(:mode, "allowlist")
      refute configured?(user)

      put_config!(:mode, "live")
      refute configured?(user)
    end

    test "false for an inactive, a managed and a service account", %{user: user} do
      set = fn changes ->
        Repo.update_all(from(u in PhoenixKit.Users.Auth.User, where: u.uuid == ^user.uuid),
          set: changes
        )
      end

      set.(is_active: false)
      refute configured?(user)
      set.(is_active: true, managed_by_members: true, account_type: "organization")
      refute configured?(user)
      set.(managed_by_members: false, account_type: "person", api_only: true)
      refute configured?(user)
      set.(api_only: false)
      assert configured?(user)
    end

    test "a user lookup that fails leaves the delivery to decide: true, with a warning", %{
      user: user
    } do
      config = sms_config(user)
      users_unreadable!()

      log = capture_log(fn -> assert NotificationChannel.configured?(user.uuid, config) end)

      assert log =~ "[PhoenixKitSms] checking the SMS channel failed (:lookup)"
      refute log =~ config["phone"]
    end

    test "settings that cannot be read are not taken for a module that is off", %{user: user} do
      config = sms_config(user)
      database_down!()

      log = capture_log(fn -> assert NotificationChannel.configured?(user.uuid, config) end)

      assert log =~ "[PhoenixKitSms] checking the SMS channel failed (:settings)"
      refute log =~ config["phone"]
    end

    test "no confirmed number is not set up even when nothing can be read", %{user: user} do
      database_down!()

      refute NotificationChannel.configured?(user.uuid, %{})
      refute NotificationChannel.configured?(user.uuid, %{"phone" => "+37255551234"})
    end

    test "never raises, whatever it is given" do
      refute NotificationChannel.configured?(nil, nil)
      refute NotificationChannel.configured?(:oops, "config")
      refute NotificationChannel.configured?("not-a-uuid", %{"phone" => 1})
    end
  end

  describe "deliver/2" do
    test "an envelope that is not visible to the reader sends nothing", %{user: user} do
      assert :ok =
               NotificationChannel.deliver(envelope(user, %{visible: false}), sms_config(user))

      assert rows(user) == []
    end

    test "a channel that is not ready any more sends nothing and is not an error", %{user: user} do
      live!()
      config = sms_config(user)

      Repo.update_all(from(u in PhoenixKit.Users.Auth.User, where: u.uuid == ^user.uuid),
        set: [is_active: false]
      )

      assert :ok = NotificationChannel.deliver(envelope(user), config)
      assert rows(user) == []

      Repo.update_all(from(u in PhoenixKit.Users.Auth.User, where: u.uuid == ^user.uuid),
        set: [is_active: true]
      )

      put_config!(:integration_uuid, nil)
      assert :ok = NotificationChannel.deliver(envelope(user), config)
      assert rows(user) == []
    end

    test "a readiness check that fails is transient, so the job is retried", %{user: user} do
      live!()
      env = envelope(user)
      config = sms_config(user)
      users_unreadable!()

      assert {:error, {:transient, :lookup}} = NotificationChannel.deliver(env, config)
      assert rows(user) == []
    end

    test "settings that cannot be read are transient too, not a silent drop", %{user: user} do
      live!()
      env = envelope(user)
      config = sms_config(user)
      database_down!()

      assert {:error, {:transient, :settings}} = NotificationChannel.deliver(env, config)
    end

    test "settings that fail between the check and the send are transient", %{user: user} do
      live!()
      env = envelope(user)
      config = sms_config(user)
      # the readiness check ends with the user lookup; the send comes after it
      settings_unreadable_after!("phoenix_kit_users")

      assert {:error, {:transient, :settings_unreadable}} =
               NotificationChannel.deliver(env, config)

      assert rows(user) == []
    end

    test "inside the window: one row, the default wording, the dedup key", %{user: user} do
      live!()
      env = envelope(user)

      assert :ok = NotificationChannel.deliver(env, sms_config(user))

      assert [row] = rows(user)
      assert row.status == "queued"
      assert row.source == "notification"
      assert row.to == "+37255551234"
      assert row.type_key == "test.type"
      assert row.body == "Order 7: Moved to production https://sms.example.org/orders/7"
      assert row.dedup_key == "n:#{env.source_uuid}:#{user.uuid}"
      assert Messages.respect_window?(row)
      assert_enqueued(worker: SendWorker, args: %{"message_uuid" => row.uuid})
    end

    test "the same envelope twice: one row, one job", %{user: user} do
      live!()
      env = envelope(user)

      assert :ok = NotificationChannel.deliver(env, sms_config(user))
      assert :ok = NotificationChannel.deliver(env, sms_config(user))

      assert [_one] = rows(user)
      assert length(all_enqueued(worker: SendWorker)) == 1
    end

    test "the same source for two recipients: two rows" do
      live!()
      a = sms_user(number: "+37255550001")
      b = sms_user(number: "+37255550002")
      source = Ecto.UUID.generate()

      assert :ok = NotificationChannel.deliver(envelope(a, %{source_uuid: source}), sms_config(a))
      assert :ok = NotificationChannel.deliver(envelope(b, %{source_uuid: source}), sms_config(b))

      assert [%{to: "+37255550001"}] = rows(a)
      assert [%{to: "+37255550002"}] = rows(b)
    end

    test "an envelope without a source uuid gets no dedup key (R26): twice is two rows", %{
      user: user
    } do
      live!()
      env = envelope(user, %{source_uuid: nil})

      assert :ok = NotificationChannel.deliver(env, sms_config(user))
      assert :ok = NotificationChannel.deliver(env, sms_config(user))

      assert [%{dedup_key: nil}, %{dedup_key: nil}] = rows(user)

      env = Map.delete(env, :source_uuid)
      assert :ok = NotificationChannel.deliver(env, sms_config(user))
      assert length(rows(user)) == 3
    end

    test "the number is the current one in the channel config", %{user: user} do
      live!()
      user = put_sms_config(user, %{"phone" => "+37255559999"})
      assert :ok = NotificationChannel.deliver(envelope(user), sms_config(user))
      assert [%{to: "+37255559999"}] = rows(user)
    end

    test "a title or url that is empty leaves no dangling separator", %{user: user} do
      live!()
      env = envelope(user, %{title: nil, url: nil, text: "Plain"})
      assert :ok = NotificationChannel.deliver(env, sms_config(user))
      assert [%{body: "Plain"}] = rows(user)
    end

    test "a long text is cut but the link stays whole (R16, R29)", %{user: user} do
      live!()
      url = "https://sms.example.org/orders/7"
      env = envelope(user, %{text: String.duplicate("Подробности ", 80), url: url})

      assert :ok = NotificationChannel.deliver(env, sms_config(user))

      assert [row] = rows(user)
      assert String.ends_with?(row.body, url)
      assert PhoenixKitSms.Text.segments(row.body) <= 4
      assert String.length(row.body) <= 480
    end

    test "a link that cannot fit on its own does not queue a punctuation-only SMS", %{user: user} do
      live!()
      url = "https://sms.example.org/" <> String.duplicate("x", 480)
      env = envelope(user, %{title: nil, text: nil, url: url})

      assert :ok = NotificationChannel.deliver(env, sms_config(user))
      assert rows(user) == []
    end

    test "an oversized link takes its template wrappers with it and queues no job", %{user: user} do
      live!()
      url = "https://sms.example.org/" <> String.duplicate("x", 480)

      for template <- ["({{url}})", "[{{url}}]"] do
        parts = wording!(template)
        env = envelope(user, %{url: url})

        assert :ok = NotificationChannel.deliver(env, sms_config(user))
        assert rows(user) == []
        assert all_enqueued(worker: SendWorker) == []
        assert NotificationChannel.message_preview(parts, env, "en") == ""
      end
    end

    test "a link over four Unicode parts leaves the title without its separator", %{user: user} do
      live!()
      parts = wording!("{{title}}: {{url}}")
      url = "https://sms.example.org/" <> String.duplicate("ж", 250)
      env = envelope(user, %{url: url})

      assert NotificationChannel.message_preview(parts, env, "en") == "Order 7"
      assert :ok = NotificationChannel.deliver(env, sms_config(user))
      assert [%{body: "Order 7"}] = rows(user)
    end

    test "a link repeated in the default text reaches Twilio once and whole", %{user: user} do
      live!()
      url = "https://sms.example.org/" <> String.duplicate("x", 250)
      env = envelope(user, %{text: url, url: url})
      expected = "Order 7: " <> url

      assert NotificationChannel.message_preview(%{}, env, "en") == expected
      assert :ok = NotificationChannel.deliver(env, sms_config(user))
      assert [%{body: ^expected, segments: 2, uuid: uuid}] = rows(user)
      assert :ok = perform_job(SendWorker, %{"message_uuid" => uuid})
      assert_received {:twilio_request, %{form: %{"Body" => ^expected}}}
    end

    test "repeated link placeholders lose the redundant link and separator on overflow", %{
      user: user
    } do
      live!()
      parts = wording!("{{url}} - {{url}}")
      url = "https://sms.example.org/" <> String.duplicate("x", 250)
      env = envelope(user, %{url: url})

      assert NotificationChannel.message_preview(parts, env, "en") == url
      assert :ok = NotificationChannel.deliver(env, sms_config(user))
      assert [%{body: ^url}] = rows(user)
    end

    test "the operator's wording replaces the default", %{user: user} do
      live!()
      wording!("Hey: {{text}}")

      assert :ok = NotificationChannel.deliver(envelope(user), sms_config(user))
      assert [%{body: "Hey: Moved to production"}] = rows(user)
    end

    test "a number that does not normalise is not retried", %{user: user} do
      config = Map.put(sms_config(user), "phone", "+1")
      env = envelope(user)
      # confirmed_number accepts any stored text, the send step refuses it
      assert :ok = NotificationChannel.deliver(env, config)
      assert rows(user) == []
    end

    test "a failure inside is a transient error, never a raise", %{user: user} do
      env = envelope(user, %{title: %{not: "text"}})

      log =
        capture_log(fn ->
          assert {:error, {:transient, _}} = NotificationChannel.deliver(env, sms_config(user))
        end)

      refute log =~ "+37255551234"
      assert {:error, {:transient, _}} = NotificationChannel.deliver(%{}, sms_config(user))
    end

    test "a row that could not be written is transient", %{user: user} do
      env = envelope(user, %{notification_uuid: "not-a-uuid"})
      assert {:error, {:transient, _}} = NotificationChannel.deliver(env, sms_config(user))
    end

    test "nothing to say, or a number the person no longer has, sends nothing and is not an error",
         %{user: user} do
      live!()
      env = envelope(user, %{title: nil, text: "", url: nil})
      assert :ok = NotificationChannel.deliver(env, sms_config(user))
      assert :ok = NotificationChannel.deliver(envelope(user), %{})
      assert rows(user) == []
    end

    test "the module off: nothing is written", %{user: user} do
      {:ok, _} = PhoenixKitSms.disable_system()
      assert :ok = NotificationChannel.deliver(envelope(user), sms_config(user))
      assert rows(user) == []
    end

    test "test mode: the row is logged and nothing is sent", %{user: user} do
      refuse_twilio()
      assert :ok = NotificationChannel.deliver(envelope(user), sms_config(user))
      assert [%{status: "logged"}] = rows(user)
      refute_received {:twilio_request, _}
    end
  end

  describe "the working window" do
    setup do
      live!()
      closed_window!()
      :ok
    end

    test "outside: the row is held and one release job exists, even after three deliveries", %{
      user: user
    } do
      for _ <- 1..3 do
        assert :ok = NotificationChannel.deliver(envelope(user), sms_config(user))
      end

      assert [_, _, _] = held = rows(user)
      assert Enum.all?(held, &(&1.status == "held" and &1.hold_until != nil))

      assert [job] = all_enqueued(worker: ReleaseWorker)
      assert job.args == %{"user_uuid" => user.uuid}
      assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) == :gt
    end

    test "no time zone: held without a release time and no job (R25)", %{user: user} do
      legacy_site_zone!()
      put_config!(:timezone, nil)

      assert :ok = NotificationChannel.deliver(envelope(user), sms_config(user))

      assert [%{status: "held", hold_until: nil}] = rows(user)
      assert all_enqueued(worker: ReleaseWorker) == []
    end

    test "the 51st held row is blocked at creation (held_overflow)", %{user: user} do
      for _ <- 1..50 do
        assert :ok = NotificationChannel.deliver(envelope(user), sms_config(user))
      end

      assert :ok = NotificationChannel.deliver(envelope(user), sms_config(user))

      assert 50 == Enum.count(rows(user), &(&1.status == "held"))

      assert [%{status: "blocked", error_code: "held_overflow"}] =
               Enum.filter(rows(user), &(&1.status == "blocked"))

      assert length(all_enqueued(worker: ReleaseWorker)) == 1
    end
  end

  describe "the message callbacks" do
    test "message_spec/0 and message_defaults/1" do
      assert NotificationChannel.message_spec() == %{
               parts: ["text"],
               variables: ~w(title text url),
               limits: %{"text" => 480}
             }

      assert NotificationChannel.message_defaults("et") == %{
               "text" => "{{title}}: {{text}} {{url}}"
             }
    end

    test "message_preview/3 renders the wording with a sample envelope" do
      sample = %{title: "Order 7", text: "Moved", url: "https://x.example/o"}

      assert NotificationChannel.message_preview(
               %{"text" => "{{title}} - {{text}}"},
               sample,
               "en"
             ) ==
               "Order 7 - Moved"

      assert NotificationChannel.message_preview(%{}, sample, "en") ==
               "Order 7: Moved https://x.example/o"
    end

    test "message_note/2 counts characters and parts" do
      note = NotificationChannel.message_note(%{"text" => "Tere"}, "en")
      assert note =~ "4"
      assert note =~ "GSM-7"

      assert NotificationChannel.message_note(%{"text" => "Привет"}, "en") =~ "Unicode"
      assert is_binary(NotificationChannel.message_note(%{}, nil))
    end

    test "the editor note uses the operator's base language and restores their dialect" do
      for {locale, base} <- [{"fr-CA", "fr"}, {"DE_at", "de"}, {"uk-UA", "uk"}] do
        Gettext.with_locale(PhoenixKitSms.Gettext, locale, fn ->
          assert NotificationChannel.message_note(%{"text" => "Hello"}, "en") ==
                   PhoenixKitSms.Text.note("Hello", base)

          assert Gettext.get_locale(PhoenixKitSms.Gettext) == locale
        end)
      end
    end

    test "the note is interface text: in the operator's locale, not the edited language" do
      parts = %{"text" => "Tere"}

      Gettext.with_locale(PhoenixKitSms.Gettext, "ru", fn ->
        # core passes the language being edited (here Estonian) as the argument
        note = NotificationChannel.message_note(parts, "et")
        assert note == PhoenixKitSms.Text.note("Tere", "ru")
        refute note == PhoenixKitSms.Text.note("Tere", "et")
      end)

      Gettext.with_locale(PhoenixKitSms.Gettext, "et", fn ->
        assert NotificationChannel.message_note(parts, "ru") ==
                 PhoenixKitSms.Text.note("Tere", "et")
      end)
    end

    test "none of them raises on junk" do
      assert NotificationChannel.message_preview(:junk, :junk, :junk) == nil
      assert NotificationChannel.message_note(:junk, :junk) |> is_binary()
      assert NotificationChannel.message_note(%{"text" => 5}, 5) |> is_binary()
      assert NotificationChannel.message_defaults(:junk) |> is_map()
    end
  end
end
