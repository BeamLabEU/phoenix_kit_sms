defmodule PhoenixKitSms.Paths do
  @moduledoc """
  Every path the module links or navigates to, in one place.

  All go through `PhoenixKit.Utils.Routes.path/2`, which applies the host's URL
  prefix and locale segment: never hardcode `"/admin/sms"` in a page. A
  relative or hand-built path resolves differently depending on the current
  URL and breaks silently when the host mounts PhoenixKit elsewhere.

  The admin pages' own paths come from the tabs in `PhoenixKitSms`
  (`admin_tabs/0` → `sms`, `settings_tabs/0` → `sms` under settings) and the
  profile tab's from `profile_settings_tabs/0`; the provider's callback path is
  `PhoenixKitSms.CallbackUrl.path/1`.
  """

  alias PhoenixKit.Utils.Routes

  @doc "The SMS log, `/admin/sms`."
  @spec log() :: String.t()
  def log, do: Routes.path("/admin/sms")

  @doc "Settings → SMS, `/admin/settings/sms`. Options go to `Routes.path/2` (`locale:`)."
  @spec settings(keyword()) :: String.t()
  def settings(opts \\ []), do: Routes.path("/admin/settings/sms", opts)

  @doc "The person's own SMS tab, `/profile/settings/sms`."
  @spec profile() :: String.t()
  def profile, do: Routes.path("/profile/settings/sms")

  # ── core's pages the module links to ──────────────────────────────────

  @doc "Core's admin dashboard: where a person without the permission is sent."
  @spec admin_home() :: String.t()
  def admin_home, do: Routes.path("/admin")

  @doc "Core's admin settings: the breadcrumb above Settings → SMS."
  @spec admin_settings() :: String.t()
  def admin_settings, do: Routes.path("/admin/settings")

  @doc "Core's Settings → Integrations, where the Twilio connection is added."
  @spec integrations() :: String.t()
  def integrations, do: Routes.path("/admin/settings/integrations")

  @doc "Core's profile settings: the breadcrumb above the SMS tab."
  @spec profile_settings() :: String.t()
  def profile_settings, do: Routes.path("/profile/settings")

  @doc "Core's notification settings, where a person ticks the types they get by SMS."
  @spec notification_settings() :: String.t()
  def notification_settings, do: Routes.path("/profile/settings/notifications")

  @doc "The absolute link to the recipient's notification inbox for summary messages."
  @spec notifications_url(String.t()) :: String.t()
  def notifications_url(locale), do: Routes.url("/admin/notifications", locale: locale)

  @doc "Core's log-in page."
  @spec log_in() :: String.t()
  def log_in, do: Routes.path("/users/log-in")
end
