defmodule PhoenixKitSms.Web.SettingsLiveTest do
  @moduledoc """
  Settings → SMS (`/admin/settings/sms`): the connection, mode and allowlist,
  working hours, limits, retention, the callback address, the test send and the
  banners — all behind the `sms` permission, checked again on every event.
  """

  use PhoenixKitSms.LiveCase

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Integrations
  alias PhoenixKit.Users.Roles
  alias PhoenixKitSms.{Config, Health}
  alias PhoenixKitSms.Web.SettingsForm

  @path "/en/admin/settings/sms"

  setup %{conn: conn, integration: integration} do
    manager = user_with(["sms"], "manager")
    zone = "Europe/Tallinn"
    put_config!(:timezone, zone)
    %{conn: log_in(conn, manager), manager: manager, integration: integration}
  end

  # A full, valid set of the form's values.
  defp params(integration, overrides \\ %{}) do
    Map.merge(
      %{
        "integration_uuid" => integration,
        "mode" => "log_only",
        "allowlist" => "+372 5555 0001\n+37255550002",
        "window_enabled" => "true",
        "days" => ["1", "2", "3", "4", "5"],
        "window_from" => "08:30",
        "window_to" => "17:45",
        "timezone" => "Europe/Tallinn",
        "limit_user_day" => "7",
        "limit_global_day" => "70",
        "retention_days" => "30",
        "summary_threshold" => "3"
      },
      overrides
    )
  end

  defp save(view, params), do: render_submit(view, "save", %{"settings" => params})

  defp entries(action) do
    Repo.all(from(e in Entry, where: e.module == "sms" and e.action == ^action))
  end

  describe "the page" do
    test "shows the form with the saved values", %{conn: conn, integration: integration} do
      {:ok, view, _} = live(conn, @path)

      assert has_element?(view, "#sms-settings-form")
      assert has_element?(view, "#sms-test-form")
      assert has_element?(view, "#sms-integration option[selected][value='#{integration}']")
      assert has_element?(view, "#sms-mode-log_only[checked]")
      assert has_element?(view, "#sms-limit-user[value='20']")
      assert has_element?(view, "#sms-retention[value='90']")
    end

    test "every label of the form wraps (a long one must not widen a phone's page)", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)

      labels =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#sms-settings-form label.label, #sms-test-form label.label")

      assert Enum.count(labels) >= 9

      refute Enum.any?(
               labels,
               &(&1 |> LazyHTML.attribute("class") |> hd() =~ "whitespace-nowrap")
             )

      assert Enum.all?(
               labels,
               &(&1 |> LazyHTML.attribute("class") |> hd() =~ "whitespace-normal")
             )

      assert has_element?(view, "#sms-threshold-help")
    end

    test "the mode banner is shown while the mode is not live", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-mode-banner")

      live!()
      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, "#sms-mode-banner")
    end
  end

  describe "what the tab says about the page (core's Settings overview and search)" do
    test "every label is one the page shows", %{conn: conn} do
      {:ok, _view, html} = live(conn, @path)
      text = html |> LazyHTML.from_fragment() |> LazyHTML.text()

      assert [%{metadata: %{search: groups}}] = PhoenixKitSms.settings_tabs()
      labels = Enum.flat_map(groups, &[&1.label | Map.get(&1, :items, [])])
      assert length(labels) > 15

      for label <- labels do
        assert text =~ label,
               "#{inspect(label)} is named by the settings tab but is not on the page"
      end
    end
  end

  describe "connections" do
    test "lists the connections of providers that can send SMS, and only those", %{
      conn: conn,
      integration: integration
    } do
      {:ok, %{uuid: other}} = Integrations.add_connection("twilio", "Second line")
      {:ok, %{uuid: not_sms}} = Integrations.add_connection("openrouter", "An AI key")

      {:ok, view, _} = live(conn, @path)

      assert has_element?(view, "#sms-integration option[value='#{integration}']")
      assert has_element?(view, "#sms-integration option[value='#{other}']", "Second line")
      refute has_element?(view, "#sms-integration option[value='#{not_sms}']")
      refute has_element?(view, "#sms-integration", "An AI key")
      assert has_element?(view, "#sms-integrations-link.min-h-10")
    end

    test "a connection the page did not offer is refused", %{conn: conn, integration: integration} do
      {:ok, %{uuid: not_sms}} = Integrations.add_connection("openrouter", "An AI key")
      {:ok, view, _} = live(conn, @path)

      save(view, params(integration, %{"integration_uuid" => not_sms}))

      assert Config.integration_uuid() == integration
      assert has_element?(view, "#sms-form-errors")
    end

    test "no connection set: the banner says so", %{conn: conn} do
      put_config!(:integration_uuid, "")
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-connection-banner")
    end

    test "a connection in an error state: the banner says so", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, "#sms-connection-banner")

      assert :ok = Integrations.record_validation(integration, {:error, "bad credentials"})

      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-connection-banner")
    end
  end

  describe "saving" do
    test "writes every setting and one activity entry without numbers", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)

      save(view, params(integration))

      assert Config.get(:window_days) == [1, 2, 3, 4, 5]
      assert Config.get(:window_from) == "08:30"
      assert Config.get(:window_to) == "17:45"
      assert Config.get(:timezone) == "Europe/Tallinn"
      assert Config.limit_user_day() == 7
      assert Config.limit_global_day() == 70
      assert Config.retention_days() == 30
      assert Config.summary_threshold() == 3
      assert Config.allowlist() == ["+37255550001", "+37255550002"]
      assert Config.mode() == :log_only

      assert [entry] = entries("sms.settings_changed")
      assert "limit_user_day" in entry.metadata["keys"]
      assert "allowlist" in entry.metadata["keys"]
      assert has_element?(view, "#flash-info")

      # core's settings history records the old and the new value of a setting:
      # the allowed numbers must not reach the activity feed that way
      for entry <- Repo.all(Entry) do
        refute inspect(entry.metadata) =~ "5555000", "a number reached the activity feed"
      end

      assert Repo.exists?(
               from(e in Entry,
                 where:
                   e.action == "setting.changed" and
                     fragment("?->>'key' = 'sms_limit_user_day'", e.metadata)
               )
             )
    end

    test "through the form, as a browser submits it", %{conn: conn, integration: integration} do
      {:ok, view, _} = live(conn, @path)

      view
      |> form("#sms-settings-form",
        settings: %{
          mode: "allowlist",
          allowlist: "+37255550009",
          window_from: "10:00",
          window_to: "16:00",
          limit_user_day: "3"
        }
      )
      |> render_submit()

      assert Config.mode() == :allowlist
      assert Config.allowlist() == ["+37255550009"]
      assert Config.limit_user_day() == 3
      assert Config.integration_uuid() == integration
    end

    test "a save that changes nothing writes no activity entry", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)
      save(view, params(integration))
      save(view, params(integration))

      assert length(entries("sms.settings_changed")) == 1
    end

    test "the allowlist takes commas and refuses a number with no country code", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)

      save(
        view,
        params(integration, %{"allowlist" => "+37255550001, +37255550002; 00 372 5555 0003"})
      )

      assert Config.allowlist() == ["+37255550001", "+37255550002", "+37255550003"]

      save(view, params(integration, %{"allowlist" => "+37255550001\n5555 1234"}))
      assert has_element?(view, "#sms-form-errors")
      assert Config.allowlist() == ["+37255550001", "+37255550002", "+37255550003"]
    end

    test "from must be before to", %{conn: conn, integration: integration} do
      {:ok, view, _} = live(conn, @path)

      save(view, params(integration, %{"window_from" => "18:00", "window_to" => "09:00"}))
      assert has_element?(view, "#sms-form-errors")
      assert Config.get(:window_from) == "09:00"

      save(view, params(integration, %{"window_from" => "09:00", "window_to" => "09:00"}))
      assert has_element?(view, "#sms-form-errors")
      assert Config.get(:window_to) == "18:00"
    end

    test "crafted values are refused, and nothing is stored", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)

      for bad <- [
            %{"mode" => "yolo"},
            %{"mode" => ""},
            %{"window_from" => "25:00"},
            %{"window_to" => "nine"},
            %{"days" => ["9"]},
            %{"days" => [""]},
            %{"days" => "1"},
            %{"limit_user_day" => "-1"},
            %{"limit_user_day" => "0"},
            %{"limit_global_day" => "lots"},
            %{"retention_days" => "-5"},
            %{"summary_threshold" => "0"},
            %{"timezone" => "Mars/Olympus"},
            %{"integration_uuid" => "not-a-uuid"}
          ] do
        save(view, params(integration, bad))
        assert has_element?(view, "#sms-form-errors"), "accepted #{inspect(bad)}"
      end

      assert Config.limit_user_day() == 20
      assert Config.mode() == :log_only
      assert entries("sms.settings_changed") == []

      # a LiveView event is JSON: numbers, booleans, lists and maps are not the
      # strings the form sends, and are refused (never stored, never a crash)
      for bad <- [
            %{"limit_user_day" => 5},
            %{"limit_global_day" => 5.5},
            %{"retention_days" => 0},
            %{"summary_threshold" => true},
            %{"window_enabled" => true},
            %{"window_enabled" => false},
            %{"mode" => true},
            %{"mode" => ["live"]},
            %{"mode" => %{"x" => "y"}},
            %{"days" => [1, 2]},
            %{"days" => [["1"]]},
            %{"days" => %{"1" => "1"}},
            %{"window_from" => 900},
            %{"window_to" => nil},
            %{"allowlist" => ["+37255550001"]},
            %{"timezone" => 5},
            %{"integration_uuid" => 5}
          ] do
        # `render_submit/3` would send every value as a string: the hook sends the raw event
        render_hook(view, "save", %{"settings" => params(integration, bad)})
        assert has_element?(view, "#sms-form-errors"), "accepted #{inspect(bad)}"
      end

      assert Config.limit_user_day() == 20
      # the window is off in this setup: a boolean `true` must not read as anything
      assert Config.get(:window_enabled) == false
      assert Config.mode() == :log_only

      # events without the form's fields do not crash the page
      render_hook(view, "save", %{})
      render_hook(view, "save", %{"settings" => "x"})
      render_hook(view, "validate", %{})
      render_hook(view, "no_such_event", %{})
      assert has_element?(view, "#sms-settings-form")
    end
  end

  describe "switching to live" do
    test "asks first, and changes nothing until the operator confirms", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, "#sms-live-confirm")

      save(view, params(integration, %{"mode" => "live"}))

      assert has_element?(view, "#sms-live-confirm")
      assert Config.mode() == :log_only

      view |> element("#sms-live-confirm-yes") |> render_click()

      assert Config.mode() == :live
      refute has_element?(view, "#sms-live-confirm")
      refute has_element?(view, "#sms-mode-banner")
      assert Config.limit_user_day() == 7

      assert [entry] = entries("sms.mode_changed")
      assert entry.metadata["from"] == "log_only"
      assert entry.metadata["to"] == "live"
    end

    test "a cancel leaves everything as it was", %{conn: conn, integration: integration} do
      {:ok, view, _} = live(conn, @path)
      save(view, params(integration, %{"mode" => "live", "limit_user_day" => "9"}))

      view |> element("#sms-live-confirm-no") |> render_click()

      refute has_element?(view, "#sms-live-confirm")
      assert Config.mode() == :log_only
      assert Config.limit_user_day() == 20
    end

    test "staying live asks nothing", %{conn: conn, integration: integration} do
      live!()
      {:ok, view, _} = live(conn, @path)

      save(view, params(integration, %{"mode" => "live"}))
      refute has_element?(view, "#sms-live-confirm")
      assert Config.limit_user_day() == 7
    end

    test "a crafted confirmation with nothing pending does nothing", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      render_hook(view, "confirm_live", %{})
      assert Config.mode() == :log_only
    end
  end

  describe "working hours and the time zone" do
    test "switching the window on without a valid zone is refused, with a banner", %{
      conn: conn,
      integration: integration
    } do
      put_config!(:window_enabled, false)
      put_config!(:timezone, "")
      legacy_site_zone!()

      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, "#sms-timezone-banner")

      save(view, params(integration, %{"window_enabled" => "true", "timezone" => ""}))

      assert has_element?(view, "#sms-timezone-banner")
      assert has_element?(view, "#sms-form-errors")
      assert Config.get(:window_enabled) == false
    end

    test "the window may be switched off without a zone", %{conn: conn, integration: integration} do
      put_config!(:timezone, "")
      legacy_site_zone!()

      {:ok, view, _} = live(conn, @path)
      save(view, params(integration, %{"window_enabled" => "false", "timezone" => ""}))

      refute has_element?(view, "#sms-form-errors")
      assert Config.get(:window_enabled) == false
    end

    test "an enabled window with no zone shows the banner on open", %{conn: conn} do
      put_config!(:window_enabled, true)
      put_config!(:timezone, "")
      legacy_site_zone!()

      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-timezone-banner")
    end

    test "a valid zone, chosen with the window, is saved", %{conn: conn, integration: integration} do
      put_config!(:window_enabled, false)
      put_config!(:timezone, "")
      legacy_site_zone!()

      {:ok, view, _} = live(conn, @path)

      save(
        view,
        params(integration, %{"window_enabled" => "true", "timezone" => "Europe/Tallinn"})
      )

      refute has_element?(view, "#sms-timezone-banner")
      assert Config.get(:window_enabled) == true
      assert Config.get(:timezone) == "Europe/Tallinn"
    end
  end

  describe "retention" do
    test "warns about keeping the log for ever", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, "#sms-retention-warning")

      view |> form("#sms-settings-form", settings: %{retention_days: "0"}) |> render_change()
      assert has_element?(view, "#sms-retention-warning")

      put_config!(:retention_days, 0)
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-retention-warning")
    end
  end

  describe "the callback address" do
    test "is shown read-only when the site is public", %{conn: conn, integration: integration} do
      {:ok, view, _} = live(conn, @path)

      assert has_element?(
               view,
               "#sms-callback-url[readonly][value*='/webhooks/sms/twilio/#{integration}']"
             )

      refute has_element?(view, "#sms-callback-warning")
    end

    test "carries a warning when the site is not public", %{conn: conn} do
      site_url!("http://localhost:4000")
      {:ok, view, _} = live(conn, @path)

      assert has_element?(view, "#sms-callback-url")
      assert has_element?(view, "#sms-callback-warning")
    end
  end

  describe "the Oban queue banner" do
    test "is shown when the host runs queues but not :sms", %{conn: conn} do
      refute Health.queue_missing?()
      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, "#sms-queue-banner")

      # the host runs queues, but not the module's
      stop_supervised!(Oban)

      start_supervised!(
        {Oban,
         name: Oban,
         repo: Repo,
         queues: [default: [limit: 1, paused: true]],
         plugins: false,
         peer: false,
         stage_interval: :infinity,
         notifier: Oban.Notifiers.PG}
      )

      assert Health.queue_missing?()
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-queue-banner")
    end
  end

  describe "the test send" do
    test "in log-only mode makes a logged row of source test and shows its status", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)

      view
      |> form("#sms-test-form", test: %{number: "+372 5555 7777"})
      |> render_submit()

      assert [row] = Repo.all(from(m in PhoenixKitSms.Schemas.Message, where: m.source == "test"))
      assert row.to == "+37255557777"
      assert row.status == "logged"

      assert has_element?(view, "#sms-test-result [data-role=status]", "Logged only")
      assert [entry] = entries("sms.test_sent")
      refute inspect(entry.metadata) =~ "5555"
    end

    test "a number with no country code is refused and nothing is written", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)

      view |> form("#sms-test-form", test: %{number: "5555 7777"}) |> render_submit()

      assert Repo.all(from(m in PhoenixKitSms.Schemas.Message, where: m.source == "test")) == []
      assert has_element?(view, "#sms-test-error")
    end

    test "in live mode the row is queued, and its badge follows the status", %{conn: conn} do
      live!()
      {:ok, view, _} = live(conn, @path)

      view |> form("#sms-test-form", test: %{number: "+37255557778"}) |> render_submit()
      assert has_element?(view, "#sms-test-result [data-role=status]", "Queued")

      [row] = Repo.all(from(m in PhoenixKitSms.Schemas.Message, where: m.source == "test"))
      {:ok, _} = PhoenixKitSms.Messages.transition(row, "sent")
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#sms-test-result [data-role=status]", "Sent")
    end

    # A trial account refuses free text; the template name gets `answer`.
    defp trial_account!(answer \\ &default_reply/1) do
      stub_twilio(fn form ->
        if String.starts_with?(form["Body"], "sms_"),
          do: answer.(form),
          else: {400, %{"code" => 572_006, "message" => "Invalid template name", "status" => 400}}
      end)
    end

    # Sends a test SMS from the page, then runs its job.
    defp test_send_and_run(conn) do
      live!()
      {:ok, view, _} = live(conn, @path)
      view |> form("#sms-test-form", test: %{number: "+37255557779"}) |> render_submit()

      [row] = Repo.all(from(m in PhoenixKitSms.Schemas.Message, where: m.source == "test"))
      assert :ok = perform_job(PhoenixKitSms.Workers.SendWorker, %{"message_uuid" => row.uuid})
      _ = :sys.get_state(view.pid)
      view
    end

    test "on a trial account says at once that a template went instead of the text",
         %{conn: conn} do
      trial_account!()
      view = test_send_and_run(conn)

      assert has_element?(view, "#sms-test-result [data-role=status]", "Sent")
      assert has_element?(view, "#sms-test-trial", "sms_order_confirmation")
      assert has_element?(view, "#sms-test-trial", "was sent instead")
      assert has_element?(view, "#sms-test-trial", "not delivered")
    end

    test "does not claim the template was sent when that request's outcome is unknown",
         %{conn: conn} do
      trial_account!(fn _ -> {:transport_error, :timeout} end)
      view = test_send_and_run(conn)

      assert has_element?(view, "#sms-test-result [data-role=status]", "Sending")
      assert has_element?(view, "#sms-test-trial", "sms_order_confirmation")
      assert has_element?(view, "#sms-test-trial", "was being sent")
      refute has_element?(view, "#sms-test-trial", "was sent")
    end

    test "on a full account says nothing about templates", %{conn: conn} do
      view = test_send_and_run(conn)

      assert has_element?(view, "#sms-test-result [data-role=status]", "Sent")
      refute has_element?(view, "#sms-test-trial")
    end

    test "crafted events do not crash the page", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      render_hook(view, "test_send", %{})
      render_hook(view, "test_send", %{"test" => "x"})
      render_hook(view, "test_send", %{"test" => %{"number" => 5}})
      assert has_element?(view, "#sms-test-form")
    end
  end

  describe "access" do
    test "a user without the sms permission is sent away", %{conn: conn} do
      conn = log_in(conn, user_with(["users"], "stranger"))
      assert {:error, {:live_redirect, %{to: to}}} = live(conn, @path)
      assert to =~ "/admin"
    end

    test "a right taken away while the page is open stops the next save", %{
      conn: conn,
      manager: manager,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)

      # the user loses the role that carries `sms`
      for role <- Roles.get_user_roles(manager), do: Roles.remove_role(manager, role)

      save(view, params(integration, %{"limit_user_day" => "3"}))

      assert Config.limit_user_day() == 20
    end
  end

  describe "a crafted change event" do
    test "with a list where a text belongs leaves the page standing", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)

      for field <- ~w(retention_days limit_user_day timezone allowlist mode) do
        render_hook(view, "validate", %{"settings" => %{field => ["0"]}})
        assert has_element?(view, "#sms-settings-form"), field
      end
    end
  end

  describe "a page that went stale" do
    test "going live is asked for, whatever the page believed the mode was", %{
      conn: conn,
      integration: integration
    } do
      live!()
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-mode-live[checked]")

      # another administrator switches back, behind this page's back
      put_config!(:mode, "log_only")

      save(view, params(integration, %{"mode" => "live", "limit_user_day" => "9"}))

      # the form still said "live", which is not a change the operator made: the
      # other administrator's mode stays, and nothing went live unasked
      assert Config.mode() == :log_only
      refute has_element?(view, "#sms-live-confirm")
      assert Config.limit_user_day() == 9
    end

    test "a change to live from a page showing another mode waits for the click", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)

      save(view, params(integration, %{"mode" => "live"}))
      assert has_element?(view, "#sms-live-confirm")
      assert Config.mode() == :log_only

      # the entry says where the change started from at the moment of the write,
      # not what the page showed
      put_config!(:mode, "allowlist")
      view |> element("#sms-live-confirm-yes") |> render_click()

      assert Config.mode() == :live
      assert [entry] = entries("sms.mode_changed")
      assert entry.metadata["from"] == "allowlist"
    end

    test "a setting another administrator changed is not written over", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)
      put_config!(:limit_user_day, 9)

      # this page still shows 20 for the limit, and the operator changed only the retention
      save(view, params(integration, %{"limit_user_day" => "20", "retention_days" => "45"}))

      assert Config.limit_user_day() == 9
      assert Config.retention_days() == 45
      assert [entry] = entries("sms.settings_changed")
      refute "limit_user_day" in entry.metadata["keys"]
      assert "retention_days" in entry.metadata["keys"]
    end

    test "a setting both changed stays as the other one set it, and the page says so", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)
      put_config!(:limit_user_day, 9)

      save(view, params(integration, %{"limit_user_day" => "5"}))

      assert Config.limit_user_day() == 9
      assert has_element?(view, "#flash-error")
      # what the operator typed stays in the form; the message names the other
      # administrator's value
      assert has_element?(view, "#sms-limit-user[value='5']")
      assert view |> element("#flash-error") |> render() =~ "(9)"
    end

    test "a conflict on the allowlist keeps the list the operator typed", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)
      put_config!(:allowlist, ["+37255559999"])

      typed = "+37255550001\n+37255550002\n+37255550003"
      save(view, params(integration, %{"allowlist" => typed}))

      # the other administrator's list is stored and the typed one is not lost
      assert Config.allowlist() == ["+37255559999"]
      html = view |> element("#sms-allowlist") |> render()
      assert html =~ "+37255550003"
      assert html =~ "+37255550001"
      assert has_element?(view, "#flash-error")

      # saving it again is an explicit decision: it replaces the other list
      save(view, params(integration, %{"allowlist" => typed}))
      assert Config.allowlist() == ["+37255550001", "+37255550002", "+37255550003"]
    end

    test "nothing to save, on a page that is stale, refreshes it", %{conn: conn} do
      live!()
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-mode-live[checked]")
      refute has_element?(view, "#sms-mode-banner")

      same = SettingsForm.values()
      put_config!(:mode, "log_only")

      save(view, same)

      # the page no longer says "Live" while nothing is sent
      refute has_element?(view, "#sms-mode-live[checked]")
      assert has_element?(view, "#sms-mode-log_only[checked]")
      assert has_element?(view, "#sms-mode-banner")
      assert has_element?(view, "#flash-error")

      # and a following save is not silently dropped as "unchanged"
      save(view, Map.put(same, "limit_user_day", "11") |> Map.put("mode", "log_only"))
      assert Config.limit_user_day() == 11
    end

    test "going live is decided against what is stored when the operator confirms", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)
      save(view, params(integration, %{"mode" => "live", "limit_user_day" => "9"}))
      assert has_element?(view, "#sms-live-confirm")

      # between Save and the click another administrator changes the limit
      put_config!(:limit_user_day, 15)
      view |> element("#sms-live-confirm-yes") |> render_click()

      assert Config.mode() == :live
      # not written over with the value typed before
      assert Config.limit_user_day() == 15
      assert has_element?(view, "#flash-error")
    end

    test "a save that is not a change to live drops the question that waited", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)
      save(view, params(integration, %{"mode" => "live", "limit_user_day" => "9"}))
      assert has_element?(view, "#sms-live-confirm")

      save(view, params(integration, %{"mode" => "log_only", "limit_user_day" => "11"}))
      refute has_element?(view, "#sms-live-confirm")

      render_hook(view, "confirm_live", %{})
      assert Config.mode() == :log_only
      assert Config.limit_user_day() == 11
    end
  end

  describe "a save that fails half way" do
    test "records the keys that were written, and says which", %{
      conn: conn,
      integration: integration
    } do
      # the database refuses the retention, which is written after the allowlist
      Repo.query!("""
      CREATE FUNCTION sms_refuse_retention() RETURNS trigger AS $$
      BEGIN
        IF NEW.key = 'sms_retention_days' THEN RAISE EXCEPTION 'refused'; END IF;
        RETURN NEW;
      END; $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER sms_refuse_retention BEFORE INSERT OR UPDATE ON phoenix_kit_settings
      FOR EACH ROW EXECUTE FUNCTION sms_refuse_retention()
      """)

      {:ok, view, _} = live(conn, @path)

      save(view, params(integration, %{"allowlist" => "+37255550044", "retention_days" => "11"}))

      assert Config.allowlist() == ["+37255550044"]
      assert Config.retention_days() == 90

      assert [entry] = entries("sms.settings_changed")
      assert "allowlist" in entry.metadata["keys"]
      refute "retention_days" in entry.metadata["keys"]
      refute inspect(entry.metadata) =~ "5555"

      assert has_element?(view, "#flash-error")
    end

    test "the message of the failure is not overwritten by the conflict message", %{
      conn: conn,
      integration: integration
    } do
      Repo.query!("""
      CREATE FUNCTION sms_refuse_retention() RETURNS trigger AS $$
      BEGIN
        IF NEW.key = 'sms_retention_days' THEN RAISE EXCEPTION 'refused'; END IF;
        RETURN NEW;
      END; $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER sms_refuse_retention BEFORE INSERT OR UPDATE ON phoenix_kit_settings
      FOR EACH ROW EXECUTE FUNCTION sms_refuse_retention()
      """)

      {:ok, view, _} = live(conn, @path)
      put_config!(:limit_user_day, 9)

      save(view, params(integration, %{"limit_user_day" => "5", "retention_days" => "11"}))

      flash = view |> element("#flash-error") |> render()
      assert flash =~ "could not be"
      assert flash =~ "stays as they set it"
    end
  end

  describe "the numbers have limits" do
    test "past the largest, or under the smallest, nothing is stored", %{
      conn: conn,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)

      for {field, bad} <- [
            {"retention_days", "3651"},
            {"retention_days", "10000000"},
            {"retention_days", "1" <> String.duplicate("0", 30)},
            {"limit_user_day", "10001"},
            {"limit_user_day", "0"},
            {"limit_global_day", "1000001"},
            {"summary_threshold", "1"},
            {"summary_threshold", "51"}
          ] do
        save(view, params(integration, %{field => bad}))
        assert has_element?(view, "#sms-form-errors"), "accepted #{field} #{bad}"
      end

      assert Config.retention_days() == 90
      assert Config.limit_user_day() == 20
      assert Config.limit_global_day() == 200
      assert Config.summary_threshold() == 2
    end

    test "the inputs carry the bounds", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-retention[min='0'][max='3650']")
      assert has_element?(view, "#sms-limit-user[min='1'][max='10000']")
      assert has_element?(view, "#sms-limit-global[min='1'][max='1000000']")
      assert has_element?(view, "#sms-threshold[min='2'][max='50']")
    end

    test "the largest values are accepted", %{conn: conn, integration: integration} do
      {:ok, view, _} = live(conn, @path)

      save(
        view,
        params(integration, %{
          "retention_days" => "3650",
          "limit_user_day" => "10000",
          "limit_global_day" => "1000000",
          "summary_threshold" => "50"
        })
      )

      assert Config.retention_days() == 3650
      assert Config.summary_threshold() == 50
    end
  end

  describe "the test send, more" do
    test "a stopped message shows why", %{conn: conn} do
      put_config!(:mode, "allowlist")
      {:ok, view, _} = live(conn, @path)

      view |> form("#sms-test-form", test: %{number: "+37255559999"}) |> render_submit()

      assert has_element?(view, "#sms-test-result [data-role=status]", "Stopped")
      assert has_element?(view, "#sms-test-reason", "allowed")
    end

    test "one person may make five in a minute", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)

      for n <- 1..5 do
        view |> form("#sms-test-form", test: %{number: "+3725555000#{n}"}) |> render_submit()
        refute has_element?(view, "#sms-test-error")
      end

      view |> form("#sms-test-form", test: %{number: "+37255556000"}) |> render_submit()

      assert has_element?(view, "#sms-test-error")

      assert Repo.aggregate(
               from(m in PhoenixKitSms.Schemas.Message, where: m.source == "test"),
               :count
             ) == 5
    end

    test "and twenty a day, with a message that says so", %{conn: conn, manager: manager} do
      for n <- 1..20 do
        row =
          insert_message!(%{
            source: "test",
            to: "+3725555#{String.pad_leading("#{n}", 4, "0")}",
            tags: %{"_test_actor" => manager.uuid}
          })

        # outside the last minute, inside the last day
        age!(row, 3600)
      end

      {:ok, view, _} = live(conn, @path)
      view |> form("#sms-test-form", test: %{number: "+37255556000"}) |> render_submit()

      assert has_element?(view, "#sms-test-error", "today")

      assert Repo.aggregate(
               from(m in PhoenixKitSms.Schemas.Message, where: m.source == "test"),
               :count
             ) == 20
    end

    test "the day's count is the person's own", %{conn: conn} do
      other = user_with(["sms"], "other2")

      for n <- 1..20 do
        row =
          insert_message!(%{
            source: "test",
            to: "+3725555#{String.pad_leading("#{n}", 4, "0")}",
            tags: %{"_test_actor" => other.uuid}
          })

        age!(row, 3600)
      end

      {:ok, view, _} = live(conn, @path)
      view |> form("#sms-test-form", test: %{number: "+37255556000"}) |> render_submit()
      refute has_element?(view, "#sms-test-error")
    end

    test "the cap is per person", %{conn: conn} do
      other = user_with(["sms"], "other")

      other_conn =
        log_in(Phoenix.ConnTest.build_conn() |> Plug.Test.init_test_session(%{}), other)

      {:ok, view, _} = live(conn, @path)

      for n <- 1..5,
          do:
            view |> form("#sms-test-form", test: %{number: "+3725555000#{n}"}) |> render_submit()

      {:ok, other_view, _} = live(other_conn, @path)
      other_view |> form("#sms-test-form", test: %{number: "+37255556001"}) |> render_submit()
      refute has_element?(other_view, "#sms-test-error")
      assert has_element?(other_view, "#sms-test-result")
    end
  end

  describe "a right taken away while the page is open, more" do
    test "the confirmation of going live is refused", %{
      conn: conn,
      manager: manager,
      integration: integration
    } do
      {:ok, view, _} = live(conn, @path)
      save(view, params(integration, %{"mode" => "live"}))
      assert has_element?(view, "#sms-live-confirm")

      for role <- Roles.get_user_roles(manager), do: Roles.remove_role(manager, role)

      render_hook(view, "confirm_live", %{})
      assert Config.mode() == :log_only
    end

    test "a test send is refused", %{conn: conn, manager: manager} do
      {:ok, view, _} = live(conn, @path)
      for role <- Roles.get_user_roles(manager), do: Roles.remove_role(manager, role)

      render_hook(view, "test_send", %{"test" => %{"number" => "+37255550123"}})
      assert Repo.all(from(m in PhoenixKitSms.Schemas.Message, where: m.source == "test")) == []
    end

    test "the status of the test row is not read after it", %{conn: conn, manager: manager} do
      live!()
      {:ok, view, _} = live(conn, @path)
      view |> form("#sms-test-form", test: %{number: "+37255550124"}) |> render_submit()
      [row] = Repo.all(from(m in PhoenixKitSms.Schemas.Message, where: m.source == "test"))

      for role <- Roles.get_user_roles(manager), do: Roles.remove_role(manager, role)

      {:ok, _} = PhoenixKitSms.Messages.transition(row, "sent")
      assert_redirect(view, "/admin")
    end
  end

  describe "who is told when SMS stop going out" do
    defp choose(view, uuids),
      do:
        view
        |> form("#sms-watchers-form")
        |> render_submit(%{"watchers" => %{"uuids" => ["" | uuids]}})

    defp watcher(user), do: "#sms-watcher-#{user.uuid}"

    test "offers the Owners and the people with the sms permission, and nobody else", %{
      conn: conn,
      manager: manager
    } do
      owner = owner_fixture()
      stranger = user_with(["users"], "stranger")

      {:ok, view, _} = live(conn, @path)

      assert has_element?(view, "#sms-watchers-form", "Who is told when SMS stop going out")
      assert has_element?(view, "#sms-watchers-none", "Nobody chosen: every Owner is told")
      assert has_element?(view, watcher(owner))
      assert has_element?(view, watcher(manager))
      assert has_element?(view, "#sms-watchers-form", manager.email)
      refute has_element?(view, watcher(stranger))
      refute has_element?(view, "#sms-watchers-form input[type=checkbox][checked]")
    end

    test "saves the choice, and an entry that names the key only", %{
      conn: conn,
      manager: manager
    } do
      {:ok, view, _} = live(conn, @path)

      choose(view, [manager.uuid])

      assert Config.alert_watchers() == [manager.uuid]
      assert has_element?(view, "#{watcher(manager)}[checked]")
      refute has_element?(view, "#sms-watchers-none")
      assert [%{metadata: %{"keys" => ["alert_watchers"]}}] = entries("sms.settings_changed")

      choose(view, [])

      assert Config.alert_watchers() == []
      assert has_element?(view, "#sms-watchers-none")
    end

    # Nothing is built by hand here: what the template renders is what is sent.
    test "the form as rendered sends the ticked users", %{conn: conn, manager: manager} do
      owner = owner_fixture()
      {:ok, _} = Config.put_alert_watchers([manager.uuid])
      {:ok, view, _} = live(conn, @path)

      view |> form("#sms-watchers-form") |> render_submit()

      assert Config.alert_watchers() == [manager.uuid]
      assert render(view) =~ "Nothing to save"

      # `form/3` refuses a name or a value that no input of the form has
      view
      |> form("#sms-watchers-form", %{"watchers" => %{"uuids" => [manager.uuid, owner.uuid]}})
      |> render_submit()

      assert Enum.sort(Config.alert_watchers()) == Enum.sort([manager.uuid, owner.uuid])
    end

    test "saving the same choice writes no entry", %{conn: conn, manager: manager} do
      {:ok, _} = Config.put_alert_watchers([manager.uuid])
      {:ok, view, _} = live(conn, @path)

      choose(view, [manager.uuid])

      assert entries("sms.settings_changed") == []
    end

    test "someone the page did not offer is not saved", %{conn: conn, manager: manager} do
      stranger = user_with(["users"], "stranger")
      {:ok, view, _} = live(conn, @path)

      for forged <- [stranger.uuid, "nope"] do
        render_hook(view, "save_watchers", %{
          "watchers" => %{"uuids" => [manager.uuid, forged]}
        })

        assert Config.alert_watchers() == []
      end

      assert render(view) =~ "Choose people from the list."
    end

    test "a watcher who lost the right stays on the list and can be taken off", %{conn: conn} do
      former = user_with(["users"], "former")
      {:ok, _} = Config.put_alert_watchers([former.uuid])

      {:ok, view, _} = live(conn, @path)

      assert has_element?(view, "#{watcher(former)}[checked]")
      choose(view, [])
      assert Config.alert_watchers() == []
    end

    test "a save from a page that is behind is refused, and the page shows the list as it is", %{
      conn: conn,
      manager: manager
    } do
      owner = owner_fixture()
      {:ok, view, _} = live(conn, @path)
      # another administrator saves meanwhile
      {:ok, _} = Config.put_alert_watchers([owner.uuid])

      choose(view, [manager.uuid])

      assert Config.alert_watchers() == [owner.uuid]
      assert render(view) =~ "The settings were changed by someone else."
      assert has_element?(view, "#{watcher(owner)}[checked]")
      refute has_element?(view, "#{watcher(manager)}[checked]")
      assert entries("sms.settings_changed") == []

      # the page now starts from that list, so the next save is a decision
      choose(view, [manager.uuid])
      assert Config.alert_watchers() == [manager.uuid]
    end

    test "an untouched Save on a page that is behind does not bring the old list back", %{
      conn: conn,
      manager: manager
    } do
      {:ok, _} = Config.put_alert_watchers([manager.uuid])
      {:ok, view, _} = live(conn, @path)
      {:ok, _} = Config.put_alert_watchers([])

      view |> form("#sms-watchers-form") |> render_submit()

      assert Config.alert_watchers() == []
    end

    test "a user deleted while the page was open is not written", %{
      conn: conn,
      manager: manager
    } do
      leaver = user_with(["sms"], "leaver")
      {:ok, view, _} = live(conn, @path)
      Repo.delete_all(from(u in PhoenixKit.Users.Auth.User, where: u.uuid == ^leaver.uuid))

      choose(view, [manager.uuid, leaver.uuid])

      assert Config.alert_watchers() == [manager.uuid]
      refute has_element?(view, watcher(leaver))
    end

    test "says that every Owner is told when everyone chosen is deactivated", %{
      conn: conn,
      manager: manager
    } do
      leaver = user_with(["sms"], "leaver")
      {:ok, _} = Config.put_alert_watchers([leaver.uuid])

      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, "#sms-watchers-inactive")

      Repo.update_all(from(u in PhoenixKit.Users.Auth.User, where: u.uuid == ^leaver.uuid),
        set: [is_active: false]
      )

      {:ok, view, _} = live(conn, @path)

      assert has_element?(
               view,
               "#sms-watchers-inactive",
               "Everyone chosen is deactivated: every Owner is told"
             )

      refute has_element?(view, "#sms-watchers-none")
      assert has_element?(view, "#{watcher(leaver)}[checked]")

      choose(view, [leaver.uuid, manager.uuid])
      refute has_element?(view, "#sms-watchers-inactive")
    end

    test "only watchers who are gone reads as nobody chosen", %{conn: conn} do
      {:ok, _} = Config.put_alert_watchers([Ecto.UUID.generate()])

      {:ok, view, _} = live(conn, @path)

      assert has_element?(view, "#sms-watchers-none")
    end

    test "a right taken away while the page is open stops the save", %{
      conn: conn,
      manager: manager
    } do
      {:ok, view, _} = live(conn, @path)
      for role <- Roles.get_user_roles(manager), do: Roles.remove_role(manager, role)

      choose(view, [manager.uuid])

      assert Config.alert_watchers() == []
    end

    test "a crafted event leaves the page standing", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)

      for params <- [%{}, %{"watchers" => "x"}, %{"watchers" => %{"uuids" => "x"}}] do
        render_hook(view, "save_watchers", params)
      end

      assert has_element?(view, "#sms-watchers-form")
      assert Config.alert_watchers() == []
    end
  end

  describe "a module that is switched off" do
    test "refuses the page", %{conn: conn} do
      {:ok, _} = PhoenixKitSms.disable_system()
      assert {:error, {:live_redirect, %{to: to}}} = live(conn, @path)
      assert to =~ "/admin"
    end
  end
end
