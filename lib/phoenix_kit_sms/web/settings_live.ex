defmodule PhoenixKitSms.Web.SettingsLive do
  @moduledoc """
  Settings → SMS (`/admin/settings/sms`): the connection, the mode and the
  allowed numbers, working hours, daily limits, how long the log is kept, the
  address the provider reports to, who is told when SMS stop going out, and a
  test send.

  The watchers (`PhoenixKitSms.Alerts`) have a small form and a Save of their
  own, chosen among the Owners, the people with the `sms` permission and the
  watchers there are; nobody chosen, or nobody chosen who is active, means every
  Owner. A save from a page whose list is no longer the stored one is refused.

  The form is checked as a whole before anything is written
  (`PhoenixKitSms.Web.SettingsForm`); a save writes only what the operator
  changed (against what the form was loaded with) and one activity entry that
  names the keys, never a value — also when a later write fails, for the keys
  already written. Switching the mode to `live` starts paid sending, so it waits
  for a second, explicit click, decided on the mode stored at that moment.

  Banners say what is wrong around the module: not in test mode, no usable
  connection, the host's Oban not running the `sms` queue, no time zone for the
  working hours (`PhoenixKitSms.Health`).

  Needs the `sms` permission: checked on mount and again, against the session as
  it is now, on every event that writes or sends (`PhoenixKitSms.Web.Access`).

  `log: false`: LiveView would log every event with its parameters — the numbers
  of the allowed list and of the test send among them.
  """

  use Phoenix.LiveView, log: false
  use Gettext, backend: PhoenixKitSms.Gettext

  import PhoenixKitSms.Web.Components
  import PhoenixKitWeb.Components.Core.Checkbox, only: [checkbox: 1]
  import PhoenixKitWeb.Components.Core.FormSection, only: [form_section: 1]
  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]
  import PhoenixKitWeb.Components.Core.Input, only: [input: 1]
  import PhoenixKitWeb.Components.Core.Modal, only: [modal: 1]
  import PhoenixKitWeb.Components.Core.Select, only: [select: 1]
  import PhoenixKitWeb.Components.Core.Textarea, only: [textarea: 1]

  alias PhoenixKit.Activity
  alias PhoenixKit.Integrations
  alias PhoenixKit.Integrations.Providers, as: IntegrationProviders
  alias PhoenixKit.PubSub.Manager, as: PubSub
  alias PhoenixKit.Utils.Routes
  alias PhoenixKit.Utils.TimeZone
  alias PhoenixKitSms.{Alerts, CallbackUrl, Config, Health, Messages, Phone}
  alias PhoenixKitSms.Web.{Access, SettingsForm}
  alias PhoenixKitWeb.Actor

  # Test sends one person may make in a minute and in a day (the site's own
  # daily cap is 200: one person must not use it up).
  @test_per_minute 5
  @test_per_day 20

  @impl true
  def mount(_params, session, socket) do
    socket = Access.assign_session(socket, session)

    if Access.allowed?(socket) do
      if connected?(socket), do: PubSub.subscribe(Messages.topic())

      {:ok,
       socket
       |> assign(
         page_title: gettext("SMS"),
         page_subtitle: gettext("Settings of text messages"),
         page_section: gettext("Settings"),
         page_section_path: Routes.path("/admin/settings"),
         log_path: Routes.path("/admin/sms"),
         integrations_path: Routes.path("/admin/settings/integrations"),
         errors: [],
         pending: nil,
         timezone_refused?: false,
         test_result: nil,
         test_error: nil
       )
       |> refresh()}
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("You do not have access to the SMS settings."))
       |> push_navigate(to: Routes.path("/admin"))}
    end
  end

  # ── events ────────────────────────────────────────────────────────────

  @impl true
  def handle_event("validate", %{"settings" => params}, socket) when is_map(params) do
    {:noreply, assign_form(socket, Map.merge(socket.assigns.values, form_values(params)))}
  end

  def handle_event("save", %{"settings" => params}, socket) when is_map(params) do
    if Access.allowed?(socket),
      do: {:noreply, save(socket, params)},
      else: {:noreply, denied(socket)}
  end

  def handle_event("confirm_live", _params, %{assigns: %{pending: %{params: params}}} = socket) do
    if Access.allowed?(socket),
      do: {:noreply, save(socket, params, confirmed?: true)},
      else: {:noreply, denied(socket)}
  end

  def handle_event("cancel_live", _params, socket), do: {:noreply, assign(socket, pending: nil)}

  def handle_event("test_send", %{"test" => %{"number" => number}}, socket)
      when is_binary(number) do
    if Access.allowed?(socket),
      do: {:noreply, test_send(socket, number)},
      else: {:noreply, denied(socket)}
  end

  def handle_event("save_watchers", %{"watchers" => %{"uuids" => uuids}}, socket)
      when is_list(uuids) do
    if Access.allowed?(socket),
      do: {:noreply, save_watchers(socket, uuids)},
      else: {:noreply, denied(socket)}
  end

  # A crafted event without the fields the page sends, or one nobody sends.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:sms_status, uuid, _status}, socket) do
    case socket.assigns.test_result do
      %{uuid: ^uuid} = result ->
        if Access.allowed?(socket),
          do: {:noreply, assign(socket, :test_result, test_result(Messages.get(uuid), result))},
          else: {:noreply, denied(socket) |> push_navigate(to: Routes.path("/admin"))}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp denied(socket),
    do: put_flash(socket, :error, gettext("You do not have access to the SMS settings."))

  # ── saving ────────────────────────────────────────────────────────────

  # `confirmed?`: the operator clicked "go live". What is written is decided
  # now, against the settings as they are now — not against what was decided when
  # Save was pressed — and the mode against the stored mode, so that the click
  # goes live from whatever mode is stored at this moment.
  defp save(socket, params, opts \\ []) do
    confirmed? = Keyword.get(opts, :confirmed?, false)
    offered = Enum.map(socket.assigns.connections, & &1.uuid)
    # A new save replaces whatever waited for a confirmation.
    socket = assign(socket, pending: nil)

    loaded =
      if confirmed?,
        do: Map.put(socket.assigns.loaded, :mode, to_string(Config.mode())),
        else: socket.assigns.loaded

    case SettingsForm.parse(params, offered, loaded) do
      {:ok, changes, conflicts} when changes == %{} ->
        socket
        |> assign(errors: [], timezone_refused?: false)
        |> after_nothing(conflicts, params)

      {:ok, %{mode: "live"}, _conflicts} when not confirmed? ->
        # Whatever the page showed, going live from a mode that is not live now
        # (`parse/3` drops a mode that is) waits for the click.
        socket
        |> assign(errors: [], timezone_refused?: false)
        |> assign(pending: %{params: params})
        |> assign_form(Map.merge(socket.assigns.values, form_values(params)))

      {:ok, changes, conflicts} ->
        apply_changes(socket, changes, conflicts, params)

      {:error, errors} ->
        socket
        |> assign(
          errors: errors,
          timezone_refused?: List.keymember?(errors, "timezone", 0)
        )
        |> assign_form(Map.merge(socket.assigns.values, form_values(params)))
    end
  end

  # Nothing the operator changed is left to write. Their page may still be stale
  # (the settings changed elsewhere, to what the form says): then it shows what
  # is stored, instead of a mode or a number that is not the real one.
  defp after_nothing(socket, [], params) do
    if SettingsForm.snapshot() == socket.assigns.loaded do
      socket
      |> assign_form(socket.assigns.values |> Map.merge(form_values(params)))
      |> put_flash(:info, gettext("Nothing to save: the settings are as they were."))
    else
      socket
      |> refresh()
      |> put_flash(
        :error,
        gettext("The settings were changed by someone else. The page shows them now.")
      )
    end
  end

  defp after_nothing(socket, conflicts, params),
    do: socket |> refresh() |> put_conflicts(conflicts, params)

  defp apply_changes(socket, changes, conflicts, params) do
    # The mode the change starts from is the one stored now, not the page's.
    old_mode = Config.mode()

    socket =
      case SettingsForm.save(changes, Actor.uuid(socket)) do
        {:ok, keys} ->
          log_saved(socket, keys, old_mode)

          socket
          |> assign(errors: [], timezone_refused?: false)
          |> refresh()
          |> put_flash(:info, gettext("Settings saved."))

        {:error, _key, written} ->
          if written != [], do: log_saved(socket, written, old_mode)

          socket
          |> refresh()
          |> put_flash(:error, save_failed(written))
      end

    put_conflicts(socket, conflicts, params)
  end

  defp save_failed([]), do: gettext("The settings could not be saved. Try again.")

  defp save_failed(written) do
    gettext("Only some of the settings were saved: %{names}. The rest could not be. Try again.",
      names: names(written)
    )
  end

  defp put_conflicts(socket, [], _params), do: socket

  # What the operator typed stays in the form (an allowed list is typed by hand);
  # the message says what the other administrator set. The page has been
  # refreshed, so saving again is an explicit decision to replace it. The message
  # joins one that is already there (a failed save's).
  defp put_conflicts(socket, conflicts, params) do
    typed = params |> form_values() |> Map.take(Enum.map(conflicts, &field_name/1))

    message =
      gettext("Someone else changed this meanwhile, so it stays as they set it: %{names}.",
        names: conflict_names(socket.assigns.loaded, conflicts)
      ) <> " " <> gettext("What you typed is still in the form; save again to replace it.")

    socket
    |> assign_form(Map.merge(socket.assigns.values, typed))
    |> put_flash(:error, join_flash(Phoenix.Flash.get(socket.assigns.flash, :error), message))
  end

  defp join_flash(nil, message), do: message
  defp join_flash(first, message), do: first <> " " <> message

  defp field_name(:window_days), do: "days"
  defp field_name(key), do: Atom.to_string(key)

  # Each key with the value the other administrator set. The allowed list is
  # named without its numbers.
  defp conflict_names(current, keys) do
    Enum.map_join(keys, ", ", fn
      :allowlist -> key_label(:allowlist)
      key -> "#{key_label(key)} (#{value_text(key, Map.get(current, key))})"
    end)
  end

  defp value_text(:mode, value) do
    Enum.find_value(mode_options(), to_string(value), fn {key, label, _hint} ->
      if key == to_string(value), do: label
    end)
  end

  defp value_text(:window_enabled, true), do: gettext("on")
  defp value_text(:window_enabled, false), do: gettext("off")

  defp value_text(:window_days, days) when is_list(days),
    do: Enum.map_join(days, ", ", &day_label/1)

  defp value_text(:integration_uuid, nil), do: gettext("not chosen")

  defp value_text(:integration_uuid, uuid) do
    case Enum.find(connections(), &(&1.uuid == uuid)) do
      %{name: name} -> name
      nil -> gettext("unknown")
    end
  end

  defp value_text(_key, nil), do: "—"
  defp value_text(_key, value), do: to_string(value)

  defp names(keys), do: Enum.map_join(keys, ", ", &key_label/1)

  # One entry for the save, naming the keys; one more for a change of mode. Never
  # a value (the allowed list is numbers), never a number or a text.
  defp log_saved(socket, keys, old_mode) do
    opts = Actor.opts(socket)

    Activity.log(
      "sms",
      "sms.settings_changed",
      opts ++ [metadata: %{"keys" => Enum.map(keys, &Atom.to_string/1)}]
    )

    if :mode in keys do
      Activity.log(
        "sms",
        "sms.mode_changed",
        opts ++
          [metadata: %{"from" => Atom.to_string(old_mode), "to" => Atom.to_string(Config.mode())}]
      )
    end

    :ok
  end

  # ── who is told ───────────────────────────────────────────────────────

  defp save_watchers(socket, uuids) do
    %{watcher_candidates: candidates, watchers_loaded: loaded} = socket.assigns
    offered = Enum.map(candidates, & &1.uuid)

    case SettingsForm.save_watchers(uuids, offered, loaded, Actor.uuid(socket)) do
      :saved ->
        log_saved(socket, [:alert_watchers], Config.mode())

        socket
        |> assign_watchers()
        |> put_flash(:info, gettext("Settings saved."))

      :unchanged ->
        socket
        |> assign_watchers()
        |> put_flash(:info, gettext("Nothing to save: the settings are as they were."))

      {:error, :not_offered} ->
        socket
        |> assign_watchers()
        |> put_flash(:error, gettext("Choose people from the list."))

      {:error, :changed} ->
        socket
        |> assign_watchers()
        |> put_flash(
          :error,
          gettext("The settings were changed by someone else. The page shows them now.")
        )

      {:error, :write_failed} ->
        socket
        |> assign_watchers()
        |> put_flash(:error, gettext("The settings could not be saved. Try again."))
    end
  end

  # A chosen user who is gone is not listed, so they do not count as chosen
  # here, as they do not when the watchers are told. `watchers_loaded` is the
  # stored list the form starts from, read first: a change made while the rest
  # is read is then refused at the save, not overwritten.
  defp assign_watchers(socket) do
    stored = Config.alert_watchers()

    candidates =
      Enum.map(
        Alerts.watcher_candidates(),
        &%{uuid: &1.uuid, email: &1.email, active?: &1.is_active}
      )

    chosen = Enum.filter(candidates, &(&1.uuid in stored))

    assign(socket,
      watcher_candidates: candidates,
      watchers_loaded: stored,
      watchers: Enum.map(chosen, & &1.uuid),
      watchers_inactive?: chosen != [] and not Enum.any?(chosen, & &1.active?)
    )
  end

  # ── the test send ─────────────────────────────────────────────────────

  defp test_send(socket, number) do
    case Phone.normalize(number) do
      {:ok, normalized} ->
        send_test(socket, normalized)

      {:error, :no_country_code} ->
        assign(socket,
          test_result: nil,
          test_error: gettext("Write the number with the country code, like +372 5555 1234.")
        )

      {:error, _} ->
        assign(socket, test_result: nil, test_error: gettext("That is not a phone number."))
    end
  end

  defp send_test(socket, number) do
    actor = Actor.uuid(socket)

    cond do
      is_nil(actor) ->
        assign(socket,
          test_result: nil,
          test_error: gettext("The test message could not be made.")
        )

      Messages.count_test_sends(actor, 60) >= @test_per_minute ->
        assign(socket,
          test_result: nil,
          test_error: gettext("Too many test messages in a minute. Wait a little.")
        )

      Messages.count_test_sends(actor, 86_400) >= @test_per_day ->
        assign(socket,
          test_result: nil,
          test_error:
            gettext("Too many test messages today (at most %{max}). Try again tomorrow.",
              max: @test_per_day
            )
        )

      true ->
        send_test(socket, number, actor)
    end
  end

  defp send_test(socket, number, actor) do
    body = gettext("This is a test SMS from the site.")

    case PhoenixKitSms.send(number, body, source: "test", tags: %{"_test_actor" => actor}) do
      {:ok, row} ->
        Activity.log(
          "sms",
          "sms.test_sent",
          Actor.opts(socket) ++
            [
              resource_type: "sms_message",
              resource_uuid: row.uuid,
              metadata: %{"mode" => to_string(Config.mode())}
            ]
        )

        assign(socket, test_result: test_result(row, nil), test_error: nil)

      {:error, :disabled} ->
        assign(socket, test_result: nil, test_error: gettext("The SMS module is switched off."))

      {:error, _reason} ->
        assign(socket,
          test_result: nil,
          test_error: gettext("The test message could not be made.")
        )
    end
  end

  # What the page keeps of the test row: its uuid, status, the reason, and the
  # trial template that went instead of the text, if one did.
  defp test_result(%{uuid: uuid, status: status, error_code: code} = row, _old) do
    %{
      uuid: uuid,
      status: status,
      error_code: code,
      trial_template: uuid |> Messages.events() |> Messages.trial_template(),
      accepted?: is_binary(row.provider_message_id)
    }
  end

  defp test_result(nil, old), do: old

  # ── what the page shows ───────────────────────────────────────────────

  # Everything read from the settings: the form's values, the connections, the
  # banners, the callback address. Called on mount and after a write.
  defp refresh(socket) do
    connections = connections()

    socket
    |> assign(
      mode: Config.mode(),
      loaded: SettingsForm.snapshot(),
      connections: connections,
      connection_state: Health.connection_state(connections),
      queue_missing?: Health.queue_missing?(),
      timezone_missing?: Health.timezone_missing?(),
      core_dedup?: Health.core_dedup?(),
      callback: callback()
    )
    |> assign_watchers()
    |> assign_form(SettingsForm.values())
  end

  defp assign_form(socket, values) do
    assign(socket, values: values, form: to_form(values, as: :settings))
  end

  # The values the form sent, kept as strings for redisplay (nothing else); only
  # the days are a list.
  defp form_values(params) do
    for {key, value} <- params, is_binary(key), into: %{} do
      {key, form_value(key, value)}
    end
  end

  defp form_value("days", values) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp form_value(_key, value), do: to_string_value(value)

  defp to_string_value(value) when is_binary(value), do: value
  defp to_string_value(_value), do: ""

  # The connections of providers that can send SMS — only what the page shows.
  # The page lists them itself: core's picker has no capability filter.
  defp connections do
    for provider <- IntegrationProviders.with_capability(:sms_send),
        connection <- Integrations.list_connections(provider.key) do
      %{
        uuid: connection.uuid,
        name: connection.name,
        provider: provider.name,
        status: connection.data["status"]
      }
    end
  end

  defp callback do
    case Config.integration_uuid() do
      nil ->
        nil

      uuid ->
        url = Routes.url(CallbackUrl.path(uuid), locale: :none)
        %{url: url, public?: CallbackUrl.public?(url)}
    end
  end

  defp connection_options(connections) do
    Enum.map(connections, fn c ->
      {"#{c.name} — #{c.provider} · #{status_text(c.status)}", c.uuid}
    end)
  end

  defp status_text("connected"), do: gettext("connected")
  defp status_text("configured"), do: gettext("not checked yet")
  defp status_text("error"), do: gettext("error")
  defp status_text(_other), do: gettext("not connected")

  defp field_label("integration_uuid"), do: gettext("Connection")
  defp field_label("mode"), do: gettext("Mode")
  defp field_label("allowlist"), do: gettext("Allowed numbers")
  defp field_label("window_enabled"), do: gettext("Working hours")
  defp field_label("days"), do: gettext("Working days")
  defp field_label("window_from"), do: gettext("Opens at")
  defp field_label("window_to"), do: gettext("Closes at")
  defp field_label("timezone"), do: gettext("Time zone")
  defp field_label("limit_user_day"), do: gettext("Limit per number per day")
  defp field_label("limit_global_day"), do: gettext("Limit for the site per day")
  defp field_label("retention_days"), do: gettext("Keep the log, days")
  defp field_label("summary_threshold"), do: gettext("Summary from how many held SMS")
  defp field_label(_other), do: gettext("Settings")

  defp key_label(:window_days), do: field_label("days")
  defp key_label(key), do: key |> Atom.to_string() |> field_label()

  defp error_for(errors, field) do
    case List.keyfind(errors, field, 0) do
      {_field, message} -> [message]
      nil -> []
    end
  end

  defp day_label(1), do: gettext("Mon")
  defp day_label(2), do: gettext("Tue")
  defp day_label(3), do: gettext("Wed")
  defp day_label(4), do: gettext("Thu")
  defp day_label(5), do: gettext("Fri")
  defp day_label(6), do: gettext("Sat")
  defp day_label(7), do: gettext("Sun")

  defp mode_options do
    [
      {"log_only", gettext("Log only"),
       gettext("Nothing is sent; messages are written to the log.")},
      {"allowlist", gettext("Allowed numbers only"),
       gettext("SMS go only to the numbers on the list below; others are stopped.")},
      {"live", gettext("Live"), gettext("Every message is sent, and paid for.")}
    ]
  end

  defp bound_min(key), do: key |> Config.bounds() |> elem(0)
  defp bound_max(key), do: key |> Config.bounds() |> elem(1)

  defp retention_zero?(values), do: String.trim(values["retention_days"] || "") == "0"

  defp day_checked?(values, day), do: Integer.to_string(day) in List.wrap(values["days"])

  # ── render ────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex w-full max-w-3xl flex-col gap-4 px-4 py-6">
      <.mode_banner mode={@mode} />

      <.banner :if={@connection_state == :none} id="sms-connection-banner">
        {gettext("No connection is chosen, so nothing can be sent. Choose one below.")}
      </.banner>
      <.banner :if={match?({:unusable, _}, @connection_state)} id="sms-connection-banner" kind="error">
        {gettext("The chosen connection is not working. Check it in Integrations; until then messages fail.")}
      </.banner>
      <.banner :if={@queue_missing?} id="sms-queue-banner" kind="error">
        {gettext(
          "The site does not run the “sms” job queue, so messages wait unsent. Run the PhoenixKit update, or add the queue sms: 5 to the Oban settings."
        )}
      </.banner>
      <.banner :if={@timezone_missing? or @timezone_refused?} id="sms-timezone-banner">
        {gettext(
          "Working hours need a time zone, and none is set. Until one is chosen, messages that wait for working hours are held."
        )}
      </.banner>
      <.banner :if={not @core_dedup?} id="sms-core-note" kind="info">
        {gettext(
          "Protection against the same notification being sent twice needs a newer PhoenixKit; with this one it is off."
        )}
      </.banner>

      <.form for={@form} id="sms-settings-form" phx-change="validate" phx-submit="save" class="flex flex-col gap-4">
        <div :if={@errors != []} id="sms-form-errors" role="alert" class="alert alert-error">
          <.icon name="hero-exclamation-circle" class="size-5 shrink-0" />
          <ul class="min-w-0 list-inside list-disc text-sm">
            <li :for={{field, message} <- @errors}>
              <span class="font-medium">{field_label(field)}:</span> {message}
            </li>
          </ul>
        </div>

        <.form_section title={gettext("Connection")} icon="hero-signal">
          <.select
            wrap_label
            id="sms-integration"
            name="settings[integration_uuid]"
            label={gettext("Connection used for sending")}
            value={@values["integration_uuid"]}
            options={connection_options(@connections)}
            prompt={gettext("— not chosen —")}
            errors={error_for(@errors, "integration_uuid")}
          />
          <p :if={@connections == []} class="text-sm text-base-content/70">
            {gettext("No connection that can send SMS yet.")}
          </p>
          <p class="text-sm">
            <.link
              id="sms-integrations-link"
              navigate={@integrations_path}
              class="link link-primary inline-flex min-h-10 items-center"
            >
              {gettext("Add or check connections in Integrations")}
            </.link>
          </p>

          <div :if={@callback} class="flex flex-col gap-2">
            <.input
              wrap_label
              id="sms-callback-url"
              type="text"
              name="callback_url"
              label={gettext("Address the provider reports delivery to")}
              value={@callback.url}
              readonly
              class="font-mono text-xs"
              hint={gettext("The provider calls it to tell the site that a message was delivered.")}
            />
            <.banner :if={not @callback.public?} id="sms-callback-warning">
              {gettext(
                "This address is not reachable from the internet (it needs https and a public site address). Delivery is not reported; messages stay at “Sent”."
              )}
            </.banner>
          </div>
        </.form_section>

        <.form_section title={gettext("Mode")} icon="hero-adjustments-horizontal">
          <fieldset class="flex flex-col gap-2" aria-label={gettext("Mode")}>
            <label
              :for={{value, title, hint} <- mode_options()}
              class="flex min-h-12 cursor-pointer items-start gap-3 rounded-box border border-base-300 p-3 has-[:checked]:border-primary has-[:checked]:bg-primary/5"
            >
              <input
                type="radio"
                id={"sms-mode-#{value}"}
                name="settings[mode]"
                value={value}
                checked={@values["mode"] == value}
                class="radio radio-primary mt-0.5"
              />
              <span class="min-w-0">
                <span class="block font-medium">{title}</span>
                <span class="block text-sm text-base-content/70">{hint}</span>
              </span>
            </label>
          </fieldset>
          <.textarea
            wrap_label
            id="sms-allowlist"
            name="settings[allowlist]"
            label={gettext("Allowed numbers")}
            value={@values["allowlist"]}
            rows="3"
            placeholder="+372 5555 1234"
            hint={gettext("One number per line, with the country code. Used in the “Allowed numbers only” mode.")}
            errors={error_for(@errors, "allowlist")}
          />
        </.form_section>

        <.form_section title={gettext("Working hours")} icon="hero-clock">
          <.checkbox
            id="sms-window-enabled"
            name="settings[window_enabled]"
            variant="toggle"
            checked={@values["window_enabled"] == "true"}
            label={gettext("Hold notification SMS outside working hours")}
          />
          <div class="flex flex-wrap gap-2" role="group" aria-label={gettext("Working days")}>
            <input type="hidden" name="settings[days][]" value="" />
            <.checkbox
              :for={day <- 1..7}
              id={"sms-day-#{day}"}
              name="settings[days][]"
              value={Integer.to_string(day)}
              unchecked_value={nil}
              checked={day_checked?(@values, day)}
              label={day_label(day)}
              wrapper_class="min-h-10"
            />
          </div>
          <p :if={error_for(@errors, "days") != []} class="text-sm text-error">{error_for(@errors, "days")}</p>
          <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <.input
              wrap_label
              id="sms-window-from"
              type="time"
              name="settings[window_from]"
              label={gettext("Opens at")}
              value={@values["window_from"]}
              errors={error_for(@errors, "window_from")}
            />
            <.input
              wrap_label
              id="sms-window-to"
              type="time"
              name="settings[window_to]"
              label={gettext("Closes at")}
              value={@values["window_to"]}
              errors={error_for(@errors, "window_to")}
            />
          </div>
          <.select
            wrap_label
            id="sms-timezone"
            name="settings[timezone]"
            label={gettext("Time zone")}
            value={@values["timezone"]}
            options={TimeZone.options(selected: @values["timezone"])}
            prompt={gettext("— not set —")}
            errors={error_for(@errors, "timezone")}
          />
        </.form_section>

        <.form_section title={gettext("Limits and the log")} icon="hero-shield-check">
          <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <.input
              wrap_label
              id="sms-limit-user"
              type="number"
              min={bound_min(:limit_user_day)}
              max={bound_max(:limit_user_day)}
              inputmode="numeric"
              name="settings[limit_user_day]"
              label={gettext("Limit per number per day")}
              value={@values["limit_user_day"]}
              errors={error_for(@errors, "limit_user_day")}
            />
            <.input
              wrap_label
              id="sms-limit-global"
              type="number"
              min={bound_min(:limit_global_day)}
              max={bound_max(:limit_global_day)}
              inputmode="numeric"
              name="settings[limit_global_day]"
              label={gettext("Limit for the site per day")}
              value={@values["limit_global_day"]}
              errors={error_for(@errors, "limit_global_day")}
            />
            <.input
              wrap_label
              id="sms-retention"
              type="number"
              min={bound_min(:retention_days)}
              max={bound_max(:retention_days)}
              inputmode="numeric"
              name="settings[retention_days]"
              label={gettext("Keep the log, days")}
              value={@values["retention_days"]}
              hint={gettext("0 keeps it for ever.")}
              errors={error_for(@errors, "retention_days")}
            />
            <.input
              wrap_label
              id="sms-threshold"
              type="number"
              min={bound_min(:summary_threshold)}
              max={bound_max(:summary_threshold)}
              inputmode="numeric"
              name="settings[summary_threshold]"
              label={gettext("Summary from how many held SMS")}
              hint={gettext("A person with this many held SMS or more gets one summary instead.")}
              value={@values["summary_threshold"]}
              errors={error_for(@errors, "summary_threshold")}
            />
          </div>
          <.banner :if={retention_zero?(@values)} id="sms-retention-warning">
            {gettext(
              "The log is kept for ever: the numbers and texts of every message stay in the database. Set a number of days unless that is needed."
            )}
          </.banner>
        </.form_section>

        <div class="flex flex-wrap items-center gap-3">
          <button type="submit" id="sms-save" class="btn btn-primary min-h-10" phx-disable-with={gettext("Saving…")}>
            {gettext("Save settings")}
          </button>
          <.link navigate={@log_path} id="sms-log-link" class="btn btn-ghost min-h-10">
            {gettext("Open the log")}
          </.link>
        </div>
      </.form>

      <.form for={%{}} as={:watchers} id="sms-watchers-form" phx-submit="save_watchers">
        <.form_section title={gettext("Who is told when SMS stop going out")} icon="hero-bell-alert">
          <p :if={@watchers == []} id="sms-watchers-none" class="text-sm text-base-content/70">
            {gettext("Nobody chosen: every Owner is told")}
          </p>
          <p :if={@watchers_inactive?} id="sms-watchers-inactive" class="text-sm text-base-content/70">
            {gettext("Everyone chosen is deactivated: every Owner is told")}
          </p>
          <input type="hidden" name="watchers[uuids][]" value="" />
          <div class="flex flex-col" role="group" aria-label={gettext("Who is told when SMS stop going out")}>
            <.checkbox
              :for={user <- @watcher_candidates}
              id={"sms-watcher-#{user.uuid}"}
              name="watchers[uuids][]"
              value={user.uuid}
              unchecked_value={nil}
              checked={user.uuid in @watchers}
              label={user.email}
              wrapper_class="min-h-10 break-all"
            />
          </div>
          <div>
            <button type="submit" id="sms-watchers-save" class="btn btn-primary min-h-10" phx-disable-with={gettext("Saving…")}>
              {gettext("Save")}
            </button>
          </div>
        </.form_section>
      </.form>

      <.form_section title={gettext("Send a test SMS")} icon="hero-paper-airplane">
        <.form for={%{}} as={:test} id="sms-test-form" phx-submit="test_send" class="flex flex-col gap-3">
          <p class="text-sm text-base-content/70">
            {gettext("The test follows the mode and the limits like any other message.")}
          </p>
          <div class="flex flex-col gap-2 sm:flex-row sm:items-end">
            <div class="min-w-0 flex-1">
              <.input
                wrap_label
                id="sms-test-number"
                type="tel"
                name="test[number]"
                label={gettext("Number")}
                value=""
                placeholder="+372 5555 1234"
                autocomplete="off"
              />
            </div>
            <button type="submit" id="sms-test-send" class="btn btn-primary min-h-10" phx-disable-with={gettext("Sending…")}>
              {gettext("Send test SMS")}
            </button>
          </div>
          <p :if={@test_error} id="sms-test-error" role="alert" class="text-sm text-error">{@test_error}</p>
          <p :if={@test_result} id="sms-test-result" class="flex items-center gap-2 text-sm">
            <span>{gettext("The message is")}</span>
            <.status_badge status={@test_result.status} />
          </p>
          <.trial_note
            :if={@test_result && @test_result.trial_template}
            id="sms-test-trial"
            template={@test_result.trial_template}
            accepted?={@test_result.accepted?}
          />
          <p
            :if={@test_result && @test_result.error_code}
            id="sms-test-reason"
            class="text-sm text-base-content/70"
          >
            {error_label(@test_result.error_code)}
          </p>
        </.form>
      </.form_section>

      <.modal id="sms-live-confirm" show={@pending != nil} on_close="cancel_live" close_guard={nil}>
        <:title>
          <.icon name="hero-exclamation-triangle" class="size-5 text-warning" />
          {gettext("Start sending real SMS?")}
        </:title>
        <p>
          {gettext(
            "In the live mode every message is sent to its number and the provider charges for each. Make sure the connection and the limits are right."
          )}
        </p>
        <:actions>
          <button type="button" id="sms-live-confirm-no" class="btn btn-ghost min-h-10" phx-click="cancel_live">
            {gettext("Cancel")}
          </button>
          <button
            type="button"
            id="sms-live-confirm-yes"
            class="btn btn-warning min-h-10"
            phx-click="confirm_live"
            phx-disable-with={gettext("Saving…")}
          >
            {gettext("Save and go live")}
          </button>
        </:actions>
      </.modal>
    </div>
    """
  end
end
