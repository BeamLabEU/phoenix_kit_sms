defmodule PhoenixKitSms.Web.Routes do
  @moduledoc """
  The module's public route: the provider's status callback.

      POST <prefix>/webhooks/sms/twilio/:integration_uuid?message=<message_uuid>

  A provider calls it cold — no session, no CSRF token — so it is not in the
  host's `:browser` pipeline. There is no `accepts` filter either: what the
  provider sends in its `Accept` header is none of our business. The request is
  authenticated by the provider's signature (see
  `PhoenixKitSms.Web.WebhookController`).
  """

  def generate(url_prefix) do
    controller = PhoenixKitSms.Web.WebhookController

    quote do
      scope unquote(url_prefix) do
        # `log: false`: Phoenix would log the parameters (numbers, account) at debug.
        post("/webhooks/sms/twilio/:integration_uuid", unquote(controller), :twilio, log: false)
      end
    end
  end
end
