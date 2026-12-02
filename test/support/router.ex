defmodule PhoenixKitSms.Test.Router do
  @moduledoc """
  A router that mounts the module's public routes the way the host's PhoenixKit
  integration does (`route_module().generate(url_prefix)`), so a test pins the
  mounted path and not just the controller action.
  """

  use Phoenix.Router

  alias PhoenixKit.Config
  alias PhoenixKitSms.Web.Routes

  Code.eval_quoted(
    Config.get_url_prefix() |> Routes.generate(),
    [],
    __ENV__
  )
end
