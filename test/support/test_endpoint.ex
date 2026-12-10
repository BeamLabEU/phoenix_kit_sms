defmodule PhoenixKitSms.Test.Endpoint do
  @moduledoc """
  Minimal endpoint for `Phoenix.LiveViewTest`. In production the module runs
  in the host's endpoint and router.
  """

  use Phoenix.Endpoint, otp_app: :phoenix_kit_sms

  @session_options [
    store: :cookie,
    key: "_phoenix_kit_sms_test_key",
    signing_salt: "sms-test-salt",
    same_site: "Lax"
  ]

  socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]])

  plug(Plug.Session, @session_options)
  plug(PhoenixKitSms.Test.Router)
end
