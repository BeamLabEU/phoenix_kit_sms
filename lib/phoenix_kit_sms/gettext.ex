defmodule PhoenixKitSms.Gettext do
  @moduledoc """
  Gettext backend of the SMS module's admin pages, texts and permission labels.
  """

  use Gettext.Backend, otp_app: :phoenix_kit_sms
end
