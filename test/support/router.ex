defmodule PhoenixKitSms.Test.Router do
  @moduledoc """
  A router that mounts the module's public routes the way the host's PhoenixKit
  integration does (`route_module().generate(url_prefix)`), so a test pins the
  mounted path and not just the controller action, and the admin pages the way
  core mounts a tab's `live_view`.
  """

  use Phoenix.Router

  import Phoenix.LiveView.Router

  alias PhoenixKit.Config
  alias PhoenixKitSms.Web.Routes

  Code.eval_quoted(
    Config.get_url_prefix() |> Routes.generate(),
    [],
    __ENV__
  )

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, {PhoenixKitSms.Test.Layouts, :root})
    plug(:protect_from_forgery)
  end

  # The admin pages at the paths their tabs get in a host: core mounts a tab's
  # `live_view` under the default locale (`/admin/...`, what
  # `PhoenixKit.Utils.Routes.path/1` writes) and under each language (`/en/admin/...`).
  for {prefix, session} <- [{"/admin", :sms_test}, {"/en/admin", :sms_test_en}] do
    scope prefix, PhoenixKitSms.Web do
      pipe_through(:browser)

      live_session session,
        layout: {PhoenixKitSms.Test.Layouts, :app},
        on_mount: {PhoenixKitSms.Test.Hooks, :assign_scope} do
        live("/sms", LogLive, :index)
        live("/settings/sms", SettingsLive, :index)
      end
    end
  end

  # The person's own settings tab: core mounts a registered tab's `live_view`
  # at `/profile/settings/<id>` (default locale and per language). The page
  # wraps itself in core's layout, so the session has none of its own.
  for {prefix, session} <- [{"/", :sms_profile_test}, {"/en", :sms_profile_test_en}] do
    scope prefix, PhoenixKitSms.Web do
      pipe_through(:browser)

      live_session session, on_mount: {PhoenixKitSms.Test.Hooks, :assign_scope} do
        live("/profile/settings/sms", ProfileLive, :index)
      end
    end
  end

  # A page that does what the profile page must not: it lets LiveView log its
  # events with their parameters. The log test's positive control.
  scope "/" do
    pipe_through(:browser)

    live_session :sms_logging_test, on_mount: {PhoenixKitSms.Test.Hooks, :assign_scope} do
      live("/sms-logging-test", PhoenixKitSms.Test.LoggingLive, :index)
    end
  end
end
