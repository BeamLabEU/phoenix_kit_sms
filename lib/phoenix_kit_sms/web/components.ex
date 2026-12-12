defmodule PhoenixKitSms.Web.Components do
  @moduledoc """
  What the module's two admin pages share: the status badge, the labels of
  statuses, sources and error codes, the test-mode banner and the time format.
  Every label is a literal `gettext` call, so `mix gettext.extract` sees it.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitSms.Gettext

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]

  alias PhoenixKit.Utils.TimeZone
  alias PhoenixKitSms.Config

  # ── statuses ──────────────────────────────────────────────────────────

  @doc "The translated name of a status."
  @spec status_label(String.t() | nil) :: String.t()
  def status_label("queued"), do: gettext("Queued")
  def status_label("held"), do: gettext("Held until working hours")
  def status_label("sending"), do: gettext("Sending")
  def status_label("sent"), do: gettext("Sent")
  def status_label("delivered"), do: gettext("Delivered")
  def status_label("undelivered"), do: gettext("Not delivered")
  def status_label("failed"), do: gettext("Failed")
  def status_label("merged"), do: gettext("In a summary")
  def status_label("blocked"), do: gettext("Stopped")
  def status_label("logged"), do: gettext("Logged only")
  def status_label(other), do: to_string(other)

  # One colour per status, the same on every page.
  defp status_class("queued"), do: "badge-neutral badge-outline"
  defp status_class("held"), do: "badge-warning badge-outline"
  defp status_class("sending"), do: "badge-info badge-outline"
  defp status_class("sent"), do: "badge-info"
  defp status_class("delivered"), do: "badge-success"
  defp status_class("undelivered"), do: "badge-error badge-outline"
  defp status_class("failed"), do: "badge-error"
  defp status_class("merged"), do: "badge-secondary badge-outline"
  defp status_class("blocked"), do: "badge-warning"
  defp status_class("logged"), do: "badge-ghost"
  defp status_class(_other), do: "badge-ghost"

  attr(:status, :string, required: true)
  attr(:class, :string, default: nil)

  @doc "A status as a coloured badge with its translated name."
  def status_badge(assigns) do
    ~H"""
    <span data-role="status" data-status={@status} class={["badge h-auto min-h-6 whitespace-normal py-0.5 text-left", status_class(@status), @class]}>
      {status_label(@status)}
    </span>
    """
  end

  @doc "The translated name of what started a message."
  @spec source_label(String.t() | nil) :: String.t()
  def source_label("api"), do: gettext("Program")
  def source_label("notification"), do: gettext("Notification")
  def source_label("verification"), do: gettext("Number check")
  def source_label("test"), do: gettext("Test")
  def source_label(other), do: to_string(other)

  @doc """
  What an error code on a row means, in words. The codes of the module are named;
  a provider's own code (a number) is shown with its number.
  """
  @spec error_label(String.t() | nil) :: String.t()
  def error_label("limit_user"), do: gettext("Daily limit for this number reached")
  def error_label("limit_global"), do: gettext("Daily limit for the site reached")
  def error_label("not_allowed"), do: gettext("The number is not on the allowed list")
  def error_label("no_connection"), do: gettext("No working connection")
  def error_label("unknown_outcome"), do: gettext("The outcome is unknown")
  def error_label("turned_off"), do: gettext("The person turned SMS off")
  def error_label("held_overflow"), do: gettext("Too many held messages for one person")
  def error_label("stale"), do: gettext("Waited too long")
  def error_label("no_timezone"), do: gettext("No time zone is set for working hours")
  def error_label("send_failed"), do: gettext("The provider refused the message")
  def error_label("erased"), do: gettext("Erased")
  def error_label("verification_not_sync"), do: gettext("The confirmation code was not sent")

  # Two of Twilio's own codes, for what a trial account cannot do.
  def error_label("572006"),
    do: gettext("A Twilio trial account does not send your own text")

  def error_label("572005"),
    do:
      gettext(
        "The recipient's number is not verified in Twilio (a trial account sends only to verified numbers)"
      )

  def error_label(code) when is_binary(code), do: gettext("Provider error %{code}", code: code)
  def error_label(_code), do: ""

  # ── trial template ────────────────────────────────────────────────────

  @doc """
  What to say of a message that a Twilio trial template went instead of.
  `accepted?` is whether Twilio is known to have taken that request (the row has
  the provider's id); without it the words do not claim the template was sent.
  """
  @spec trial_text(String.t(), boolean()) :: String.t()
  def trial_text(template, true) do
    gettext(
      "Twilio trial account: the template “%{template}” was sent instead, your own text was not delivered.",
      template: template
    )
  end

  def trial_text(template, false) do
    gettext(
      "Twilio trial account: the template “%{template}” was being sent instead, and whether Twilio took it is not known. Your own text was not delivered.",
      template: template
    )
  end

  attr(:template, :string, required: true)
  attr(:accepted?, :boolean, required: true)
  attr(:rest, :global)

  @doc "`trial_text/2` as the warning both pages show."
  def trial_note(assigns) do
    ~H"""
    <p data-role="trial-template" class="text-sm text-warning" {@rest}>
      {trial_text(@template, @accepted?)}
    </p>
    """
  end

  # ── time ──────────────────────────────────────────────────────────────

  @doc """
  The time zone moments are shown in: the working-hours zone (or the site's when
  none is set), `nil` when neither is a valid name — then `time/3` says "UTC".
  Read once per page, not once per moment.
  """
  @spec zone() :: String.t() | nil
  def zone, do: Config.get(:timezone)

  @doc """
  A moment as the people of the site read it: `dd.mm hh:mm` in `zone` (see
  `zone/0`), with the year and seconds when `:long`. Without a zone it is UTC,
  and says so.
  """
  @spec time(DateTime.t() | nil, :short | :long, String.t() | nil) :: String.t()
  def time(nil, _style, _zone), do: "—"

  def time(%DateTime{} = at, style, zone) do
    format = if style == :long, do: "%d.%m.%Y %H:%M:%S", else: "%d.%m %H:%M"

    case zone do
      nil -> Calendar.strftime(at, format) <> " UTC"
      zone -> at |> TimeZone.shift(zone) |> Calendar.strftime(format)
    end
  end

  # ── banners ───────────────────────────────────────────────────────────

  attr(:mode, :atom, required: true)
  attr(:settings_path, :string, default: nil)

  @doc "A banner while the mode is not `live`: what happens to messages instead."
  def mode_banner(%{mode: :live} = assigns), do: ~H""

  def mode_banner(assigns) do
    ~H"""
    <div id="sms-mode-banner" role="alert" class="alert alert-warning">
      <.icon name="hero-beaker" class="size-5 shrink-0" />
      <div class="min-w-0">
        <p :if={@mode == :log_only} class="font-medium">
          {gettext("Test mode: no SMS are sent")}
        </p>
        <p :if={@mode == :log_only} class="text-sm">
          {gettext("Messages are only written to the log.")}
        </p>
        <p :if={@mode == :allowlist} class="font-medium">
          {gettext("Limited mode: SMS go only to the allowed numbers")}
        </p>
        <p :if={@mode == :allowlist} class="text-sm">
          {gettext("Messages to other numbers are stopped.")}
        </p>
      </div>
      <.link
        :if={@settings_path}
        id="sms-mode-settings-link"
        navigate={@settings_path}
        class="btn btn-sm btn-ghost min-h-10"
      >
        {gettext("Settings")}
      </.link>
    </div>
    """
  end

  defp banner_class("error"), do: "alert-error"
  defp banner_class("info"), do: "alert-info"
  defp banner_class(_warning), do: "alert-warning"

  attr(:id, :string, required: true)
  attr(:kind, :string, default: "warning", values: ~w(warning error info))
  slot(:inner_block, required: true)

  @doc "A banner for one problem of the setup."
  def banner(assigns) do
    ~H"""
    <div id={@id} role="alert" class={["alert", banner_class(@kind)]}>
      <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
      <div class="min-w-0 text-sm">{render_slot(@inner_block)}</div>
    </div>
    """
  end
end
