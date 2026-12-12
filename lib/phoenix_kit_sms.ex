defmodule PhoenixKitSms do
  @moduledoc """
  SMS module for PhoenixKit.

  Sends text messages through a provider (Twilio first) that the site's
  administrator connects under Settings → Integrations, keeps a log of every
  message, and is one more notification channel next to e-mail, browser push
  and Telegram.

  ## Sending

  `send/3` writes a log row and hands it to a worker (`PhoenixKitSms.Workers.SendWorker`)
  that sends it through the provider; a status callback from the provider
  (`PhoenixKitSms.Web.WebhookController`) moves the row on. The mode, the
  working window and the daily limits apply to every message; a verification
  code is the exception for the window and the cap per number: it is sent at
  once, but still counts against the site's daily cap.

  ## What the host app needs

  The module uses the host's Oban (the default instance, `PhoenixKit.RepoHelper.repo/0`
  as its repo, so a message and its job are written in one transaction). Add the queue
  `sms: 5` and the crons from `oban_crons/0` (`mix phoenix_kit.update` does it); without
  the `sms` queue ordinary messages wait and the safety net does not run. Status callbacks need a
  public https `site_url` setting. Oban is not declared in this module's `mix.exs`:
  it comes with `phoenix_kit` (as in `phoenix_kit_agent`).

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

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.Settings
  alias PhoenixKitSms.Providers.Twilio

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

  @doc """
  The manifest of the module's tables as its migration chain leaves them, which
  `mix phoenix_kit.repair` and `mix phoenix_kit.doctor` check them against. It
  is generated (`lib/phoenix_kit_sms/expected_schema.ex`): regenerate it after
  any change to the chain.
  """
  @impl PhoenixKit.Module
  def expected_schema, do: PhoenixKitSms.ExpectedSchema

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
          },
          %{
            key: "trial_template",
            label: gettext("Template for a trial account"),
            type: :select,
            required: false,
            placeholder: nil,
            help:
              gettext(
                "Used only on a Twilio trial account, which does not send your own text: this Twilio template goes instead. Confirmation codes are never replaced."
              ),
            # Twilio's names, sent as they are; the default is the first.
            options: Enum.map(Twilio.trial_templates(), &%{value: &1, label: &1})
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

  @doc """
  The scheduled workers: the sweep (stuck and orphaned rows, held rows whose
  time has come) every ten minutes, the retention cleanup daily. Both do nothing
  while the module is off.
  """
  @impl PhoenixKit.Module
  @spec oban_crons() :: [{String.t(), module()}]
  def oban_crons do
    [
      {"*/10 * * * *", PhoenixKitSms.Workers.SweepWorker},
      {"17 3 * * *", PhoenixKitSms.Workers.CleanupWorker}
    ]
  end

  @doc """
  The sidebar tab of the log, `/admin/sms`. Core mounts the page from its
  `live_view` and gates it with the permission.
  """
  @impl PhoenixKit.Module
  def admin_tabs do
    [
      Tab.new!(
        id: :admin_sms,
        label: gettext_noop("SMS"),
        gettext_backend: PhoenixKitSms.Gettext,
        icon: "hero-chat-bubble-left-ellipsis",
        path: "sms",
        # After Dashboards (650) and Bookings (652), before the OG tab (654) of
        # core's `AdminTabs.module_tab_order/0`: a position of its own.
        priority: 651,
        level: :admin,
        permission: module_key(),
        match: :prefix,
        group: :admin_modules,
        live_view: {PhoenixKitSms.Web.LogLive, :index}
      )
    ]
  end

  @doc """
  The settings tab, `/admin/settings/sms`.

  Its `metadata` is what core's Settings overview and its search read
  (`PhoenixKit.Dashboard.SettingsCatalog`): a sentence under the section's name,
  and the page's blocks with the settings inside them. The page has no tabs of
  its own, so every group opens the page. Each label is the one the page shows
  (a test fails when one is no longer there); the keywords are never shown or
  translated.
  """
  @impl PhoenixKit.Module
  def settings_tabs do
    [
      Tab.new!(
        id: :admin_settings_sms,
        label: gettext_noop("SMS"),
        gettext_backend: PhoenixKitSms.Gettext,
        icon: "hero-chat-bubble-left-ellipsis",
        path: "sms",
        priority: 936,
        level: :admin,
        parent: :admin_settings,
        permission: module_key(),
        match: :exact,
        live_view: {PhoenixKitSms.Web.SettingsLive, :index},
        metadata: settings_metadata()
      )
    ]
  end

  defp settings_metadata do
    %{
      description:
        gettext_noop("The connection, the mode, working hours and daily limits of text messages"),
      keywords: "sms twilio text message phone",
      search: [
        %{
          label: gettext_noop("Connection"),
          keywords: "twilio provider webhook callback",
          items: [
            gettext_noop("Connection used for sending"),
            gettext_noop("Address the provider reports delivery to")
          ]
        },
        %{
          label: gettext_noop("Mode"),
          keywords: "test allowlist",
          items: [
            gettext_noop("Log only"),
            gettext_noop("Allowed numbers only"),
            gettext_noop("Live"),
            gettext_noop("Allowed numbers")
          ]
        },
        %{
          label: gettext_noop("Working hours"),
          keywords: "schedule quiet timezone",
          items: [
            gettext_noop("Hold notification SMS outside working hours"),
            gettext_noop("Opens at"),
            gettext_noop("Closes at"),
            gettext_noop("Time zone")
          ]
        },
        %{
          label: gettext_noop("Limits and the log"),
          keywords: "cap quota retention",
          items: [
            gettext_noop("Limit per number per day"),
            gettext_noop("Limit for the site per day"),
            gettext_noop("Keep the log, days"),
            gettext_noop("Summary from how many held SMS")
          ]
        },
        %{
          label: gettext_noop("Who is told when SMS stop going out"),
          keywords: "alerts watchers"
        },
        %{label: gettext_noop("Send a test SMS")}
      ]
    }
  end

  @doc """
  The notification channel: SMS next to e-mail, browser push and Telegram
  (`PhoenixKitSms.NotificationChannel`).
  """
  @impl PhoenixKit.Module
  def notification_channels, do: [PhoenixKitSms.NotificationChannel]

  @doc """
  The person's own "SMS" tab in their settings, `/profile/settings/sms`: the
  number and its confirmation (`PhoenixKitSms.Web.ProfileLive`). Offered while
  the module is on, after "Notifications".
  """
  @impl PhoenixKit.Module
  def profile_settings_tabs do
    [
      %{
        id: "sms",
        # Called on every render, after the request's locale is set.
        label: fn -> gettext("SMS") end,
        icon: "hero-device-phone-mobile",
        after: "notifications",
        live_view: PhoenixKitSms.Web.ProfileLive
      }
    ]
  end

  @doc """
  The notification of `PhoenixKitSms.Alerts`, so that a watcher can switch it
  off for themselves. The texts are translated where they are shown.
  """
  @impl PhoenixKit.Module
  def notification_types do
    [
      %{
        key: "sms_alerts",
        label: gettext_noop("SMS sending problems"),
        description:
          gettext_noop(
            "The site's SMS stop going out: a daily limit is reached, there is no working connection, or the provider refused a message"
          ),
        example: gettext_noop("SMS are not being sent: there is no working SMS connection"),
        gettext_backend: PhoenixKitSms.Gettext,
        actions: [],
        default: true
      }
    ]
  end

  # The classes of the module's pages are found by core's Tailwind source scan.
  @impl PhoenixKit.Module
  def css_sources, do: [:phoenix_kit_sms]

  # The provider's status callback is mounted through this module.
  @impl PhoenixKit.Module
  def route_module, do: PhoenixKitSms.Web.Routes

  @doc """
  Before core deletes a user: their held messages and their waiting release job are
  deleted and the number, text and error text of the others are blanked (see
  `PhoenixKitSms.UserDeletion`).
  Core calls it whether or not the module is on.
  """
  @impl PhoenixKit.Module
  def before_user_delete(user_uuid), do: PhoenixKitSms.UserDeletion.run(user_uuid)

  @doc """
  Sends a text message, or logs it, according to the mode — always writes a log
  row first (see `PhoenixKitSms.Outbound`).

  `to` is a number in international form (`+372…` or `00372…`; spaces, dashes
  and brackets are ignored). Options:

    * `:user_uuid`, `:notification_uuid`, `:type_key`, `:tags` (a map for the
      host's own links) — recorded on the row;
    * `:source` — `"api"` (default), `"notification"` (needs `:user_uuid`),
      `"verification"`, `"test"`;
    * `:respect_window` — hold the message outside the working window (default
      `false`);
    * `:integration_uuid` — the connection to send through (default: the setting);
    * `:dedup_key` — a second send with the same key returns the first row and
      queues nothing more;
    * `:mask` — for `source: "verification"`: the string (the code) that is
      replaced by `••••••` in the stored text; such a message is sent
      synchronously. Call outside a repo transaction so the send marker can
      commit before the HTTP request. Otherwise this returns `{:error, :in_transaction}`.

  Returns `{:ok, row}` — `queued` (a job was enqueued), `held`, `blocked`,
  `logged`, or for a verification message the row after the provider call — or
  `{:error, reason}` (see `t:PhoenixKitSms.Outbound.error/0`). On
  `{:error, :settings_unreadable}` nothing was decided or written and the caller can retry.
  The text is cut to the module's limit (480 characters, 4 parts).
  """
  @spec send(term(), term(), keyword()) ::
          {:ok, PhoenixKitSms.Schemas.Message.t()} | {:error, PhoenixKitSms.Outbound.error()}
  def send(to, body, opts \\ []), do: PhoenixKitSms.Outbound.send(to, body, opts)
end
