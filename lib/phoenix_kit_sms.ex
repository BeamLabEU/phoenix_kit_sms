defmodule PhoenixKitSms do
  @moduledoc """
  SMS module for PhoenixKit.

  Sends text messages through a provider (Twilio first) that the site's
  administrator connects under Settings → Integrations, keeps a log of every
  message, and is one more notification channel next to e-mail, browser push
  and Telegram.

  ## System management

  - `enabled?/0` - whether the module is on (default: off)
  - `enable_system/0` - switch it on
  - `disable_system/0` - switch it off

  A fresh install sends nothing real: the mode is `log_only` until an operator
  changes it (`PhoenixKitSms.Config`).

  ## Data

  Tables come from the module's own migration chain
  (`PhoenixKitSms.Migrations`); settings are read through
  `PhoenixKitSms.Config`; providers live under `PhoenixKitSms.Providers`.
  """

  use PhoenixKit.Module
  use Gettext, backend: PhoenixKitSms.Gettext

  alias PhoenixKit.Settings

  @enabled_key "sms_enabled"

  # Single-sourced from mix.exs so a release bump touches one place only.
  @version Mix.Project.config()[:version]

  @doc """
  Returns whether the SMS module is enabled. Defaults to `false`, including
  when the setting cannot be read.
  """
  @impl PhoenixKit.Module
  @spec enabled?() :: boolean()
  def enabled? do
    Settings.get_boolean_setting(@enabled_key, false)
  rescue
    _ -> false
  catch
    # A shutting-down pool can exit on checkout; the callback contract is
    # "false as fallback", which includes process exits.
    :exit, _ -> false
  end

  @doc "Enables the SMS module."
  @impl PhoenixKit.Module
  @spec enable_system() :: {:ok, term()} | {:error, term()}
  def enable_system do
    Settings.update_boolean_setting_with_module(@enabled_key, true, module_key())
  end

  @doc "Disables the SMS module."
  @impl PhoenixKit.Module
  @spec disable_system() :: {:ok, term()} | {:error, term()}
  def disable_system do
    Settings.update_boolean_setting_with_module(@enabled_key, false, module_key())
  end

  @impl PhoenixKit.Module
  def module_key, do: "sms"

  @impl PhoenixKit.Module
  def module_name, do: "SMS"

  @impl PhoenixKit.Module
  def version, do: @version

  @impl PhoenixKit.Module
  def migration_module, do: PhoenixKitSms.Migrations

  # The module's workers run on the `sms` queue; the host's Oban config gets it
  # through `mix phoenix_kit.install` / `phoenix_kit.update`.
  @impl PhoenixKit.Module
  def oban_queues, do: [sms: 5]

  @impl PhoenixKit.Module
  def permission_metadata do
    %{
      key: module_key(),
      label: gettext_noop("SMS"),
      icon: "hero-chat-bubble-left-ellipsis",
      description: gettext_noop("See the SMS log and manage the SMS settings"),
      gettext_backend: PhoenixKitSms.Gettext
    }
  end

  @doc """
  The providers this module contributes to core's Integrations: Twilio, with
  its connection check. The Auth Token is the setup field `secret_key` — the
  key core encrypts at rest.
  """
  @impl PhoenixKit.Module
  def integration_providers do
    [
      %{
        key: "twilio",
        name: "Twilio",
        description: gettext("Send SMS through Twilio"),
        icon: "hero-chat-bubble-left-ellipsis",
        auth_type: :key_secret,
        oauth_config: nil,
        scopes: [:system],
        capabilities: [:sms_send],
        validation: %{strategy: :module, module: PhoenixKitSms.Providers.Twilio.Validator},
        setup_fields: [
          %{
            key: "account_sid",
            label: gettext("Account SID"),
            type: :text,
            required: true,
            placeholder: "AC…",
            help: nil,
            options: nil
          },
          %{
            key: "secret_key",
            label: gettext("Auth Token"),
            type: :password,
            required: true,
            placeholder: "...",
            help: nil,
            options: nil
          },
          %{
            key: "sender",
            label: gettext("Sender"),
            type: :text,
            required: true,
            placeholder: "+372…",
            help:
              gettext(
                "A phone number in international form, an alphanumeric sender name, or a Messaging Service SID (MG…)"
              ),
            options: nil
          }
        ],
        instructions: [
          %{
            title: gettext("Find the credentials"),
            steps: [
              {gettext(
                 "In the [Twilio Console](https://console.twilio.com) open the account dashboard and copy the **Account SID** and the **Auth Token**"
               ), nil},
              {gettext(
                 "Paste them above and press **Test Connection** — the check reads your account and changes nothing"
               ), nil}
            ]
          },
          %{
            title: gettext("Choose the sender"),
            steps: [
              {gettext(
                 "Use a number you bought in Twilio (`+372…`), an alphanumeric sender name your country allows, or a Messaging Service (`MG…`)"
               ), nil},
              {gettext(
                 "Whether an alphanumeric sender is allowed depends on the destination country: check Twilio's guidelines for the countries you send to"
               ), nil}
            ]
          },
          %{
            title: gettext("Delivery status"),
            steps: [
              {gettext(
                 "Twilio reports delivery to a public https address of this site. The address to use is shown in the SMS settings; on a site that is not public (a local or test stand) no status is reported and messages stay at **sent**"
               ), nil}
            ]
          }
        ]
      }
    ]
  end
end
