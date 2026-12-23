defmodule PhoenixKitSms.Web.LogLive do
  @moduledoc """
  The SMS log (`/admin/sms`): every message the module wrote, newest first, with
  filters (status, source, period, number, the recipient's e-mail), the details
  of a row with the timeline of the provider's reports, and live status changes
  (`PhoenixKitSms.Messages.topic/0`).

  The list is a stream, one page at a time. A row is one responsive element: a
  grid row on a wide screen, a card on a narrow one — a stream renders each item
  once, so there is no table-and-cards pair.

  Needs the `sms` permission: checked on mount, on every event and before every
  live update is rendered (`PhoenixKitSms.Web.Access`), so a person whose right
  was taken away stops seeing new messages and is sent away. Status, source, period and page are in the
  address (a page can be shared); the number and the e-mail are not — they would
  reach the request log — and live in the page only.

  `log: false`: LiveView would log every event with its parameters, the numbers
  among them.
  """

  use Phoenix.LiveView, log: false
  use Gettext, backend: PhoenixKitSms.Gettext

  import PhoenixKitSms.Web.Components
  import PhoenixKitWeb.Components.Core.EmptyState, only: [empty_state: 1]
  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]
  import PhoenixKitWeb.Components.Core.Pagination, only: [pagination_controls: 1]

  alias PhoenixKit.PubSub.Manager, as: PubSub
  alias PhoenixKit.Users.Auth
  alias PhoenixKitSms.{Config, Messages, Paths}
  alias PhoenixKitSms.Schemas.Message
  alias PhoenixKitSms.Web.Access

  @per_page 25
  @cut 100
  @periods %{"24h" => 86_400, "7d" => 7 * 86_400, "30d" => 30 * 86_400}
  @no_user "00000000-0000-0000-0000-000000000000"
  @max_search 64
  @max_page 100_000

  @impl true
  def mount(_params, session, socket) do
    socket = Access.assign_session(socket, session)

    if Access.allowed?(socket) do
      if connected?(socket), do: PubSub.subscribe(Messages.topic())

      {:ok,
       socket
       |> assign(
         page_title: gettext("SMS"),
         page_subtitle: gettext("Every text message the site sent or logged"),
         mode: Config.mode(),
         zone: zone(),
         # The permission was just checked: the first `handle_params` need not ask again.
         access_fresh?: true,
         settings_path: Paths.settings(),
         base_path: Paths.log(),
         filters: %{status: "", source: "", period: "", page: 1},
         number: "",
         user: "",
         total: 0,
         total_pages: 1,
         shown: MapSet.new(),
         open: %{},
         reload_pending?: false
       )
       |> stream_configure(:messages, dom_id: &"sms-message-#{&1.uuid}")
       |> stream(:messages, [])}
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("You do not have access to the SMS log."))
       |> push_navigate(to: Paths.admin_home())}
    end
  end

  @impl true
  def handle_params(params, uri, socket) do
    if allowed_now?(socket) do
      # The page patches to its own path: the same page is mounted under each
      # language (`/en/admin/sms`), and a patch cannot cross from one to another.
      {:noreply,
       socket
       |> assign(filters: parse(params), base_path: URI.parse(uri).path, access_fresh?: false)
       |> assign_settings()
       |> load()}
    else
      {:noreply, revoked(socket)}
    end
  end

  # Mount has just asked; every later patch asks again.
  defp allowed_now?(%{assigns: %{access_fresh?: true}}), do: true
  defp allowed_now?(socket), do: Access.allowed?(socket)

  # What the page shows of the settings, read again whenever the list is.
  defp assign_settings(socket), do: assign(socket, mode: Config.mode(), zone: zone())

  @impl true
  def handle_event("filter", %{"filters" => filters}, socket) when is_map(filters) do
    if Access.allowed?(socket) do
      query = filters |> Map.take(~w(status source period)) |> parse() |> query(1)

      {:noreply,
       socket
       |> assign(number: search(filters["number"]), user: search(filters["user"]))
       |> push_patch(to: path(socket, query))}
    else
      {:noreply, denied(socket)}
    end
  end

  def handle_event("toggle", %{"uuid" => uuid}, socket) when is_binary(uuid) do
    cond do
      not Access.allowed?(socket) -> {:noreply, denied(socket)}
      Map.has_key?(socket.assigns.open, uuid) -> {:noreply, close(socket, uuid)}
      true -> {:noreply, open(socket, uuid)}
    end
  end

  def handle_event("clear", _params, socket) do
    if Access.allowed?(socket),
      do: {:noreply, socket |> assign(number: "", user: "") |> push_patch(to: path(socket, %{}))},
      else: {:noreply, denied(socket)}
  end

  # A crafted event without the fields the page sends, or one nobody sends.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:sms_status, uuid, _status}, socket) when is_binary(uuid) do
    cond do
      # Something is pushed to the page: the person may still see it.
      socket.assigns.filters.status == "" and socket.assigns.number == "" and
          MapSet.member?(socket.assigns.shown, uuid) ->
        with_access(socket, fn socket -> refresh_row(socket, uuid) end)

      # Nothing is pushed until the reload runs, and that one checks.
      socket.assigns.reload_pending? ->
        {:noreply, socket}

      true ->
        {:noreply, schedule_reload(socket)}
    end
  end

  def handle_info(:reload, socket) do
    with_access(socket, fn socket ->
      socket |> assign(reload_pending?: false) |> assign_settings() |> load()
    end)
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # Numbers and texts go to the page only while the person may see them.
  defp with_access(socket, fun) do
    if Access.allowed?(socket),
      do: {:noreply, fun.(socket)},
      else: {:noreply, revoked(socket)}
  end

  # Gone from the topic too, or the page would be asked about every event until
  # the browser actually leaves.
  defp revoked(socket) do
    PubSub.unsubscribe(Messages.topic())

    socket
    |> put_flash(:error, gettext("You do not have access to the SMS log."))
    |> push_navigate(to: Paths.admin_home())
  end

  defp denied(socket),
    do: put_flash(socket, :error, gettext("You do not have access to the SMS log."))

  # One reload however many status changes arrive before it runs. It waits a
  # moment (`:log_reload_after_ms`, a second by default): a notification to many
  # people moves each of their rows three or four times, and a reload per move
  # would be a permission check and a count and a page query for each, on every
  # open log page.
  defp schedule_reload(socket) do
    case Application.get_env(:phoenix_kit_sms, :log_reload_after_ms, 1_000) do
      0 -> send(self(), :reload)
      after_ms -> Process.send_after(self(), :reload, after_ms)
    end

    assign(socket, reload_pending?: true)
  end

  # ── the list ──────────────────────────────────────────────────────────

  defp load(socket) do
    %{filters: filters, number: number, user: user} = socket.assigns

    result = list(filters, number, user, filters.page)

    # A page past the end (an old address) shows the last one.
    result =
      if filters.page > result.total_pages,
        do: list(filters, number, user, result.total_pages),
        else: result

    shown = MapSet.new(result.entries, & &1.uuid)

    socket
    |> stream(:messages, result.entries, reset: true)
    |> assign(
      filters: %{filters | page: result.page},
      total: result.total,
      total_pages: result.total_pages,
      shown: shown,
      open: refreshed_details(result.entries, socket.assigns.open)
    )
  end

  # A filtered reload may keep a row open even as new provider events arrive.
  defp refreshed_details(entries, open) do
    for message <- entries, Map.has_key?(open, message.uuid), into: %{} do
      {message.uuid, open_data(message)}
    end
  end

  defp list(filters, number, user, page) do
    Messages.list(%{
      "status" => filters.status,
      "source" => filters.source,
      "from" => period_start(filters.period),
      "number" => number,
      "user_uuid" => user_uuid(user),
      "page" => page,
      "per_page" => @per_page
    })
  end

  defp period_start(period) do
    case @periods do
      %{^period => seconds} -> DateTime.add(DateTime.utc_now(), -seconds, :second)
      _ -> nil
    end
  end

  # The recipient's e-mail → their uuid; an e-mail nobody has matches nothing.
  defp user_uuid(""), do: nil

  defp user_uuid(email) do
    case Auth.get_user_by_email(String.downcase(email)) do
      %{uuid: uuid} -> uuid
      _ -> @no_user
    end
  end

  defp refresh_row(socket, uuid) do
    case Messages.get(uuid) do
      %Message{} = message ->
        socket
        |> update(:open, &reopen(&1, message))
        |> stream_insert(:messages, message)

      nil ->
        socket
    end
  end

  # An open row keeps its details, with the events as they are now.
  defp reopen(open, %Message{uuid: uuid} = message) do
    if Map.has_key?(open, uuid), do: Map.put(open, uuid, open_data(message)), else: open
  end

  # ── details ───────────────────────────────────────────────────────────

  defp open(socket, uuid) do
    with true <- MapSet.member?(socket.assigns.shown, uuid),
         %Message{} = message <- Messages.get(uuid) do
      socket
      |> update(:open, &Map.put(&1, uuid, open_data(message)))
      |> stream_insert(:messages, message)
    else
      _ -> socket
    end
  end

  defp close(socket, uuid) do
    socket = update(socket, :open, &Map.delete(&1, uuid))

    case Messages.get(uuid) do
      %Message{} = message -> stream_insert(socket, :messages, message)
      nil -> socket
    end
  end

  defp open_data(%Message{} = message) do
    %{events: Messages.events(message), recipient: recipient(message.user_uuid)}
  end

  defp recipient(nil), do: nil

  defp recipient(uuid) do
    case Auth.get_user(uuid) do
      %{email: email} -> email
      _ -> nil
    end
  end

  # ── the address ───────────────────────────────────────────────────────

  defp parse(params) do
    %{
      status: pick(params["status"], Message.statuses()),
      source: pick(params["source"], Message.sources()),
      period: pick(params["period"], Map.keys(@periods)),
      page: page(params["page"])
    }
  end

  defp pick(value, allowed), do: if(value in allowed, do: value, else: "")

  defp page(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> min(n, @max_page)
      _ -> 1
    end
  end

  defp page(_value), do: 1

  defp search(value) when is_binary(value),
    do: value |> String.trim() |> String.slice(0, @max_search)

  defp search(_value), do: ""

  defp query(filters, page) do
    for {key, value} <- [
          status: filters.status,
          source: filters.source,
          period: filters.period,
          page: if(page > 1, do: page)
        ],
        value not in [nil, ""],
        into: %{},
        do: {key, value}
  end

  defp path(%{assigns: assigns}, query), do: path(assigns.base_path, query)
  defp path(base, query) when query == %{}, do: base
  defp path(base, query), do: base <> "?" <> URI.encode_query(query)

  # The address of page `n` under the filters now in force.
  defp page_url(base_path, filters), do: fn page -> path(base_path, query(filters, page)) end

  defp filtered?(%{status: status, source: source, period: period}, number, user),
    do: Enum.any?([status, source, period, number, user], &(&1 != ""))

  defp status_options do
    [{gettext("Any status"), ""} | Enum.map(Message.statuses(), &{status_label(&1), &1})]
  end

  defp source_options do
    [{gettext("Any source"), ""} | Enum.map(Message.sources(), &{source_label(&1), &1})]
  end

  defp period_options do
    [
      {gettext("Any time"), ""},
      {gettext("Last 24 hours"), "24h"},
      {gettext("Last 7 days"), "7d"},
      {gettext("Last 30 days"), "30d"}
    ]
  end

  defp parts(%Message{segments: n}) when is_integer(n), do: n
  defp parts(_message), do: nil

  # Tags that start with an underscore are the module's own bookkeeping.
  defp public_tags(%Message{tags: tags}) when is_map(tags) do
    tags
    |> Enum.reject(fn {key, _value} -> String.starts_with?(to_string(key), "_") end)
    |> Enum.sort()
    |> Enum.map(fn {key, value} -> {to_string(key), tag_value(value)} end)
  end

  defp public_tags(_message), do: []

  defp tag_value(value) when is_binary(value), do: String.slice(value, 0, 200)

  defp tag_value(value) do
    value |> JSON.encode!() |> String.slice(0, 200)
  rescue
    _error in [ErlangError, Protocol.UndefinedError] -> ""
  end

  # ── render ────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns, :filtered?, filtered?(assigns.filters, assigns.number, assigns.user))

    ~H"""
    <div class="flex w-full max-w-6xl flex-col gap-4 px-4 py-6">
      <.mode_banner mode={@mode} settings_path={@settings_path} />

      <.form
        for={%{}}
        as={:filters}
        id="sms-filters"
        phx-change="filter"
        phx-submit="filter"
        class="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-5"
      >
        <select id="sms-filter-status" name="filters[status]" aria-label={gettext("Status")} class="select w-full">
          <option :for={{label, value} <- status_options()} value={value} selected={value == @filters.status}>
            {label}
          </option>
        </select>
        <select id="sms-filter-source" name="filters[source]" aria-label={gettext("Source")} class="select w-full">
          <option :for={{label, value} <- source_options()} value={value} selected={value == @filters.source}>
            {label}
          </option>
        </select>
        <select id="sms-filter-period" name="filters[period]" aria-label={gettext("Period")} class="select w-full">
          <option :for={{label, value} <- period_options()} value={value} selected={value == @filters.period}>
            {label}
          </option>
        </select>
        <input
          type="search"
          id="sms-filter-number"
          name="filters[number]"
          value={@number}
          maxlength="64"
          autocomplete="off"
          phx-debounce="400"
          placeholder={gettext("Number")}
          aria-label={gettext("Number")}
          class="input w-full"
        />
        <input
          type="search"
          id="sms-filter-email"
          name="filters[user]"
          value={@user}
          maxlength="64"
          autocomplete="off"
          phx-debounce="400"
          placeholder={gettext("Recipient's e-mail")}
          aria-label={gettext("Recipient's e-mail")}
          class="input w-full"
        />
      </.form>

      <div id="sms-log" class="card bg-base-100 shadow-sm">
        <div
          :if={@total > 0}
          class="hidden gap-x-3 border-b border-base-200 px-4 py-2 text-xs font-semibold uppercase text-base-content/60 xl:grid xl:grid-cols-[7rem_10rem_minmax(0,1fr)_12rem_4rem_8rem]"
        >
          <span>{gettext("Time")}</span>
          <span>{gettext("Number")}</span>
          <span>{gettext("Text")}</span>
          <span>{gettext("Status")}</span>
          <span>{gettext("Parts")}</span>
          <span>{gettext("Source")}</span>
        </div>

        <div id="sms-messages" phx-update="stream" class="divide-y divide-base-200">
          <div :for={{id, message} <- @streams.messages} id={id} data-role="message">
            <.row message={message} open={Map.get(@open, message.uuid)} zone={@zone} />
          </div>
        </div>

        <div :if={@total == 0} id="sms-empty" class="p-6">
          <.empty_state
            icon="hero-chat-bubble-left-ellipsis"
            title={if(@filtered?, do: gettext("Nothing matches these filters"), else: gettext("No messages yet"))}
            description={
              if @filtered?,
                do: nil,
                else: gettext("Text messages the site sends or logs will appear here.")
            }
          >
            <:cta :if={@filtered?}>
              <button id="sms-clear-filters" type="button" phx-click="clear" class="btn btn-sm min-h-10">
                {gettext("Clear filters")}
              </button>
            </:cta>
          </.empty_state>
        </div>
      </div>

      <div :if={@total_pages > 1} id="sms-pagination" class="flex justify-center">
        <.pagination_controls
          page={@filters.page}
          total_pages={@total_pages}
          build_url={page_url(@base_path, @filters)}
        />
      </div>
    </div>
    """
  end

  attr(:message, :map, required: true)
  attr(:open, :map, default: nil)
  attr(:zone, :string, default: nil)

  defp row(assigns) do
    ~H"""
    <div class="px-4 py-1">
      <button
        type="button"
        id={"sms-toggle-#{@message.uuid}"}
        phx-click="toggle"
        phx-value-uuid={@message.uuid}
        aria-expanded={to_string(@open != nil)}
        class="grid min-h-12 w-full grid-cols-[1fr_auto] items-center gap-x-3 gap-y-1 py-2 text-left xl:grid-cols-[7rem_10rem_minmax(0,1fr)_12rem_4rem_8rem] xl:gap-y-0"
      >
        <span class="text-xs text-base-content/60 xl:order-1 xl:text-sm">
          {time(@message.inserted_at, :short, @zone)}
        </span>
        <span class="justify-self-end xl:order-4 xl:justify-self-start">
          <.status_badge status={@message.status} />
        </span>
        <span class="col-span-2 font-mono text-sm xl:order-2 xl:col-span-1">{@message.to}</span>
        <span class="col-span-2 line-clamp-2 min-w-0 break-words text-sm xl:order-3 xl:col-span-1 xl:line-clamp-1">
          {cut(@message.body)}
        </span>
        <span class="col-span-2 flex gap-2 text-xs text-base-content/60 xl:contents xl:text-sm">
          <span class="xl:order-5">{parts_label(@message)}</span>
          <span class="xl:order-6">{source_label(@message.source)}</span>
        </span>
      </button>

      <div :if={@open} id={"sms-details-#{@message.uuid}"} class="mb-3 rounded-box bg-base-200/50 p-4 text-sm">
        <.details message={@message} open={@open} zone={@zone} />
      </div>
    </div>
    """
  end

  # The list shows the start of the text; the whole is in the details.
  defp cut(body) when is_binary(body) do
    if String.length(body) > @cut, do: String.slice(body, 0, @cut) <> "…", else: body
  end

  defp cut(_body), do: ""

  defp parts_label(message) do
    case parts(message) do
      nil -> "—"
      n -> gettext("%{count} SMS", count: n)
    end
  end

  attr(:message, :map, required: true)
  attr(:open, :map, required: true)
  attr(:zone, :string, default: nil)

  defp details(assigns) do
    # The module's own note is not one of the provider's reports.
    {trial, reports} =
      Enum.split_with(assigns.open.events, &(&1.event_type == "trial_template"))

    assigns =
      assign(assigns,
        tags: public_tags(assigns.message),
        trial_template: Messages.trial_template(trial),
        reports: reports
      )

    ~H"""
    <div class="flex flex-col gap-4">
      <p class="whitespace-pre-wrap break-words" data-role="text">{@message.body}</p>

      <.trial_note
        :if={@trial_template}
        template={@trial_template}
        accepted?={is_binary(@message.provider_message_id)}
      />

      <dl class="grid grid-cols-1 gap-x-6 gap-y-1 sm:grid-cols-2">
        <.fact label={gettext("Recipient")} value={@open.recipient} />
        <.fact label={gettext("Sender")} value={@message.sender} />
        <.fact label={gettext("Created")} value={time(@message.inserted_at, :long, @zone)} />
        <.fact label={gettext("Sent")} value={@message.sent_at && time(@message.sent_at, :long, @zone)} />
        <.fact label={gettext("Delivered")} value={@message.delivered_at && time(@message.delivered_at, :long, @zone)} />
        <.fact label={gettext("Held until")} value={@message.hold_until && time(@message.hold_until, :long, @zone)} />
        <.fact label={gettext("Mode when written")} value={@message.mode && mode_label(@message.mode)} />
        <.fact label={gettext("Attempts")} value={@message.attempts > 0 && to_string(@message.attempts)} />
        <.fact label={gettext("Type")} value={@message.type_key} />
        <.fact label={gettext("Provider's id")} value={@message.provider_message_id} />
        <.fact :if={@message.price} label={gettext("Price")} value={"#{@message.price} #{@message.price_unit}"} />
      </dl>

      <p :if={@message.error_code} data-role="error" class="text-error">
        {error_label(@message.error_code)}
        <span class="text-xs text-base-content/60">({@message.error_code})</span>
      </p>

      <div :if={@tags != []} id={"sms-tags-#{@message.uuid}"}>
        <h3 class="mb-1 text-xs font-semibold uppercase text-base-content/60">{gettext("Tags")}</h3>
        <ul class="flex flex-wrap gap-2">
          <li :for={{key, value} <- @tags} class="badge badge-ghost max-w-full gap-1">
            <span class="font-medium">{key}</span>
            <span class="truncate">{value}</span>
          </li>
        </ul>
      </div>

      <div id={"sms-events-#{@message.uuid}"}>
        <h3 class="mb-1 text-xs font-semibold uppercase text-base-content/60">
          {gettext("Provider's reports")}
        </h3>
        <p :if={@reports == []} data-role="no-events" class="text-base-content/60">
          {gettext("No reports from the provider yet.")}
        </p>
        <ol :if={@reports != []} class="flex flex-col gap-1">
          <li
            :for={event <- @reports}
            id={"sms-event-#{event.uuid}"}
            data-role="event"
            class="flex flex-wrap items-center gap-x-3 gap-y-1"
          >
            <.icon name="hero-clock" class="size-4 text-base-content/50" />
            <span class="text-base-content/60">{time(event.occurred_at, :long, @zone)}</span>
            <span :if={event.provider_status} class="font-medium">{status_label(event_status(event))}</span>
            <span :if={event.error_code} class="text-error">{error_label(event.error_code)}</span>
          </li>
        </ol>
      </div>
    </div>
    """
  end

  # The status a report carries (`status_label/1` names the module's own ones).
  defp event_status(%{provider_status: status}), do: status

  defp mode_label("log_only"), do: gettext("Log only")
  defp mode_label("allowlist"), do: gettext("Allowed numbers only")
  defp mode_label("live"), do: gettext("Live")
  defp mode_label(other), do: other

  attr(:label, :string, required: true)
  attr(:value, :any, default: nil)

  defp fact(%{value: value} = assigns) when value in [nil, "", false] do
    ~H""
  end

  defp fact(assigns) do
    ~H"""
    <div class="flex flex-wrap gap-x-2">
      <dt class="text-base-content/60">{@label}</dt>
      <dd class="min-w-0 break-words font-medium">{@value}</dd>
    </div>
    """
  end
end
