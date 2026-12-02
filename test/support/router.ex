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
end
