defmodule PhoenixKitSms.Web.LogLiveTest do
  @moduledoc """
  The SMS log page (`/admin/sms`): a stream of the log with filters, the
  details of a row with the event timeline, live status updates, and the
  permission gate.
  """

  use PhoenixKitSms.LiveCase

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
end
