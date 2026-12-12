defmodule PhoenixKitSms.Web.ProfileLiveTest do
  @moduledoc """
  The person's own SMS tab (`/profile/settings/sms`): the number, the code,
  the confirmed state, removal and the notes around them.
  """

  use PhoenixKitSms.LiveCase

  import ExUnit.CaptureLog
  import PhoenixKitSms.Fixtures

  require Logger

  alias PhoenixKit.Notifications.ChannelConfig
  alias PhoenixKit.Users.Auth

  @path "/en/profile/settings/sms"
  @number "+37255551234"

  setup %{conn: conn} do
    live!()
    user = user_fixture("profile")
    %{conn: log_in(conn, user), user: user}
  end

  defp open(conn), do: live(conn, @path)

  defp send_code(view, number \\ @number) do
    view |> form("#sms-phone-form", %{"phone" => %{"number" => number}}) |> render_submit()
  end

  defp confirm(view, code) do
    view |> form("#sms-code-form", %{"code" => %{"value" => code}}) |> render_submit()
  end

  defp flush_requests do
    receive do
      {:twilio_request, _} -> flush_requests()
    after
      0 -> :ok
    end
  end

  defp sent_code do
    assert_received {:twilio_request, %{form: %{"Body" => body}}}
    [code] = Regex.run(~r/\d{6}/, body)
    code
  end

  describe "the page" do
    test "is open to any signed-in person and starts with the number form", %{conn: conn} do
      {:ok, view, _} = open(conn)

      assert has_element?(view, "#sms-phone-form")
      assert has_element?(view, "#sms-send-code")
      refute has_element?(view, "#sms-code-form")
      refute has_element?(view, "#sms-verified")
      refute has_element?(view, "#sms-disabled-reason")
    end

    test "a signed-out visitor is not given the page", %{} do
      assert {:error, _} = live(Phoenix.ConnTest.build_conn(), @path)
    end

    test "the number field is prefilled from the profile when it is a full number", %{
      conn: conn,
      user: user
    } do
      {:ok, _} =
        Auth.merge_user_custom_fields(user, %{"phone" => "+372 5555 1234"},
          ensure_definitions: false
        )

      {:ok, view, _} = open(conn)
      assert has_element?(view, "#sms-phone[value='+37255551234']")
    end

    test "a profile phone without a country code is not put in the field", %{
      conn: conn,
      user: user
    } do
      {:ok, _} =
        Auth.merge_user_custom_fields(user, %{"phone" => "5555 1234"}, ensure_definitions: false)

      {:ok, view, _} = open(conn)
      refute has_element?(view, "#sms-phone[value]:not([value=''])")
    end

    test "the module off: a message, no forms", %{conn: conn} do
      {:ok, _} = PhoenixKitSms.disable_system()
      {:ok, view, _} = open(conn)

      assert has_element?(view, "#sms-unavailable")
      refute has_element?(view, "#sms-phone-form")
    end

    test "no secret to key the code: a message, no forms (R27)", %{conn: conn} do
      previous = Application.get_env(:phoenix_kit, :secret_key_base)
      Application.put_env(:phoenix_kit, :secret_key_base, nil)
      on_exit(fn -> Application.put_env(:phoenix_kit, :secret_key_base, previous) end)

      {:ok, view, _} = open(conn)
      assert has_element?(view, "#sms-unavailable")
      refute has_element?(view, "#sms-phone-form")
    end

    test "no sending connection: a message, no forms", %{conn: conn} do
      put_config!(:integration_uuid, nil)
      {:ok, view, _} = open(conn)

      assert has_element?(view, "#sms-no-connection")
      refute has_element?(view, "#sms-phone-form")
    end

    test "a borrowed session sees why it cannot change the number", %{user: user} do
      conn =
        Plug.Test.init_test_session(Phoenix.ConnTest.build_conn(), %{
          "user_token" => PhoenixKitSms.Fixtures.session_token(user),
          "pk_session_accounts" => ["somebody-elses-root-token", "x"]
        })

      {:ok, view, _} = open(conn)
      assert has_element?(view, "#sms-impersonated")
      refute has_element?(view, "#sms-phone-form")
    end
  end

  describe "asking for a code" do
    test "sends it and shows the code form", %{conn: conn, user: user} do
      {:ok, view, _} = open(conn)
      send_code(view)

      assert has_element?(view, "#sms-code-form")
      assert has_element?(view, "#sms-confirm")
      assert sms_config(user)["phone_pending"] == @number
      assert sent_code() =~ ~r/\A\d{6}\z/
      refute has_element?(view, "#sms-test-mode-code")
    end

    test "a number without a country code gets a hint and nothing is sent", %{conn: conn} do
      {:ok, view, _} = open(conn)
      send_code(view, "5555 1234")

      assert has_element?(view, "#sms-phone-error")
      refute has_element?(view, "#sms-code-form")
      refute_received {:twilio_request, _}
    end

    test "the fourth request in an hour says to wait", %{conn: conn} do
      {:ok, view, _} = open(conn)
      for _ <- 1..3, do: send_code(view)
      send_code(view)

      assert has_element?(view, "#sms-phone-error")
    end

    test "a number off the allowlist is refused", %{conn: conn} do
      put_config!(:mode, "allowlist")
      put_config!(:allowlist, ["+37255559999"])
      {:ok, view, _} = open(conn)
      send_code(view)

      assert has_element?(view, "#sms-phone-error")
      refute has_element?(view, "#sms-code-form")
    end

    test "a provider that refuses: it says the code was not sent, no code form", %{conn: conn} do
      stub_twilio(fn _ -> {500, %{"message" => "down"}} end)
      {:ok, view, _} = open(conn)
      send_code(view)

      assert has_element?(view, "#sms-phone-error")
      refute has_element?(view, "#sms-code-form")
    end

    test "test mode shows the code on the page and says no SMS leaves", %{conn: conn} do
      put_config!(:mode, "log_only")
      refuse_twilio()
      {:ok, view, _} = open(conn)
      send_code(view)

      assert has_element?(view, "#sms-test-mode-code")
      assert has_element?(view, "#sms-code-form")
      refute_received {:twilio_request, _}
    end
  end

  describe "confirming" do
    test "the right code confirms; nothing is switched on; the matrix is linked", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _} = open(conn)
      send_code(view)
      confirm(view, sent_code())

      assert has_element?(view, "#sms-verified")
      assert has_element?(view, "#sms-remove")
      assert has_element?(view, "#sms-matrix-link[href$='/profile/settings/notifications']")
      refute has_element?(view, "#sms-phone-form")
      refute has_element?(view, "#sms-code-form")

      config = sms_config(user)
      assert config["phone"] == @number
      assert (config["types"] || %{}) == %{}
    end

    test "a wrong code is refused and the form stays", %{conn: conn} do
      {:ok, view, _} = open(conn)
      send_code(view)
      code = sent_code()
      wrong = if code == "000000", do: "111111", else: "000000"
      confirm(view, wrong)

      assert has_element?(view, "#sms-code-error")
      assert has_element?(view, "#sms-code-form")
      refute has_element?(view, "#sms-verified")
    end

    test "too many wrong codes ask for a new one", %{conn: conn} do
      {:ok, view, _} = open(conn)
      send_code(view)
      code = sent_code()
      wrong = if code == "000000", do: "111111", else: "000000"
      for _ <- 1..5, do: confirm(view, wrong)

      assert has_element?(view, "#sms-code-error")
      refute has_element?(view, "#sms-code-form")
      assert has_element?(view, "#sms-phone-form")
      assert view |> element("#sms-code-error") |> render() =~ "Too many"
    end

    test "the code shown in test mode goes from the page when it has expired", %{
      conn: conn,
      user: user
    } do
      put_config!(:mode, "log_only")
      {:ok, view, _} = open(conn)
      send_code(view)
      assert has_element?(view, "#sms-test-mode-code")

      past = DateTime.utc_now() |> DateTime.add(-5) |> DateTime.to_iso8601()
      put_sms_config(user, %{"code_expires_at" => past})
      confirm(view, "000000")

      assert has_element?(view, "#sms-code-error")
      refute has_element?(view, "#sms-test-mode-code")
    end

    test "the number field has a length limit", %{conn: conn} do
      {:ok, view, _} = open(conn)
      assert has_element?(view, "#sms-phone[maxlength]")
    end

    test "test mode: confirmed through the shown code", %{conn: conn, user: user} do
      put_config!(:mode, "log_only")
      {:ok, view, _} = open(conn)
      send_code(view)

      [code] =
        Regex.run(~r/\d{6}/, view |> element("#sms-test-mode-code") |> render())

      confirm(view, code)

      assert has_element?(view, "#sms-verified")
      assert sms_config(user)["phone_verified_via"] == "log_only"
    end

    test "a code form that is open on a reload comes back", %{conn: conn} do
      {:ok, view, _} = open(conn)
      send_code(view)
      _ = sent_code()

      {:ok, again, _} = open(conn)
      assert has_element?(again, "#sms-code-form")
    end
  end

  describe "a confirmed number" do
    setup %{user: user} do
      %{user: sms_user_for(user)}
    end

    defp sms_user_for(user, opts \\ []) do
      {:ok, _} =
        ChannelConfig.put(user, "sms", %{
          "phone" => @number,
          "phone_verified_at" => "2026-12-02T10:00:00Z",
          "phone_verified_via" => opts[:via] || "sms",
          "enabled" => true,
          "types" => %{}
        })

      user
    end

    test "is shown with the date", %{conn: conn} do
      {:ok, view, _} = open(conn)
      assert has_element?(view, "#sms-verified")
      assert render(view) =~ "2026"
      refute has_element?(view, "#sms-phone-form")
    end

    test "can be removed", %{conn: conn, user: user} do
      {:ok, view, _} = open(conn)
      view |> element("#sms-remove") |> render_click()

      refute has_element?(view, "#sms-verified")
      assert has_element?(view, "#sms-phone-form")
      config = sms_config(user)
      refute config["phone"]
      assert config["enabled"] == false
    end

    test "says why the module switched the channel off", %{conn: conn, user: user} do
      put_sms_config(user, %{
        "enabled" => false,
        "status" => "disabled",
        "disabled_reason" => PhoenixKitSms.Account.number_failure_reason()
      })

      {:ok, view, _} = open(conn)
      assert has_element?(view, "#sms-disabled-reason")
    end

    test "no reason is shown while the channel is on", %{conn: conn} do
      {:ok, view, _} = open(conn)
      refute has_element?(view, "#sms-disabled-reason")
    end

    test "confirmed in test mode and the mode is live now: asked to confirm again (R24)", %{
      conn: conn,
      user: user
    } do
      sms_user_for(user, via: "log_only")
      {:ok, view, _} = open(conn)

      assert has_element?(view, "#sms-reconfirm")
      assert has_element?(view, "#sms-phone-form")
      refute has_element?(view, "#sms-verified")
    end

    test "confirmed in test mode while the mode is still test mode: counts, no notice", %{
      conn: conn,
      user: user
    } do
      put_config!(:mode, "log_only")
      sms_user_for(user, via: "log_only")
      {:ok, view, _} = open(conn)

      assert has_element?(view, "#sms-verified")
      refute has_element?(view, "#sms-reconfirm")
    end

    test "a borrowed session cannot ask for a code or confirm one, even by a raw event", %{
      user: user
    } do
      # a code that the person themselves asked for
      assert {:ok, :sent} = PhoenixKitSms.Verification.request_code(user, @number, false)
      code = sent_code()
      flush_requests()

      conn =
        Plug.Test.init_test_session(Phoenix.ConnTest.build_conn(), %{
          "user_token" => PhoenixKitSms.Fixtures.session_token(user),
          "pk_session_accounts" => ["somebody-elses-root-token", "x"]
        })

      {:ok, view, _} = open(conn)

      before = sms_config(user)

      render_hook(view, "send_code", %{"phone" => %{"number" => "+37255550999"}})
      refute_received {:twilio_request, _}
      assert sms_config(user) == before

      render_hook(view, "confirm", %{"code" => %{"value" => code}})
      # the code was not even looked at: not consumed, not counted as an attempt
      assert sms_config(user) == before
      assert sms_config(user)["code_attempts"] == 0
      assert sms_config(user)["code_hash"]
    end

    test "a borrowed session cannot remove the number", %{user: user} do
      conn =
        Plug.Test.init_test_session(Phoenix.ConnTest.build_conn(), %{
          "user_token" => PhoenixKitSms.Fixtures.session_token(user),
          "pk_session_accounts" => ["somebody-elses-root-token", "x"]
        })

      {:ok, view, _} = open(conn)
      refute has_element?(view, "#sms-remove")
      render_click(view, "remove", %{})
      assert sms_config(user)["phone"] == @number
    end
  end

  describe "events are checked on the server" do
    for action <- ~w(send_code confirm remove) do
      test "a revoked session cannot #{action} on an open page", %{conn: conn, user: user} do
        assert {:ok, :sent} = PhoenixKitSms.Verification.request_code(user, @number, false)
        code = sent_code()
        {:ok, view, _} = open(conn)
        before = sms_config(user)
        # Keep the test socket connected to model an event arriving before disconnect.
        token = Auth.get_session_token_record(get_session(conn, :user_token))
        Repo.delete!(token)

        params = %{"phone" => %{"number" => @number}, "code" => %{"value" => code}}
        render_hook(view, unquote(action), params)

        assert sms_config(user) == before
        refute_received {:twilio_request, _}
        assert_redirect(view, PhoenixKitSms.Paths.log_in())
      end
    end

    test "crafted events do nothing and do not crash", %{conn: conn, user: user} do
      {:ok, view, _} = open(conn)

      render_hook(view, "send_code", %{})
      render_hook(view, "send_code", %{"phone" => "not-a-map"})
      render_hook(view, "confirm", %{"code" => 5})
      render_hook(view, "nonsense", %{"user_uuid" => Ecto.UUID.generate()})
      render_hook(view, "send_code", %{"phone" => %{"number" => @number}, "user_uuid" => "x"})

      assert Process.alive?(view.pid)
      refute sms_config(user)["phone"]
    end

    test "the page acts only on the signed-in account, never on one named in the event", %{
      conn: conn,
      user: user
    } do
      other = sms_user()

      {:ok, view, _} = open(conn)

      render_hook(view, "remove", %{"user_uuid" => other.uuid})
      render_hook(view, "confirm", %{"code" => %{"value" => "123456"}, "user_uuid" => other.uuid})

      assert sms_config(other)["phone"]
      refute sms_config(user)["phone"]
    end
  end

  describe "logging" do
    # What the page and LiveView write, not Ecto's SQL log: at debug level Ecto
    # prints every query with its bound parameters (core's own writes to the
    # users table included); that log is the host's to switch off.
    defp without_sql(log) do
      ~r/\n(?=\d\d:\d\d:\d\d\.\d+ \[)/
      |> Regex.split(log)
      |> Enum.reject(&String.contains?(&1, ["QUERY OK", "QUERY ERROR"]))
      |> Enum.join("\n")
    end

    test "the page's events are not logged with their parameters; a default page's are", %{
      conn: conn
    } do
      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      {:ok, control, _} = live(conn, "/sms-logging-test")
      {:ok, view, _} = open(conn)

      raw =
        capture_log([level: :debug], fn ->
          Logger.debug("sms-log-control-marker")

          control
          |> form("#logging-form", %{"phone" => %{"number" => "+37255551234"}})
          |> render_submit()

          send_code(view, "+37255550123")
          issued = sent_code()
          confirm(view, "424242")
          confirm(view, issued)
          send(self(), {:issued, issued})
        end)

      assert_received {:issued, issued}
      assert has_element?(view, "#sms-verified")
      log = without_sql(raw)

      # the control: capture works at debug level and a default page does log the number
      assert log =~ "sms-log-control-marker"
      assert log =~ "HANDLE EVENT \"send_code\" in PhoenixKitSms.Test.LoggingLive"
      assert log =~ "+37255551234"

      # the profile page: not an event line, not the number, not the code
      refute log =~ "in PhoenixKitSms.Web.ProfileLive"
      refute log =~ "+37255550123"
      refute log =~ "424242"
      # the code that was really issued and confirmed: nowhere, SQL included
      refute raw =~ issued
    end
  end
end
