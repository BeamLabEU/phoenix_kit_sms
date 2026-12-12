defmodule PhoenixKitSms.Messages do
  @moduledoc """
  The message log: creating a row (with its job, in one step), moving its
  status, the events of a message, and reading it back.

  ## Status moves

  `transition/4` is one conditional `UPDATE … WHERE status IN (…)`, so the
  database row decides, never the struct the caller holds. A status moves only
  forward by rank (`PhoenixKitSms.Schemas.Message.rank/1`); an end state is
  never left, and the same status again is a no-op. Exactly two moves go
  backwards, and only the send step makes them: `sending` → `queued` (the
  provider provably did not take the message) and `queued` → `held` (the
  window closed before the retry). A move that did not happen is
  `{:noop, current_row}`.

  Callbacks go through `record_callback/4`: every callback is stored as an
  event, whether or not it moves the status.

  ## The window flag

  A row that obeys the working window carries the module's reserved tag
  `"_respect_window" => true` (`respect_window_tags/1`, read with
  `respect_window?/1`): the log has no column for it and the gate must know it
  again when a retry, a sweep or a release runs. Host tags cannot set or clear
  it.

  ## Broadcasts

  A status change is broadcast as `{:sms_status, message_uuid, status}` on the
  topic `"phoenix_kit_sms:status"` of core's own PubSub
  (`PhoenixKit.PubSub.Manager.subscribe/1` — not the host's PubSub server). `transition/4` broadcasts at once unless called
  with `broadcast: false` — a caller inside a transaction broadcasts after the
  commit (`broadcast_status/2`).
  """

  import Ecto.Query

  alias Ecto.Multi
  alias PhoenixKit.Activity
  alias PhoenixKit.Notifications.ChannelConfig
  alias PhoenixKit.PubSub.Manager, as: PubSub
  alias PhoenixKit.RepoHelper
  alias PhoenixKitSms.{Account, Alerts, Providers, UUID}
  alias PhoenixKitSms.Schemas.{Event, Message}
  alias PhoenixKitSms.Workers.{ReleaseWorker, SendWorker}

  require Logger

  @topic "phoenix_kit_sms:status"
  @window_tag "_respect_window"

  # What a status change may set besides the status itself.
  @settable ~w(to sender body encoding segments provider integration_uuid provider_message_id
               error_code error_message hold_until summary_uuid summary_count attempts price
               price_unit queued_at sent_at delivered_at failed_at)a

  # What a provider answer may fill without moving the status.
  @provider_fields ~w(provider integration_uuid sender provider_message_id segments sent_at
                      price price_unit)a

  # The callback parameters that are kept (everything else — the account, the
  # numbers, the API version — is dropped), each cut to a short length.
  # `ErrorMessage` is not kept: Twilio's text can name the number.
  @payload_keys ~w(MessageSid SmsSid MessageStatus SmsStatus ErrorCode RawDlrDoneDate)

  # An identical callback is stored again only while a message has fewer events.
  @event_cap 20

  # Held rows one person may have waiting (R7).
  @max_held 50

  @max_tag_keys 20
  @max_tags_bytes 4096

  @counted_statuses ~w(sending sent delivered undelivered)
  @day 86_400
  @default_per_page 50
  @max_per_page 200

  @doc "The PubSub topic of status changes."
  @spec topic() :: String.t()
  def topic, do: @topic

  # ── create ────────────────────────────────────────────────────────────

  @doc """
  Writes a log row — and, for a `queued` row, its `SendWorker` job — in one
  transaction (an `Ecto.Multi`). `attrs` is a trusted map with atom keys
  (`PhoenixKitSms.Schemas.Message.create_changeset/1`); the extra key
  `sync: true` writes the row without a job (the caller sends it itself).

  A `dedup_key` that is already taken returns `{:ok, existing_row}` and
  enqueues nothing. The insert is `ON CONFLICT DO NOTHING`, so a conflict never
  aborts a transaction the caller has open. When the taken key's row cannot be
  read back (it was deleted in between, or the caller's snapshot cannot see it)
  the answer is `{:error, :dedup_conflict}` — never a row that was not written.

  A row that ends `held` is announced to `after_hold/1`. The status is
  broadcast after the commit; when the caller has a transaction of its own open
  the broadcast is left out (subscribers would read an uncommitted row) and the
  caller sends it with `broadcast_status/2` once it has committed.
  """
  @spec create(map()) :: {:ok, Message.t()} | {:error, Ecto.Changeset.t() | :dedup_conflict}
  def create(attrs) when is_map(attrs) do
    sync? = Map.get(attrs, :sync, false) == true
    changeset = Message.create_changeset(attrs)

    multi =
      Multi.new()
      |> Multi.run(:guard, fn repo, _ -> guard(repo, Map.get(attrs, :guard)) end)
      |> Multi.run(:message, fn repo, _ -> insert(repo, cap_held(changeset)) end)
      |> Multi.run(:job, fn _repo, %{message: message} -> enqueue(message, sync?) end)

    repo = RepoHelper.repo()

    case repo.transaction(multi) do
      {:ok, %{message: {origin, message}}} ->
        announce(origin, message, repo.in_transaction?())
        {:ok, message}

      {:error, _step, %Ecto.Changeset{} = changeset, _} ->
        {:error, changeset}

      {:error, _step, reason, _} when is_atom(reason) ->
        {:error, reason}
    end
  end

  # A caller's check, run in the transaction that writes the row (the
  # verification budget is counted here, under locks). `:ok`, or `{:error, reason}`
  # with an atom reason, which `create/1` returns as it is.
  defp guard(_repo, nil), do: {:ok, nil}

  defp guard(_repo, fun) when is_function(fun, 0) do
    case fun.() do
      :ok -> {:ok, nil}
      {:error, reason} when is_atom(reason) -> {:error, reason}
    end
  end

  # At most @max_held held rows per person (R7): the next one is `blocked`
  # (`held_overflow`) when it is written. Counted under a lock per person, so
  # two deliveries at once cannot both take the last place.
  defp cap_held(changeset) do
    user = Ecto.Changeset.get_field(changeset, :user_uuid)

    if Ecto.Changeset.get_field(changeset, :status) == "held" and held_full?(user) do
      Ecto.Changeset.change(changeset,
        status: "blocked",
        error_code: "held_overflow",
        hold_until: nil
      )
    else
      changeset
    end
  end

  @doc "Checks the held cap under a per-user lock inside the transaction that holds the row."
  @spec held_full?(String.t() | nil) :: boolean()
  def held_full?(nil), do: false

  def held_full?(user) when is_binary(user) do
    repo = RepoHelper.repo()
    repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["pk_sms_held:" <> user])
    held = from(m in Message, where: m.user_uuid == ^user and m.status == "held")
    repo.aggregate(held, :count) >= @max_held
  end

  defp insert(repo, changeset) do
    case Ecto.Changeset.get_field(changeset, :dedup_key) do
      key when is_binary(key) and key != "" -> insert_once(repo, changeset, key)
      _ -> with {:ok, message} <- repo.insert(changeset), do: {:ok, {:created, message}}
    end
  end

  defp insert_once(repo, changeset, key) do
    case repo.insert(changeset, on_conflict: :nothing, conflict_target: :dedup_key) do
      {:ok, ours} ->
        case repo.one(from(m in Message, where: m.dedup_key == ^key)) do
          %Message{uuid: uuid} = row when uuid == ours.uuid -> {:ok, {:created, row}}
          %Message{} = existing -> {:ok, {:existing, existing}}
          nil -> {:error, :dedup_conflict}
        end

      {:error, _changeset} = error ->
        error
    end
  end

  defp enqueue({:created, %Message{status: "queued", uuid: uuid}}, false) do
    %{"message_uuid" => uuid} |> SendWorker.new() |> Oban.insert()
  end

  defp enqueue(_message, _sync?), do: {:ok, nil}

  defp announce(:created, %Message{status: status} = message, in_transaction?) do
    if status == "held", do: after_hold(message)
    unless in_transaction?, do: broadcast_status(message.uuid, status)
    :ok
  end

  defp announce(:existing, _message, _in_transaction?), do: :ok

  # ── the window flag ───────────────────────────────────────────────────

  @doc "Host tags with the module's reserved keys removed."
  @spec clean_tags(term()) :: map()
  def clean_tags(tags) when is_map(tags) do
    for {key, value} <- tags, to_string(key) != @window_tag, into: %{} do
      {to_string(key), value}
    end
  end

  def clean_tags(_tags), do: %{}

  @doc """
  Checks host tags: a map (or nothing) of at most #{@max_tag_keys} keys that encodes as
  JSON in at most #{@max_tags_bytes} bytes. Returns the cleaned map (string keys, the module's
  reserved keys removed) or `:error`; it never raises.
  """
  @spec validate_tags(term()) :: {:ok, map()} | :error
  def validate_tags(nil), do: {:ok, %{}}

  def validate_tags(tags) when is_map(tags) and not is_struct(tags) do
    clean = clean_tags(tags)

    with true <- map_size(clean) <= @max_tag_keys,
         {:ok, json} <- Jason.encode(clean),
         true <- byte_size(json) <= @max_tags_bytes,
         # JSONB cannot store NUL, even nested. Ignore escaped backslashes.
         false <- String.contains?(String.replace(json, "\\\\", ""), "\\u0000") do
      {:ok, clean}
    else
      _ -> :error
    end
  rescue
    # a key or value that is not JSON (a tuple, a pid, a struct without an encoder)
    _ -> :error
  end

  def validate_tags(_tags), do: :error

  @doc "Tags that mark a row as obeying the working window."
  @spec respect_window_tags(term()) :: map()
  def respect_window_tags(tags), do: tags |> clean_tags() |> Map.put(@window_tag, true)

  @doc "Whether a row (or the attributes of a new one) obeys the working window."
  @spec respect_window?(map()) :: boolean()
  def respect_window?(%{tags: %{@window_tag => true}}), do: true
  def respect_window?(%{respect_window: true}), do: true
  def respect_window?(_message), do: false

  # ── transitions ───────────────────────────────────────────────────────

  @doc """
  Moves a row to `status` when the rank rule allows it (see the moduledoc),
  setting the columns in `attrs` (only the module's own: never `status`,
  `uuid`, `user_uuid`, `source`, `dedup_key`; `to` only for the release of a
  held row, which goes to the person's number as it is then) and the time the status
  implies (`sent_at`, `delivered_at`, `failed_at`). A time already set is kept,
  except `queued_at` on that release.

  Returns `{:ok, row}` when it moved and `{:noop, row}` when it did not (the
  row is the database's current one, or the struct given when the row is gone).
  Options: `broadcast: false` leaves the broadcast to the caller; `from:` (a
  status or a list) narrows the move to rows still in that status — pass what
  the caller read, so a row that has moved on since (another sweeper run, a
  release) is not overwritten.
  """
  @spec transition(Message.t(), String.t(), map(), keyword()) ::
          {:ok, Message.t()} | {:noop, Message.t()}
  def transition(%Message{} = message, status, attrs \\ %{}, opts \\ []) do
    if status in Message.statuses(),
      do: move(message, status, attrs, opts),
      else: {:noop, message}
  end

  defp move(%Message{uuid: uuid} = message, status, attrs, opts) do
    # The number of a row is set once; only the release of a held row (the one
    # who asks says `from: "held"`) may point it at the person's current number.
    attrs = if opts[:from] == "held", do: attrs, else: Map.delete(attrs, :to)
    from_statuses = narrow(sources(status), opts[:from])
    query = from(m in Message, where: m.uuid == ^uuid and m.status in ^from_statuses, select: m)

    case RepoHelper.repo().update_all(query, set: set_for(status, attrs, opts[:from])) do
      {1, [moved]} ->
        if Keyword.get(opts, :broadcast, true), do: broadcast_status(uuid, status)
        {:ok, moved}

      _ ->
        {:noop, get(uuid) || message}
    end
  end

  defp narrow(sources, nil), do: sources
  defp narrow(sources, from), do: Enum.filter(sources, &(&1 in List.wrap(from)))

  # Statuses a row may move to `status` from.
  defp sources("queued"), do: ["held", "sending"]
  defp sources("held"), do: ["queued"]

  defp sources(status) do
    rank = Message.rank(status)

    Message.statuses()
    |> Enum.reject(&Message.final?/1)
    |> Enum.filter(&(Message.rank(&1) < rank))
  end

  defp set_for(status, attrs, from) do
    given = settable(attrs)

    implied =
      case status do
        "sent" -> [sent_at: now()]
        "delivered" -> [sent_at: now(), delivered_at: now()]
        "undelivered" -> [sent_at: now(), failed_at: now()]
        "failed" -> [failed_at: now()]
        _ -> []
      end

    implied
    |> Keyword.merge(given)
    |> Keyword.merge(status: status, updated_at: now())
    |> keep_first_stamp(kept_stamps(status, from))
  end

  # A status timestamp is set once: a later write (a stuck row settled by the
  # sweeper, the provider's answer after a callback) never replaces the first.
  # The release of a held row is the exception for `queued_at`: it queues the
  # message anew, and the send step counts the message's age from that.
  @stamps ~w(queued_at sent_at delivered_at failed_at)a

  defp kept_stamps("queued", "held"), do: @stamps -- [:queued_at]
  defp kept_stamps(_status, _from), do: @stamps

  defp keep_first_stamp(set, stamps \\ @stamps) do
    for {key, value} <- set do
      if key in stamps and not is_nil(value),
        do: {key, dynamic([m], coalesce(field(m, ^key), ^value))},
        else: {key, value}
    end
  end

  defp settable(attrs) do
    for {key, value} <- attrs, key in @settable, do: {key, value}
  end

  @doc """
  Fills what a provider answer carries (id, segments, send time, …) without
  touching the status, so a callback that outran the answer cannot lose them.
  Only the provider columns are accepted.
  """
  @spec update_fields(Message.t() | String.t(), map()) :: :ok
  def update_fields(%Message{uuid: uuid}, attrs), do: update_fields(uuid, attrs)

  def update_fields(uuid, attrs) when is_binary(uuid) do
    set = for {key, value} <- attrs, key in @provider_fields, not is_nil(value), do: {key, value}

    if set != [] do
      RepoHelper.repo().update_all(
        from(m in Message, where: m.uuid == ^uuid),
        set: [{:updated_at, now()} | keep_first_stamp(set)]
      )
    end

    :ok
  end

  @doc "Sets when a held row is to be released, leaving its status alone."
  @spec update_hold(Message.t(), DateTime.t()) :: Message.t()
  def update_hold(%Message{uuid: uuid} = message, %DateTime{} = until) do
    RepoHelper.repo().update_all(
      from(m in Message, where: m.uuid == ^uuid and m.status == "held"),
      set: [hold_until: until, updated_at: now()]
    )

    %{message | hold_until: until}
  end

  # ── events and callbacks ──────────────────────────────────────────────

  @doc "Stores an event for a message (`event_type` is required)."
  @spec record_event(Message.t() | String.t(), map()) ::
          {:ok, Event.t()} | {:error, Ecto.Changeset.t()}
  def record_event(%Message{uuid: uuid}, attrs), do: record_event(uuid, attrs)

  def record_event(uuid, attrs) when is_binary(uuid) do
    %Event{message_uuid: uuid}
    |> Event.changeset(attrs)
    |> RepoHelper.repo().insert()
  end

  @doc """
  The Twilio trial template that went instead of the row's text, read from its
  events (`event_type` `"trial_template"`); `nil` when none did.
  """
  @spec trial_template([Event.t()]) :: String.t() | nil
  def trial_template(events) do
    Enum.find_value(events, fn
      %Event{event_type: "trial_template", payload: %{"template" => name}} -> name
      _other -> nil
    end)
  end

  @doc "The events of a message, oldest first."
  @spec events(Message.t() | String.t()) :: [Event.t()]
  def events(%Message{uuid: uuid}), do: events(uuid)

  def events(uuid) when is_binary(uuid) do
    RepoHelper.repo().all(
      from(e in Event,
        where: e.message_uuid == ^uuid,
        order_by: [asc: e.occurred_at, asc: e.uuid]
      )
    )
  end

  @doc """
  Records a provider's status callback for `message`: the event (with the
  whitelisted payload) always, the status when the rank rule allows it.
  `parsed` is what the provider's `parse_callback/1` returned. Options:
  `provider:` fills the row's provider when it has none yet.
  """
  @spec record_callback(Message.t(), map(), map(), keyword()) ::
          {:ok, Message.t()} | {:noop, Message.t()} | {:error, term()}
  def record_callback(%Message{} = message, parsed, params, opts \\ []) do
    repo = RepoHelper.repo()

    result =
      repo.transaction(fn ->
        store_event(repo, message, event_attrs(parsed, params))
        fill_provider_id(message, parsed, opts[:provider])
        attrs = if parsed.error_code, do: %{error_code: parsed.error_code}, else: %{}
        transition(message, parsed.status, attrs, broadcast: false)
      end)

    case result do
      {:ok, {:ok, moved}} ->
        broadcast_status(moved.uuid, moved.status)
        {:ok, moved}

      {:ok, {:noop, current}} ->
        {:noop, current}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp store_event(repo, message, attrs) do
    with false <- replay?(repo, message, attrs),
         {:error, reason} <- record_event(message, attrs) do
      repo.rollback({:event, reason})
    else
      _stored_or_replay -> :ok
    end
  end

  # A message that already holds @event_cap events does not store one more that
  # is the same as one it has: a replayed callback cannot grow the table.
  defp replay?(repo, %Message{uuid: uuid}, attrs) do
    events = from(e in Event, where: e.message_uuid == ^uuid)

    repo.aggregate(events, :count) >= @event_cap and
      repo.exists?(same_event(events, attrs.provider_status, attrs.error_code))
  end

  defp same_event(events, status, nil),
    do: from(e in events, where: e.provider_status == ^status and is_nil(e.error_code))

  defp same_event(events, status, code),
    do: from(e in events, where: e.provider_status == ^status and e.error_code == ^code)

  defp event_attrs(parsed, params) do
    %{
      event_type: "callback",
      provider_status: parsed[:provider_status] || parsed.status,
      error_code: parsed.error_code,
      payload: callback_payload(params)
    }
  end

  defp fill_provider_id(%Message{provider_message_id: nil, uuid: uuid}, parsed, provider) do
    set =
      [provider_message_id: parsed.provider_message_id, updated_at: now()] ++
        if(provider, do: [provider: provider], else: [])

    RepoHelper.repo().update_all(
      from(m in Message, where: m.uuid == ^uuid and is_nil(m.provider_message_id)),
      set: set
    )
  end

  defp fill_provider_id(_message, _parsed, _provider), do: :ok

  defp callback_payload(params) when is_map(params) do
    for {key, value} <- params, key in @payload_keys, is_binary(value), into: %{} do
      {key, String.slice(value, 0, 200)}
    end
  end

  defp callback_payload(_params), do: %{}

  # ── hooks ─────────────────────────────────────────────────────────────

  @doc """
  Called after a row was written as `held`, and again by the sweeper for a
  held row whose time has come: makes sure a release is scheduled for the row's
  user (`PhoenixKitSms.Workers.ReleaseWorker`, one job per user, at the
  earliest release time they have). A row without a user or without a release
  time is not this worker's business (R25). Never raises: when the job cannot
  be written the sweeper calls again.
  """
  @spec after_hold(Message.t()) :: :ok
  def after_hold(%Message{user_uuid: user, status: "held"}) when is_binary(user) do
    ReleaseWorker.schedule(user)
  end

  def after_hold(%Message{}), do: :ok

  @doc "Handles a new delivery failure from either the send response or a callback."
  @spec on_delivery_failure(Message.t(), module()) :: :ok
  def on_delivery_failure(%Message{status: status, error_code: code} = row, module)
      when status in ~w(failed undelivered) do
    if function_exported?(module, :failure_kind, 1) do
      case module.failure_kind(code) do
        :number -> on_number_failure(row)
        :account -> Alerts.notice("account_failure")
        _ -> :ok
      end
    end

    :ok
  end

  def on_delivery_failure(_row, _module), do: :ok

  @doc """
  Called when a message failed for a reason that belongs to its number (the
  send answer or a status callback). Writes one activity entry — the message
  uuid and the error code, never the number or the text.

  When the message was meant for a person and its number is still that
  person's current confirmed number, their SMS channel is switched off with a
  readable reason (R14, R28): the check and the write are one step
  (`PhoenixKit.Notifications.ChannelConfig.update/3`, under the row's lock), so
  a number replaced meanwhile is not switched off for the old one's failure. An
  error code the provider does not call a number-level one switches nothing.
  """
  @spec on_number_failure(Message.t()) :: :ok
  def on_number_failure(%Message{} = message) do
    # One entry, and only when this call really switched a channel off: a refused
    # number that is nobody's confirmed one changes nothing and writes nothing.
    if number_level?(message) and switch_off(message) do
      Activity.log("sms", "sms.number_failure",
        resource_type: "sms_message",
        resource_uuid: message.uuid,
        metadata: %{
          "error_code" => message.error_code,
          "source" => message.source,
          "channel_off" => true
        }
      )
    end

    :ok
  end

  defp number_level?(%Message{provider: provider, error_code: code}) do
    case Providers.module(provider) do
      nil ->
        false

      module ->
        Code.ensure_loaded?(module) and function_exported?(module, :failure_kind, 1) and
          module.failure_kind(code) == :number
    end
  end

  # Whether this call switched the channel off. The cheap look first (a number
  # that is not the current one writes nothing), then the decision again under
  # the row's lock, where it counts.
  defp switch_off(%Message{user_uuid: user_uuid, to: number}) when is_binary(user_uuid) do
    with %{} = user <- Account.load(user_uuid),
         true <- needs_disabling?(Account.config(user), number) do
      mark = make_ref()

      case ChannelConfig.update(user, Account.channel_key(), &disable(&1, number, mark)) do
        {:ok, _user} -> Process.delete(mark) == true
        _error -> false
      end
    else
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp switch_off(_message), do: false

  defp needs_disabling?(config, number) do
    config["phone"] == number and config["phone_verified_at"] not in [nil, ""] and
      ChannelConfig.enabled?(config)
  end

  defp disable(config, number, mark) do
    if needs_disabling?(config, number) do
      Process.put(mark, true)

      config
      |> Map.put("enabled", false)
      |> Map.put("status", "disabled")
      |> Map.put("disabled_reason", Account.number_failure_reason())
    else
      config
    end
  end

  # ── reading ───────────────────────────────────────────────────────────

  @doc "A row by its uuid; `nil` for an unknown one and for anything that is not a uuid."
  @spec get(term()) :: Message.t() | nil
  def get(uuid) do
    case UUID.normalize(uuid) do
      {:ok, uuid} -> RepoHelper.repo().get(Message, uuid)
      :error -> nil
    end
  end

  @doc """
  The log, newest first. `params` (atom or string keys; blank values are
  ignored): filters `:status`, `:source`, `:user_uuid`, `:number` (a part of the
  recipient's number), `:from` and `:to` (a `DateTime`, a `Date` or ISO 8601
  text bounding `inserted_at`; `from` inclusive, `to` exclusive), and paging
  `:page` (from 1) and `:per_page` (50, at most 200).

  Returns `%{entries, total, page, per_page, total_pages}`.
  """
  @spec list(map() | keyword()) :: %{
          entries: [Message.t()],
          total: non_neg_integer(),
          page: pos_integer(),
          per_page: pos_integer(),
          total_pages: pos_integer()
        }
  def list(params \\ %{}) do
    params = Map.new(params, fn {key, value} -> {to_string(key), value} end)
    repo = RepoHelper.repo()
    per_page = params |> Map.get("per_page") |> to_pos(@default_per_page) |> min(@max_per_page)
    page = params |> Map.get("page") |> to_pos(1)
    query = Enum.reduce(params, from(m in Message), &filter/2)

    total = repo.aggregate(query, :count)

    entries =
      repo.all(
        from(m in query,
          order_by: [desc: m.inserted_at, desc: m.uuid],
          limit: ^per_page,
          offset: ^((page - 1) * per_page)
        )
      )

    %{
      entries: entries,
      total: total,
      page: page,
      per_page: per_page,
      total_pages: max(1, ceil(total / per_page))
    }
  end

  defp filter({_key, value}, query) when value in [nil, ""], do: query

  defp filter({key, value}, query) when key in ~w(status source) and is_binary(value) do
    field = String.to_existing_atom(key)
    if blank?(value), do: query, else: from(m in query, where: field(m, ^field) == ^value)
  end

  defp filter({"user_uuid", value}, query) do
    case UUID.normalize(value) do
      {:ok, uuid} -> from(m in query, where: m.user_uuid == ^uuid)
      :error -> from(m in query, where: false)
    end
  end

  defp filter({"number", value}, query) when is_binary(value) do
    case value |> String.replace(~r/[\s\-()]/u, "") |> String.replace(~r/[%_\\]/, "") do
      "" -> query
      part -> from(m in query, where: like(m.to, ^"%#{part}%"))
    end
  end

  defp filter({"from", value}, query) do
    case datetime(value, :start) do
      %DateTime{} = at -> from(m in query, where: m.inserted_at >= ^at)
      nil -> query
    end
  end

  defp filter({"to", value}, query) do
    case datetime(value, :end) do
      %DateTime{} = at -> from(m in query, where: m.inserted_at < ^at)
      nil -> query
    end
  end

  defp filter(_param, query), do: query

  defp blank?(value), do: String.trim(value) == ""

  defp datetime(%DateTime{} = at, _edge), do: at

  defp datetime(%Date{} = date, :start), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  defp datetime(%Date{} = date, :end),
    do: DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")

  defp datetime(text, edge) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} ->
        at

      _ ->
        case Date.from_iso8601(text) do
          {:ok, date} -> datetime(date, edge)
          _ -> nil
        end
    end
  end

  defp datetime(_value, _edge), do: nil

  defp to_pos(value, _default) when is_integer(value) and value > 0, do: value

  defp to_pos(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  defp to_pos(_value, default), do: default

  # ── counting (for the limits) ─────────────────────────────────────────

  @doc """
  How many messages count against a cap over the last 24 hours: those in
  `sending`, `sent`, `delivered` or `undelivered`, `failed` ones whose outcome is
  unknown (`unknown_outcome`: they may have been sent), and `queued` ones that are
  ahead of `exclude` (written before it; a queued message behind it has not been sent before it
  and must not stop it; without `exclude` every queued one counts). `scope` is
  `{:to, number}`, which leaves verification messages out (they have their own
  budget), or `:all`, the whole site, which counts them too.

  Options: `exclude:` the message being sent (never counted), `now:`.
  """
  @spec count_recent({:to, String.t()} | :all, keyword()) :: non_neg_integer()
  def count_recent(scope, opts \\ []) do
    scope |> recent_query(opts) |> RepoHelper.repo().aggregate(:count)
  end

  @doc """
  How many test messages (`source: "test"`) the person `actor_uuid` made in the
  last `seconds` — the settings page's cap on test sends. The person is the
  `_test_actor` tag the page puts on each one.
  """
  @spec count_test_sends(String.t(), pos_integer()) :: non_neg_integer()
  def count_test_sends(actor_uuid, seconds) when is_binary(actor_uuid) do
    since = DateTime.add(DateTime.utc_now(), -seconds, :second)

    from(m in Message,
      where: m.source == "test" and m.inserted_at >= ^since,
      where: fragment("?->>'_test_actor' = ?", m.tags, ^actor_uuid)
    )
    |> RepoHelper.repo().aggregate(:count)
  end

  # The range on the `coalesce(sent_at, queued_at, inserted_at)` expression
  # matches the indexes `phoenix_kit_sms_messages_counted_index` and
  # `..._to_counted_index` (migration V1). A message can wait up to a day
  # before the attempt. Include that extra day in the index range so a
  # recent attempt without a sent_at still counts for its full 24 hours.
  @doc false
  def recent_query(scope, opts) do
    now = opts[:now] || DateTime.utc_now()
    since = DateTime.add(now, -@day, :second)
    earliest_queue = DateTime.add(since, -@day, :second)

    from(m in Message,
      where:
        fragment("coalesce(?, ?, ?)", m.sent_at, m.queued_at, m.inserted_at) >= ^earliest_queue,
      where:
        fragment("coalesce(?, ?, ?)", m.sent_at, m.queued_at, m.inserted_at) >= ^since or
          (m.status == "sending" and m.updated_at >= ^since) or
          (m.status == "failed" and m.error_code == "unknown_outcome" and m.failed_at >= ^since)
    )
    |> in_scope(scope)
    |> counted(opts[:exclude])
  end

  defp in_scope(query, {:to, number}),
    do: from(m in query, where: m.to == ^number and m.source != "verification")

  defp in_scope(query, :all), do: query

  defp counted(query, %Message{uuid: uuid, inserted_at: at}) do
    from(m in query,
      where: m.uuid != ^uuid,
      where:
        m.status in ^@counted_statuses or
          (m.status == "failed" and m.error_code == "unknown_outcome") or
          (m.status == "queued" and
             (m.inserted_at < ^at or (m.inserted_at == ^at and m.uuid < ^uuid)))
    )
  end

  defp counted(query, _none) do
    from(m in query,
      where:
        m.status in ^["queued" | @counted_statuses] or
          (m.status == "failed" and m.error_code == "unknown_outcome")
    )
  end

  # ── broadcast ─────────────────────────────────────────────────────────

  @doc "Broadcasts `{:sms_status, uuid, status}`; a failing broadcast is never an error."
  @spec broadcast_status(String.t(), String.t()) :: :ok
  def broadcast_status(uuid, status) do
    PubSub.broadcast(@topic, {:sms_status, uuid, status})
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp now, do: DateTime.utc_now()
end
