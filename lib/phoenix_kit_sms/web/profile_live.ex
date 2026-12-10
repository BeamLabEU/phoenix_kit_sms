defmodule PhoenixKitSms.Web.ProfileLive do
  @moduledoc """
  The person's own SMS tab, `/profile/settings/sms`: the number, the code sent to
  it, the confirmed state, and removal (the module's profile tab, see
  `PhoenixKitSms.profile_settings_tabs/0`; the channel's `connect_path/0` points
  here).

  The page acts only on the **signed-in** account — never on a user named in an
  event — and never in a borrowed (impersonated) session, which sees why and
  cannot change anything. Every event is matched on its exact shape and the rules
  are `PhoenixKitSms.Verification`'s; the page only shows the answer.

  What it shows, in this order of precedence: the module is off or cannot key a
  code (`#sms-unavailable`); no sending connection is chosen (`#sms-no-connection`);
  a borrowed session (`#sms-impersonated`); otherwise the confirmed number with
  its date, the link to the notifications matrix (nothing is switched on by
  confirming a number) and "remove" (`#sms-verified`), or the number form and,
  while a code is waiting, the code form. A number confirmed in test mode that no
  longer counts asks to be confirmed again (`#sms-reconfirm`); a channel the module
  switched off says why (`#sms-disabled-reason`); in test mode the code is shown on
  the page (`#sms-test-mode-code`) because no message leaves.

  `log: false`: LiveView would write every event with its parameters to the log —
  the number and the code the person types among them. A failure inside an event
  is rescued and only its class is logged, so a crash report cannot carry them
  either.
  """

  use Phoenix.LiveView, log: false
  use Gettext, backend: PhoenixKitSms.Gettext

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]
  import PhoenixKitWeb.Components.Core.Input, only: [input: 1]

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitSms.{Account, Config, Phone, Verification}
  alias PhoenixKitWeb.Components.LayoutWrapper
  alias PhoenixKitWeb.Components.ProfileSettingsTabs
  alias PhoenixKitWeb.Users.MultiSession

  require Logger

  @max_attempts 5

  @impl true
  def mount(_params, session, socket) do
    case signed_in_user(socket) do
      nil ->
        {:ok, redirect(socket, to: Routes.path("/users/log-in"))}

      user ->
        {:ok,
         socket
         |> assign(
           user_uuid: user.uuid,
           impersonated: MultiSession.impersonated?(session),
           page_title: gettext("SMS"),
           page_subtitle: gettext("The number your text messages go to"),
           page_section: gettext("Profile Settings"),
           page_section_path: Routes.path("/profile/settings"),
           project_title: Settings.get_project_title(),
           url_path: Routes.path("/profile/settings/sms"),
           matrix_path: Routes.path("/profile/settings/notifications"),
           phone_error: nil,
           code_error: nil,
           shown_code: nil
         )
         |> refresh()}
    end
  end

  defp signed_in_user(socket) do
    case socket.assigns[:phoenix_kit_current_scope] do
      %Scope{user: %{uuid: uuid}} when is_binary(uuid) -> Account.load(uuid)
      _ -> nil
    end
  end

  # ── events ────────────────────────────────────────────────────────────

  @impl true
  def handle_event("send_code", %{"phone" => %{"number" => number}}, socket)
      when is_binary(number) do
    {:noreply, guarded(socket, &send_code(&1, number))}
  end

  def handle_event("confirm", %{"code" => %{"value" => code}}, socket) when is_binary(code) do
    {:noreply, guarded(socket, &confirm(&1, code))}
  end

  def handle_event("remove", _params, socket) do
    {:noreply, guarded(socket, &remove/1)}
  end

  # A crafted event, or one nobody sends.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # A failure inside is logged as its class only (never the event's content) and
  # shown as a plain "try again".
  defp guarded(socket, fun) do
    fun.(socket)
  rescue
    exception ->
      Logger.error("[PhoenixKitSms] the profile page failed (#{inspect(exception.__struct__)})")
      failed(socket)
  catch
    kind, _reason ->
      Logger.error("[PhoenixKitSms] the profile page failed (#{inspect(kind)})")
      failed(socket)
  end

  defp failed(socket),
    do: assign(socket, phone_error: gettext("Something went wrong. Try again."))

  defp send_code(%{assigns: %{impersonated: true}} = socket, _number), do: socket

  defp send_code(socket, number) do
    case Verification.request_code(user(socket), number, false) do
      {:ok, :sent} ->
        socket |> assign(phone_error: nil, code_error: nil, shown_code: nil) |> refresh()

      {:ok, {:shown, code}} ->
        socket |> assign(phone_error: nil, code_error: nil, shown_code: code) |> refresh()

      {:error, reason} ->
        socket |> assign(phone_error: error_text(reason), shown_code: nil) |> refresh()
    end
  end

  defp confirm(%{assigns: %{impersonated: true}} = socket, _code), do: socket

  defp confirm(socket, code) do
    case Verification.confirm(user(socket), code, false) do
      :ok ->
        socket |> assign(phone_error: nil, code_error: nil, shown_code: nil) |> refresh()

      {:error, reason} ->
        socket = refresh(socket)
        # The wrong code that used up the last attempt: the form is gone, say why.
        reason =
          if reason == :wrong and socket.assigns.pending == nil, do: :too_many, else: reason

        # A shown code stays only while a wrong guess can still be followed by
        # another try with it; an expired or used-up one is gone from the page.
        shown = if reason == :wrong, do: socket.assigns.shown_code
        assign(socket, code_error: error_text(reason), shown_code: shown)
    end
  end

  defp remove(%{assigns: %{impersonated: true}} = socket), do: socket

  defp remove(socket) do
    case Verification.remove(user(socket), false) do
      :ok -> socket |> assign(phone_error: nil, code_error: nil, shown_code: nil) |> refresh()
      {:error, reason} -> assign(socket, phone_error: error_text(reason))
    end
  end

  # The account as it stands now, never the one the page was opened with.
  defp user(socket), do: Account.load(socket.assigns.user_uuid)

  # ── state ─────────────────────────────────────────────────────────────

  defp refresh(socket) do
    user = user(socket)
    config = if user, do: Account.config(user), else: %{}

    assign(socket,
      available: Verification.available?(),
      connection: Config.integration_uuid() != nil,
      eligible: Account.usable?(user),
      confirmed: Account.confirmed_number(config),
      verified_on: verified_on(config),
      disabled_reason: disabled_reason(config),
      reconfirm: reconfirm?(config),
      pending: pending(config),
      phone_form: to_form(%{"number" => prefill(user, config)}, as: :phone),
      code_form: to_form(%{"value" => ""}, as: :code)
    )
  end

  defp verified_on(%{"phone_verified_at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, datetime, _offset} -> Calendar.strftime(datetime, "%d.%m.%Y")
      _ -> nil
    end
  end

  defp verified_on(_config), do: nil

  # Why the module switched the channel off; nothing for a channel the person
  # turned off themselves.
  defp disabled_reason(%{"enabled" => false, "disabled_reason" => reason}) when is_binary(reason),
    do: reason_text(reason)

  defp disabled_reason(_config), do: nil

  defp reason_text(reason) do
    if reason == Account.number_failure_reason(),
      do: gettext("The provider reports that this number cannot receive messages"),
      else: reason
  end

  # Confirmed in test mode, and the mode is not test mode any more (R24).
  defp reconfirm?(%{"phone" => phone, "phone_verified_via" => "log_only"}) when is_binary(phone),
    do: Config.mode() != :log_only

  defp reconfirm?(_config), do: false

  # The number a code is waiting for, while it can still be entered.
  defp pending(%{"phone_pending" => number, "code_hash" => hash} = config)
       when is_binary(number) and is_binary(hash) do
    if not expired?(config) and attempts(config) < @max_attempts, do: number
  end

  defp pending(_config), do: nil

  defp attempts(%{"code_attempts" => n}) when is_integer(n), do: n
  defp attempts(_config), do: 0

  defp expired?(%{"code_expires_at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, expires, _} -> DateTime.compare(DateTime.utc_now(), expires) != :lt
      _ -> true
    end
  end

  defp expired?(_config), do: true

  # What the number field starts with: the number a code is waiting for, the
  # number to confirm again, else the profile's own phone — only when it is
  # already a full international number, never a guess.
  defp prefill(user, config) do
    candidate =
      config["phone_pending"] || config["phone"] ||
        (user && (user.custom_fields || %{})["phone"])

    case Phone.normalize(candidate) do
      {:ok, number} -> number
      {:error, _} -> ""
    end
  end

  # ── words ─────────────────────────────────────────────────────────────

  defp error_text(:budget),
    do: gettext("Too many codes were requested. Try again in an hour.")

  defp error_text(:not_allowed),
    do:
      gettext(
        "This number is not on the list of numbers allowed while the module is being tested."
      )

  defp error_text(:invalid_number), do: gettext("That does not look like a phone number.")

  defp error_text(:no_country_code),
    do: gettext("Write the number with the country code, for example +372 5555 1234.")

  defp error_text(:unavailable), do: gettext("Number confirmation is not available now.")

  defp error_text(:impersonated),
    do: gettext("The number cannot be changed in a borrowed session.")

  defp error_text(:not_eligible), do: gettext("This account cannot receive text messages.")
  defp error_text(:send_failed), do: gettext("The code could not be sent. Try again later.")
  defp error_text(:wrong), do: gettext("The code is wrong.")
  defp error_text(:expired), do: gettext("The code has expired. Ask for a new one.")
  defp error_text(:too_many), do: gettext("Too many wrong codes. Ask for a new one.")
  defp error_text(:none), do: gettext("No code is waiting. Ask for a new one.")

  # ── page ──────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <LayoutWrapper.app_layout
      socket={@socket}
      flash={@flash}
      phoenix_kit_current_scope={@phoenix_kit_current_scope}
      page_title={@page_title}
      page_subtitle={@page_subtitle}
      page_section={@page_section}
      page_section_path={@page_section_path}
      current_path={@url_path}
      project_title={@project_title}
      current_locale={assigns[:current_locale]}
    >
      <div class="px-4 py-6">
        <ProfileSettingsTabs.profile_tabs active="sms" scope={@phoenix_kit_current_scope} />

        <div class="flex w-full max-w-xl flex-col gap-4">
          <.notice :if={not @available} id="sms-unavailable" kind="warning">
            {gettext("Text messages are not available on this site now.")}
          </.notice>

          <.notice :if={@available and not @connection} id="sms-no-connection" kind="warning">
            {gettext("Text messages are not set up on this site yet. Ask an administrator.")}
          </.notice>

          <.notice :if={@available and @connection and @impersonated} id="sms-impersonated" kind="info">
            {gettext("You are in someone else's session: the number cannot be changed here.")}
          </.notice>

          <.notice :if={@available and not @eligible} id="sms-not-eligible" kind="info">
            {gettext("This account cannot receive text messages.")}
          </.notice>

          <.notice :if={@disabled_reason} id="sms-disabled-reason" kind="error">
            <span class="font-medium">{gettext("Text messages to you are switched off:")}</span>
            {@disabled_reason}
            <span class="block">
              {gettext("Remove the number and confirm it again, or enter another one.")}
            </span>
          </.notice>

          <.notice :if={@reconfirm} id="sms-reconfirm" kind="warning">
            {gettext(
              "Your number was confirmed in test mode, where no message is sent. Confirm it again with a real code to receive text messages."
            )}
          </.notice>

          <div :if={ready?(assigns)} class="flex flex-col gap-4">
            <div :if={match?({:ok, _}, @confirmed)} id="sms-verified" class="card card-border bg-base-100">
              <div class="card-body gap-3 p-4">
                <p class="flex items-start gap-2">
                  <.icon name="hero-check-circle" class="size-6 shrink-0 text-success" />
                  <span class="min-w-0 break-words">
                    {gettext("The number %{number} is confirmed.", number: elem(@confirmed, 1))}
                    <span :if={@verified_on} class="block text-sm text-base-content/70">
                      {gettext("Confirmed on %{date}", date: @verified_on)}
                    </span>
                  </span>
                </p>
                <p class="text-sm">
                  {gettext(
                    "Nothing is sent yet: choose what you want to receive by SMS in the notification settings."
                  )}
                  <.link
                    id="sms-matrix-link"
                    navigate={@matrix_path}
                    class="link link-primary inline-flex min-h-10 items-center"
                  >
                    {gettext("Choose notifications")}
                  </.link>
                </p>
                <div>
                  <button
                    id="sms-remove"
                    type="button"
                    phx-click="remove"
                    data-confirm={gettext("Remove this number?")}
                    class="btn btn-outline btn-error btn-sm"
                  >
                    {gettext("Remove the number")}
                  </button>
                </div>
              </div>
            </div>

            <div :if={not match?({:ok, _}, @confirmed)} class="flex flex-col gap-4">
              <.form for={@phone_form} id="sms-phone-form" phx-submit="send_code" class="flex flex-col gap-3">
                <.input
                  wrap_label
                  id="sms-phone"
                  type="tel"
                  name="phone[number]"
                  label={gettext("Number for text messages")}
                  value={@phone_form[:number].value}
                  placeholder="+372 5555 1234"
                  autocomplete="tel"
                  maxlength="32"
                  hint={gettext("With the country code, for example +372 5555 1234.")}
                />
                <p :if={@phone_error} id="sms-phone-error" role="alert" class="text-sm text-error">
                  {@phone_error}
                </p>
                <div>
                  <button id="sms-send-code" type="submit" class="btn btn-primary" phx-disable-with={gettext("Sending…")}>
                    {if @pending, do: gettext("Send a new code"), else: gettext("Send the code")}
                  </button>
                </div>
              </.form>

              <div :if={@shown_code} id="sms-test-mode-code" class="alert alert-info">
                <.icon name="hero-beaker" class="size-5 shrink-0" />
                <span class="min-w-0 break-words">
                  {gettext("Test mode: no message is sent. Your code is")}
                  <strong class="font-mono text-lg">{@shown_code}</strong>
                </span>
              </div>

              <p :if={@code_error} id="sms-code-error" role="alert" class="text-sm text-error">
                {@code_error}
              </p>

              <.form :if={@pending} for={@code_form} id="sms-code-form" phx-submit="confirm" class="flex flex-col gap-3">
                <p class="text-sm text-base-content/70">
                  {gettext("A code was sent to %{number}. It is valid for 10 minutes.", number: @pending)}
                </p>
                <.input
                  wrap_label
                  id="sms-code"
                  type="text"
                  name="code[value]"
                  label={gettext("Code from the message")}
                  value=""
                  inputmode="numeric"
                  autocomplete="one-time-code"
                  maxlength="6"
                  placeholder="123456"
                />
                <div>
                  <button id="sms-confirm" type="submit" class="btn btn-primary" phx-disable-with={gettext("Checking…")}>
                    {gettext("Confirm the number")}
                  </button>
                </div>
              </.form>
            </div>
          </div>
        </div>
      </div>
    </LayoutWrapper.app_layout>
    """
  end

  # Forms and the confirmed card are shown only when the person can use them.
  defp ready?(assigns) do
    assigns.available and assigns.connection and assigns.eligible and not assigns.impersonated
  end

  attr(:id, :string, required: true)
  attr(:kind, :string, default: "info")
  slot(:inner_block, required: true)

  defp notice(assigns) do
    ~H"""
    <div id={@id} role="alert" class={["alert items-start", alert_class(@kind)]}>
      <.icon name="hero-information-circle" class="size-5 shrink-0" />
      <div class="min-w-0 break-words text-sm">{render_slot(@inner_block)}</div>
    </div>
    """
  end

  defp alert_class("warning"), do: "alert-warning"
  defp alert_class("error"), do: "alert-error"
  defp alert_class(_kind), do: "alert-info"
end
