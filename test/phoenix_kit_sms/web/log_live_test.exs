defmodule PhoenixKitSms.Web.LogLiveTest do
  @moduledoc """
  The SMS log page (`/admin/sms`): a stream of the log with filters, the
  details of a row with the event timeline, live status updates, and the
  permission gate.
  """

  use PhoenixKitSms.LiveCase

  alias PhoenixKit.Users.Roles
  alias PhoenixKitSms.Messages

  @path "/en/admin/sms"

  setup %{conn: conn} do
    manager = user_with(["sms"], "manager")
    %{conn: log_in(conn, manager), manager: manager}
  end

  defp row(view_or_uuid), do: "#sms-message-#{uuid(view_or_uuid)}"
  defp uuid(%{uuid: uuid}), do: uuid
  defp uuid(uuid) when is_binary(uuid), do: uuid

  describe "the list" do
    test "streams the rows of the log, newest first", %{conn: conn} do
      old = insert_message!(%{body: "Older text"}) |> age!(3600)
      new = insert_message!(%{body: "Newer text", status: "delivered"})

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#sms-log")
      assert has_element?(view, "#sms-filters")
      assert has_element?(view, row(old))
      assert has_element?(view, row(new))
      assert has_element?(view, row(new), "Newer text")
      assert has_element?(view, "#{row(new)} [data-role=status]", "Delivered")
      refute has_element?(view, "#sms-empty")

      html = render(view)
      assert :binary.match(html, uuid(new)) < :binary.match(html, uuid(old))
    end

    test "cuts a long text in the list and shows the whole in the details", %{conn: conn} do
      long = String.duplicate("word ", 60) <> "THE-END"
      msg = insert_message!(%{body: long})

      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, row(msg), "THE-END")

      view |> element("#sms-toggle-#{msg.uuid}") |> render_click()
      assert has_element?(view, "#sms-details-#{msg.uuid}", "THE-END")
    end

    test "an empty log says so, and an empty filter result says that", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-empty")

      insert_message!()
      {:ok, view, _} = live(conn, @path <> "?status=failed")
      assert has_element?(view, "#sms-empty")
      assert has_element?(view, "#sms-clear-filters.min-h-10")
    end

    test "hides the module's internal tags (keys that start with an underscore)", %{conn: conn} do
      msg =
        insert_message!(%{
          tags: %{"_respect_window" => true, "order" => "A-17", "_secret" => "hide-me"}
        })

      {:ok, view, _} = live(conn, @path)
      view |> element("#sms-toggle-#{msg.uuid}") |> render_click()

      assert has_element?(view, "#sms-tags-#{msg.uuid}", "order")
      assert has_element?(view, "#sms-tags-#{msg.uuid}", "A-17")
      refute has_element?(view, "#sms-tags-#{msg.uuid}", "_respect_window")
      refute has_element?(view, "#sms-details-#{msg.uuid}", "hide-me")
    end
  end

  describe "filters" do
    setup do
      %{
        delivered: insert_message!(%{status: "delivered", body: "d", to: "+37255550001"}),
        failed:
          insert_message!(%{status: "failed", body: "f", to: "+37255550002", source: "test"}),
        old: insert_message!(%{status: "sent", body: "o", to: "+37255550003"}) |> age!(3 * 86_400)
      }
    end

    test "by status", %{conn: conn, delivered: d, failed: f} do
      {:ok, view, _} = live(conn, @path)

      view |> form("#sms-filters", filters: %{status: "failed"}) |> render_change()

      assert has_element?(view, row(f))
      refute has_element?(view, row(d))
      assert_patched(view, @path <> "?status=failed")
    end

    test "by source", %{conn: conn, delivered: d, failed: f} do
      {:ok, view, _} = live(conn, @path)
      view |> form("#sms-filters", filters: %{source: "test"}) |> render_change()

      assert has_element?(view, row(f))
      refute has_element?(view, row(d))
    end

    test "by period", %{conn: conn, delivered: d, old: old} do
      {:ok, view, _} = live(conn, @path)
      view |> form("#sms-filters", filters: %{period: "24h"}) |> render_change()

      assert has_element?(view, row(d))
      refute has_element?(view, row(old))
    end

    test "by a part of the number, typed with spaces", %{conn: conn, delivered: d, failed: f} do
      {:ok, view, _} = live(conn, @path)
      view |> form("#sms-filters", filters: %{number: "5555 0002"}) |> render_change()

      assert has_element?(view, row(f))
      refute has_element?(view, row(d))
    end

    test "by user's e-mail", %{conn: conn} do
      person = user_fixture("recipient")
      mine = insert_message!(%{user_uuid: person.uuid, body: "mine"})
      other = insert_message!(%{body: "other"})

      {:ok, view, _} = live(conn, @path)
      view |> form("#sms-filters", filters: %{user: person.email}) |> render_change()

      assert has_element?(view, row(mine))
      refute has_element?(view, row(other))

      view |> form("#sms-filters", filters: %{user: "nobody@example.com"}) |> render_change()
      refute has_element?(view, row(mine))
      assert has_element?(view, "#sms-empty")
    end

    test "the filters come from the address, so a page can be shared", %{
      conn: conn,
      failed: f,
      delivered: d
    } do
      {:ok, view, _} = live(conn, @path <> "?status=failed&source=test")

      assert has_element?(view, row(f))
      refute has_element?(view, row(d))

      assert has_element?(
               view,
               "#sms-filters select[name='filters[status]'] option[selected][value=failed]"
             )
    end

    test "crafted values are ignored, not trusted", %{conn: conn, delivered: d} do
      {:ok, view, _} =
        live(
          conn,
          @path <> "?status=%27%3B+drop&source=x&period=forever&page=-4&user=%00&number=%25"
        )

      assert has_element?(view, row(d))
    end
  end

  describe "pages" do
    test "the log is cut into pages", %{conn: conn} do
      for n <- 1..27, do: insert_message!(%{body: "m#{n}"})

      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-pagination")
      assert view |> render() |> count_rows() == 25

      {:ok, view, _} = live(conn, @path <> "?page=2")
      assert view |> render() |> count_rows() == 2
    end

    test "a page past the end shows the last one", %{conn: conn} do
      for n <- 1..27, do: insert_message!(%{body: "m#{n}"})

      {:ok, view, _} = live(conn, @path <> "?page=999")
      assert view |> render() |> count_rows() == 2
      refute has_element?(view, "#sms-empty")
    end

    defp count_rows(html) do
      html |> LazyHTML.from_fragment() |> LazyHTML.query("[data-role=message]") |> Enum.count()
    end
  end

  describe "details" do
    test "show the event timeline, and a second click closes them", %{conn: conn} do
      msg = insert_message!(%{status: "sent", provider_message_id: "SM1"})

      {:ok, first} =
        Messages.record_event(msg, %{event_type: "callback", provider_status: "sent"})

      {:ok, _} =
        Messages.record_event(msg, %{
          event_type: "callback",
          provider_status: "delivered",
          occurred_at: DateTime.add(DateTime.utc_now(), 5, :second)
        })

      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, "#sms-events-#{msg.uuid}")

      view |> element("#sms-toggle-#{msg.uuid}") |> render_click()
      assert has_element?(view, "#sms-events-#{msg.uuid}")
      assert has_element?(view, "#sms-event-#{first.uuid}")
      assert has_element?(view, "#sms-events-#{msg.uuid} [data-role=event]", "Delivered")

      view |> element("#sms-toggle-#{msg.uuid}") |> render_click()
      refute has_element?(view, "#sms-events-#{msg.uuid}")
    end

    test "a row without events says so; an error code is named", %{conn: conn} do
      msg = insert_message!(%{status: "blocked", error_code: "limit_user"})

      {:ok, view, _} = live(conn, @path)
      view |> element("#sms-toggle-#{msg.uuid}") |> render_click()

      assert has_element?(view, "#sms-events-#{msg.uuid} [data-role=no-events]")
      assert has_element?(view, "#sms-details-#{msg.uuid} [data-role=error]")
    end

    test "a message that went out as a trial template says so, apart from the reports",
         %{conn: conn} do
      msg = insert_message!(%{status: "sent", body: "Own text", provider_message_id: "SM7"})
      unsure = insert_message!(%{status: "sending", body: "Own text"})
      plain = insert_message!(%{status: "sent"})

      for row <- [msg, unsure] do
        {:ok, _} =
          Messages.record_event(row, %{
            event_type: "trial_template",
            payload: %{"template" => "sms_delivery_updates"}
          })
      end

      {:ok, view, _} = live(conn, @path)
      view |> element("#sms-toggle-#{msg.uuid}") |> render_click()
      view |> element("#sms-toggle-#{unsure.uuid}") |> render_click()
      view |> element("#sms-toggle-#{plain.uuid}") |> render_click()

      doubt = "#sms-details-#{unsure.uuid} [data-role=trial-template]"
      assert has_element?(view, doubt, "was being sent")
      assert has_element?(view, doubt, "sms_delivery_updates")
      refute has_element?(view, doubt, "was sent")

      note = "#sms-details-#{msg.uuid} [data-role=trial-template]"
      assert has_element?(view, note, "sms_delivery_updates")
      assert has_element?(view, note, "was sent instead")
      assert has_element?(view, note, "not delivered")
      assert has_element?(view, "#sms-events-#{msg.uuid} [data-role=no-events]")
      refute has_element?(view, "#sms-events-#{msg.uuid} [data-role=event]")
      refute has_element?(view, "#sms-details-#{plain.uuid} [data-role=trial-template]")
    end

    test "a crafted toggle for an unknown row does not crash the page", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      render_hook(view, "toggle", %{"uuid" => "nope"})
      render_hook(view, "toggle", %{"uuid" => Ecto.UUID.generate()})
      render_hook(view, "toggle", %{})
      assert has_element?(view, "#sms-log")
    end
  end

  describe "live updates" do
    test "a status change moves the badge of a shown row", %{conn: conn} do
      msg = insert_message!(%{status: "sent"})
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#{row(msg)} [data-role=status]", "Sent")

      {:ok, _} = Messages.transition(msg, "delivered")
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#{row(msg)} [data-role=status]", "Delivered")
    end

    test "a message leaving the selected status leaves the list", %{conn: conn} do
      msg = insert_message!(%{status: "sent"})
      {:ok, view, _} = live(conn, @path <> "?status=sent")
      assert has_element?(view, row(msg))

      {:ok, _} = Messages.transition(msg, "delivered")
      _ = :sys.get_state(view.pid)
      _ = :sys.get_state(view.pid)

      refute has_element?(view, row(msg))
      assert has_element?(view, "#sms-empty")
    end

    test "a new row shows up without a reload", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-empty")

      msg = insert_message!()
      Messages.broadcast_status(msg.uuid, "queued")
      # the refresh is scheduled on the page's own timer
      _ = :sys.get_state(view.pid)
      _ = :sys.get_state(view.pid)

      assert has_element?(view, row(msg))
      refute has_element?(view, "#sms-empty")
    end

    test "a burst of status changes is one reload, a moment later", %{conn: conn} do
      Application.put_env(:phoenix_kit_sms, :log_reload_after_ms, 100)
      on_exit(fn -> Application.put_env(:phoenix_kit_sms, :log_reload_after_ms, 0) end)

      {:ok, view, _} = live(conn, @path)
      msgs = for _ <- 1..5, do: insert_message!()
      Enum.each(msgs, &Messages.broadcast_status(&1.uuid, "queued"))
      _ = :sys.get_state(view.pid)

      refute has_element?(view, row(hd(msgs)))

      Process.sleep(150)
      _ = :sys.get_state(view.pid)

      assert Enum.all?(msgs, &has_element?(view, row(&1)))
      refute :sys.get_state(view.pid).socket.assigns.reload_pending?
    end
  end

  describe "the banner" do
    test "is shown while the mode is not live, on this page too", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-mode-banner")
      assert has_element?(view, "#sms-mode-settings-link.min-h-10")

      put_config!(:mode, "allowlist")
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-mode-banner")

      live!()
      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, "#sms-mode-banner")
    end
  end

  describe "access" do
    test "a user without the sms permission is sent away", %{conn: conn} do
      stranger = user_with(["users"], "stranger")
      conn = log_in(conn, stranger)

      assert {:error, {:live_redirect, %{to: to}}} = live(conn, @path)
      assert to =~ "/admin"
    end

    test "nobody signed in is sent away", %{conn: _conn} do
      conn = Phoenix.ConnTest.build_conn() |> Plug.Test.init_test_session(%{})
      assert {:error, {kind, _}} = live(conn, @path)
      assert kind in [:live_redirect, :redirect]
    end

    test "the Owner may open it", %{conn: _conn} do
      owner = owner_fixture()
      conn = Phoenix.ConnTest.build_conn() |> Plug.Test.init_test_session(%{}) |> log_in(owner)
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-log")
    end
  end

  describe "a right taken away while the page is open" do
    setup %{manager: manager} do
      failed = insert_message!(%{status: "failed", body: "the failed one"})
      sent = insert_message!(%{status: "sent", body: "the sent one"})
      %{failed: failed, sent: sent, revoke: fn -> revoke!(manager) end}
    end

    defp revoke!(user) do
      for role <- Roles.get_user_roles(user), do: Roles.remove_role(user, role)
    end

    test "the filter event does nothing", %{conn: conn, sent: sent, revoke: revoke} do
      {:ok, view, _} = live(conn, @path)
      revoke.()

      render_hook(view, "filter", %{"filters" => %{"status" => "failed"}})
      assert has_element?(view, row(sent))
    end

    test "the toggle event opens nothing", %{conn: conn, sent: sent, revoke: revoke} do
      {:ok, view, _} = live(conn, @path)
      revoke.()

      render_hook(view, "toggle", %{"uuid" => sent.uuid})
      refute has_element?(view, "#sms-details-#{sent.uuid}")
    end

    test "the clear event keeps the filters", %{
      conn: conn,
      failed: failed,
      sent: sent,
      revoke: revoke
    } do
      {:ok, view, _} = live(conn, @path <> "?status=failed")
      assert has_element?(view, row(failed))
      revoke.()

      render_hook(view, "clear", %{})
      refute has_element?(view, row(sent))
    end

    test "a patch to another page sends the person away", %{conn: conn, revoke: revoke} do
      {:ok, view, _} = live(conn, @path)
      revoke.()

      assert {:error, {:live_redirect, %{to: to}}} = render_patch(view, @path <> "?status=failed")
      assert to =~ "/admin"
    end

    test "a new message is not pushed to the page, and the person is sent away", %{
      conn: conn,
      revoke: revoke
    } do
      {:ok, view, _} = live(conn, @path)
      revoke.()

      msg = insert_message!(%{body: "a secret text"})
      Messages.broadcast_status(msg.uuid, "queued")
      # the page sends the person away instead of loading the row (an unlimited
      # wait would hide a page that stayed)
      assert_redirect(view, "/admin")
    end

    test "a reload that was already scheduled is refused too", %{conn: conn, revoke: revoke} do
      {:ok, view, _} = live(conn, @path)
      revoke.()

      send(view.pid, :reload)
      assert_redirect(view, "/admin")
    end

    test "a person sent away stops receiving the status events", %{conn: conn, revoke: revoke} do
      {:ok, view, _} = live(conn, @path)
      topic = Messages.topic()
      assert topic in Registry.keys(:phoenix_kit_internal_pubsub, view.pid)
      revoke.()

      msg = insert_message!(%{body: "a secret text"})
      Messages.broadcast_status(msg.uuid, "queued")
      assert_redirect(view, "/admin")

      refute topic in Registry.keys(:phoenix_kit_internal_pubsub, view.pid)
    end

    test "an event that would push nothing does not ask for the permission", %{
      conn: conn,
      revoke: revoke
    } do
      {:ok, view, _} = live(conn, @path)
      revoke.()

      # a reload is already waiting and the row is not shown: nothing would be
      # sent to the page, so nothing is checked (the waiting reload checks)
      :sys.replace_state(view.pid, fn state ->
        put_in(state.socket.assigns.reload_pending?, true)
      end)

      msg = insert_message!(%{body: "elsewhere"})
      Messages.broadcast_status(msg.uuid, "queued")
      _ = :sys.get_state(view.pid)
      refute_redirected(view, "/admin")

      # the reload that is waiting does check
      send(view.pid, :reload)
      assert_redirect(view, "/admin")
    end

    test "a status change of a shown row is not pushed either", %{
      conn: conn,
      sent: sent,
      revoke: revoke
    } do
      {:ok, view, _} = live(conn, @path)
      revoke.()

      {:ok, _} = Messages.transition(sent, "delivered")
      assert_redirect(view, "/admin")
    end
  end

  describe "the page" do
    test "an unknown event does not crash it", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      assert render_hook(view, "bogus", %{"x" => 1}) =~ "sms-log"
      assert render_hook(view, "toggle", %{"uuid" => 5}) =~ "sms-log"
    end

    test "a huge or negative page number is clamped, not sent to the database", %{conn: conn} do
      insert_message!()

      for page <- ["99999999999999999999999", "-5", "0", "1e9", "abc"] do
        {:ok, view, _} = live(conn, @path <> "?page=" <> page)
        assert has_element?(view, "#sms-log")
      end
    end

    test "the e-mail filter ignores case and spaces around it", %{conn: conn} do
      person = user_fixture("recipient")
      mine = insert_message!(%{user_uuid: person.uuid, body: "mine"})
      other = insert_message!(%{body: "other"})

      {:ok, view, _} = live(conn, @path)

      view
      |> form("#sms-filters", filters: %{user: "  " <> String.upcase(person.email) <> " "})
      |> render_change()

      assert has_element?(view, row(mine))
      refute has_element?(view, row(other))
    end

    test "five filters in a row only where the page is wide enough for their texts", %{
      conn: conn
    } do
      {:ok, view, _} = live(conn, @path)
      classes = view |> element("#sms-filters") |> render()

      # at about 1024 px (lg) the sidebar leaves ~770 px: three to a row, not five,
      # or «Любой источник» runs under the dropdown arrow
      assert classes =~ "xl:grid-cols-5"
      refute classes =~ "lg:grid-cols-5"
      assert classes =~ "lg:grid-cols-3"
    end

    test "the filter fields have their ids", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)

      for id <- ~w(status source period number email),
          do: assert(has_element?(view, "#sms-filters #sms-filter-#{id}"))
    end

    test "a text with markup is shown as text", %{conn: conn} do
      msg = insert_message!(%{body: "<script>alert(1)</script><b>bold</b>"})
      {:ok, view, _} = live(conn, @path)
      view |> element("#sms-toggle-#{msg.uuid}") |> render_click()

      html = render(view)
      refute html =~ "<script>alert(1)"
      refute html =~ "<b>bold</b>"
      assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      assert has_element?(view, "#sms-details-#{msg.uuid} [data-role=text]", "<b>bold</b>")
    end

    test "the banner follows a change of the mode made elsewhere", %{conn: conn} do
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, "#sms-mode-banner")

      live!()
      render_patch(view, @path <> "?status=failed")
      refute has_element?(view, "#sms-mode-banner")
    end

    test "times are in the module's zone, or say that they are UTC", %{conn: conn} do
      msg = insert_message!(%{status: "sent"})
      {:ok, view, _} = live(conn, @path)
      assert has_element?(view, row(msg), "UTC")

      put_config!(:timezone, "Europe/Tallinn")
      {:ok, view, _} = live(conn, @path)
      refute has_element?(view, row(msg), "UTC")
    end

    test "the list is a card below the xl width, a grid row from it", %{conn: conn} do
      msg = insert_message!()
      {:ok, view, _} = live(conn, @path)

      html = view |> element("#sms-toggle-#{msg.uuid}") |> render()
      assert html =~ "xl:grid-cols-"
      refute html =~ "md:grid-cols-"
    end

    test "a module that is switched off refuses the page", %{conn: conn} do
      {:ok, _} = PhoenixKitSms.disable_system()
      assert {:error, {:live_redirect, %{to: to}}} = live(conn, @path)
      assert to =~ "/admin"
    end
  end
end
