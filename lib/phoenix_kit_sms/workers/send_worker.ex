defmodule PhoenixKitSms.Workers.SendWorker do
  @moduledoc """
  Sends one message: the step R1, R5, R23 and R30 describe.

  Job args are the row's uuid only (`%{"message_uuid" => uuid}`); the text and
  the number are read from the row. One live job per message (unique on the
  uuid), so the sweeper can re-enqueue a row whose job was lost without
  doubling it.

  ## The step

  1. The module is off → nothing happens (the row stays; the sweeper re-enqueues
     it after the module is switched on again).
  2. In one transaction: the row is locked (`FOR UPDATE`) and
     * not `queued` → nothing (a row already `sending` means an earlier run died
       mid-call: the outcome is unknown, so the provider is **not** called
       again — the callback or the sweeper resolves it);
     * a verification row → `failed` (its text is masked in the log: only the
       caller that holds the code can send it);
     * erased (its user was deleted) → `blocked`/`erased`;
     * older than 24 hours → `blocked`/`stale`;
     * `PhoenixKitSms.Gate.decide/2` again: `logged`, `blocked` or `held` end
       it here;
     * a queued notification whose number or routing no longer matches the
       recipient's settings → `blocked`/`turned_off`;
     * no usable connection → retried with a growing delay for an hour from the
       time the row was queued, then `failed`/`no_connection`;
     * `PhoenixKitSms.Limits.check_and_mark_sending/2` — under the locks, in the
       same transaction that sets `sending`.
  3. After the commit, the HTTP call, with the row already `sending`. An
     exception is an unknown outcome like a timeout.
  4. The answer is written: the provider's id always, the status by the rank rule
     (a callback may have got there first) and the provider's segments. A template
     sent in place of the text (a Twilio trial account — never for a verification
     row, which is sent `verbatim`) is kept as an event of the row, and its part
     count is not taken: the row keeps the estimate for its own text. A refusal
     fails the row; a transient error puts it back to `queued` and the job
     snoozes — five sends at most — and an unknown outcome leaves it `sending`.

  Activity entries and PubSub broadcasts are written after the commit. Nothing
  secret reaches a log: only the class of an exception, never its message.
  """

  use Oban.Worker,
    queue: :sms,
    max_attempts: 3,
    unique: [
      keys: [:message_uuid],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ]

  import Ecto.Query

  alias PhoenixKitSms.{
    Account,
    Alerts,
    CallbackUrl,
    Config,
    Gate,
    Limits,
    Messages,
    Providers,
    UUID
  }

  alias PhoenixKitSms.Schemas.Message

  require Logger

  @stale_after 86_400
  @no_connection_after 3600
  @max_sends 5
  @backoff [30, 120, 600, 1800]
  @max_snooze 3600

  @type result ::
          {:done, Message.t() | nil}
          | {:retry, pos_integer(), Message.t()}
          | {:error, String.t()}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"message_uuid" => uuid}}) do
    case run(uuid) do
      {:retry, seconds, _row} -> {:snooze, seconds}
      {:error, reason} -> {:error, reason}
      {:done, _row} -> :ok
    end
  end

  def perform(_job), do: :ok

  @doc """
  Runs the send step for a row. Options: `sync: true` (the caller sends it
  itself — no retry is possible, so a retryable failure ends the row as
  `failed`), `body:` (the real text, when the row holds a masked one), `now:`.

  Never raises. Returns `{:done, row}` (the row as it stands), `{:retry, seconds,
  row}` or `{:error, reason}` (a short text naming the class of the exception).
  """
  @spec run(String.t(), keyword()) :: result()
  def run(uuid, opts \\ []) do
    cond do
      PhoenixKit.RepoHelper.repo().in_transaction?() ->
        {:error, "send requires its own transaction"}

      not Config.readable?() ->
        {:error, "settings unreadable"}

      PhoenixKitSms.enabled?() ->
        send_when_enabled(uuid, opts)

      true ->
        {:done, nil}
    end
  rescue
    exception -> failed_step(exception.__struct__)
  catch
    kind, _reason -> failed_step(kind)
  end

  defp send_when_enabled(uuid, opts) do
    case prepare(uuid, opts) do
      {:send, row, conn} -> deliver(row, conn, opts)
      other -> other
    end
  end

  defp failed_step(class) do
    Logger.error("[PhoenixKitSms] the send step failed (#{inspect(class)})")
    {:error, "send step failed: #{inspect(class)}"}
  end

  # ── phase 1: decide, in a transaction ─────────────────────────────────

  defp prepare(uuid, opts) do
    repo = PhoenixKit.RepoHelper.repo()
    now = opts[:now] || DateTime.utc_now()

    {:ok, {result, effects}} =
      repo.transaction(fn ->
        case lock(uuid) do
          %Message{status: "queued"} = row -> process(row, now, opts)
          other -> {{:done, other}, []}
        end
      end)

    run_effects(effects)
    result
  end

  defp lock(uuid) do
    case UUID.normalize(uuid) do
      {:ok, uuid} ->
        PhoenixKit.RepoHelper.repo().one(
          from(m in Message, where: m.uuid == ^uuid, lock: "FOR UPDATE")
        )

      :error ->
        nil
    end
  end

  defp process(row, now, opts) do
    sync? = opts[:sync] == true

    cond do
      row.source == "verification" and not sync? ->
        finish(row, "failed", %{error_code: "verification_not_sync"})

      erased?(row) ->
        block_erased(row)

      not sync? and age(row, now) > @stale_after ->
        finish(row, "blocked", %{error_code: "stale"})

      true ->
        gate(row, now, sync?)
    end
  end

  defp gate(row, now, sync?) do
    case Gate.decide(row, now) do
      :logged ->
        finish(row, "logged", %{})

      {:blocked, code} ->
        finish(row, "blocked", %{error_code: code})

      {:held, until} ->
        hold(row, until)

      :send ->
        authorize_recipient(row, now, sync?)
    end
  end

  defp hold(row, until) do
    if Messages.held_full?(row.user_uuid) do
      finish(row, "blocked", %{error_code: "held_overflow"})
    else
      {{:done, held} = result, effects} = finish(row, "held", %{hold_until: until})
      {result, effects ++ [{:after_hold, held}]}
    end
  end

  # Preferences and the confirmed number can change while the send job waits.
  defp authorize_recipient(%Message{source: "notification", to: to} = row, now, sync?) do
    with {:ok, user} <- Account.fetch(row.user_uuid),
         {:ok, ^to} <- Account.number_for(user),
         true <- Account.message_routed?(Account.config(user), row) do
      connect(row, now, sync?)
    else
      {:error, :lookup} -> {{:error, "recipient lookup failed"}, []}
      _ -> finish(row, "blocked", %{error_code: "turned_off"})
    end
  end

  defp authorize_recipient(row, now, sync?), do: connect(row, now, sync?)

  defp connect(row, now, sync?) do
    case Providers.fetch(row.integration_uuid || Config.integration_uuid()) do
      {:ok, conn} -> mark_sending(row, conn)
      {:error, :no_connection} -> no_connection(row, now, sync?)
    end
  end

  defp no_connection(row, now, sync?) do
    waited = age(row, now)

    if sync? or waited >= @no_connection_after do
      {result, effects} = finish(row, "failed", %{error_code: "no_connection"})
      {result, effects ++ [{:alert, "no_connection"}]}
    else
      {{:retry, no_connection_delay(waited), row}, []}
    end
  end

  # Half the time waited so far, between half a minute and ten minutes.
  defp no_connection_delay(waited), do: waited |> div(2) |> max(30) |> min(600)

  defp mark_sending(row, conn) do
    attrs = %{
      provider: conn.provider,
      integration_uuid: conn.integration_uuid,
      sender: conn.sender
    }

    case Limits.check_and_mark_sending(row, attrs) do
      {:ok, sending} ->
        {{:send, sending, conn}, [{:status, sending}]}

      {:blocked, code} ->
        {{:done, Messages.get(row.uuid)}, [{:status, row.uuid, "blocked"}, {:alert, code}]}

      {:error, :not_queued} ->
        {{:done, Messages.get(row.uuid)}, []}
    end
  end

  defp finish(row, status, attrs) do
    case Messages.transition(row, status, attrs, broadcast: false) do
      {:ok, moved} -> {{:done, moved}, [{:status, moved}]}
      {:noop, current} -> {{:done, current}, []}
    end
  end

  defp erased?(row), do: row.to == "" or row.body == "" or person_gone?(row)

  # A notification always has its person; without one the person was deleted
  # after `before_user_delete/1` ran (a delivery that raced the delete wrote the
  # row, then the delete cleared the link). Nothing goes to someone who is gone,
  # and the number and the text go too, as the erasure would have done.
  defp person_gone?(row), do: row.source == "notification" and is_nil(row.user_uuid)

  defp block_erased(row) do
    if person_gone?(row), do: erase_content(row)
    finish(row, "blocked", %{error_code: "erased"})
  end

  defp erase_content(%Message{uuid: uuid}) do
    PhoenixKit.RepoHelper.repo().update_all(from(m in Message, where: m.uuid == ^uuid),
      set: [to: "", body: "", error_message: nil, tags: %{}, dedup_key: nil]
    )
  end

  defp age(row, now), do: DateTime.diff(now, row.queued_at || row.inserted_at, :second)

  # ── phase 2: the call ─────────────────────────────────────────────────

  defp deliver(row, conn, opts) do
    message = %{to: row.to, body: opts[:body] || row.body}
    answer = call_provider(conn, message, call_opts(row, conn))
    handle(answer, row, conn, opts)
  end

  defp call_opts(row, conn) do
    # A confirmation code in another text would reach nobody.
    opts = [verbatim: row.source == "verification"]

    case CallbackUrl.for(row, conn.integration_uuid) do
      {:ok, url} -> [status_callback: url] ++ opts
      :not_public -> opts
    end
  end

  # An exception means the request may have left: an unknown outcome.
  defp call_provider(conn, message, opts) do
    conn.module.send(message, conn.credentials, opts)
  rescue
    exception ->
      Logger.error("[PhoenixKitSms] the provider call raised (#{inspect(exception.__struct__)})")
      {:error, {:unknown_outcome, %{message: "the request raised"}}}
  catch
    kind, _reason ->
      Logger.error("[PhoenixKitSms] the provider call failed (#{inspect(kind)})")
      {:error, {:unknown_outcome, %{message: "the request failed"}}}
  end

  # ── phase 3: the answer ───────────────────────────────────────────────

  defp handle(answer, row, conn, opts) do
    apply_answer(answer, row, conn, opts)
  rescue
    exception ->
      # The message has left (or may have): the row stays as it is, `sending`,
      # and the sweeper resolves it.
      Logger.error(
        "[PhoenixKitSms] saving the provider's answer failed (#{inspect(exception.__struct__)})"
      )

      {:done, Messages.get(row.uuid) || row}
  end

  defp apply_answer({:ok, %{provider_message_id: id} = sent}, row, conn, _opts) do
    Messages.update_fields(row, %{
      provider_message_id: id,
      segments: text_segments(sent),
      sent_at: DateTime.utc_now()
    })

    status = normalize_status(conn.module, sent[:status])
    attrs = if status in ~w(failed undelivered), do: Map.take(sent, [:error_code]), else: %{}
    {moved, current} = Messages.transition(row, status, attrs, broadcast: false)
    if moved == :ok, do: Messages.on_delivery_failure(current, conn.module)
    # After the move, so a failed write cannot leave the row `sending`; before the
    # broadcast, so a page that reads the row again finds the note.
    note_trial_template(row, sent)

    if moved == :ok or Map.has_key?(sent, :trial_template),
      do: Messages.broadcast_status(current.uuid, current.status)

    {:done, current}
  end

  defp apply_answer({:error, {:permanent, reason}}, row, _conn, _opts) do
    fail(row, reason)
  end

  defp apply_answer({:error, {:transient, reason}}, row, _conn, opts),
    do: transient(row, reason, nil, opts)

  defp apply_answer({:error, {:transient, reason}, retry_ms}, row, _conn, opts),
    do: transient(row, reason, retry_ms, opts)

  defp apply_answer({:error, {:unknown_outcome, reason}}, row, _conn, _opts) do
    Logger.warning(
      "[PhoenixKitSms] the outcome of message #{row.uuid} is unknown; left to the callback"
    )

    note_trial_template(row, reason)
    current = Messages.get(row.uuid) || row

    # Nothing moved, but a page that shows the row has the note to read.
    if match?(%{trial_template: _}, reason),
      do: Messages.broadcast_status(current.uuid, current.status)

    {:done, current}
  end

  defp apply_answer(_other, row, _conn, _opts) do
    Logger.warning(
      "[PhoenixKitSms] unexpected provider answer for message #{row.uuid}; left to the callback"
    )

    {:done, Messages.get(row.uuid) || row}
  end

  # A template's part count says nothing about the row's text: `nil` keeps the
  # estimate the row was written with.
  defp text_segments(%{trial_template: _}), do: nil
  defp text_segments(sent), do: sent[:segments]

  # The row keeps the caller's text; the event says what left instead of it.
  defp note_trial_template(row, %{trial_template: template}) do
    event = %{event_type: "trial_template", payload: %{"template" => template}}

    with {:error, _changeset} <- Messages.record_event(row, event) do
      Logger.warning("[PhoenixKitSms] the trial template of message #{row.uuid} was not noted")
    end
  end

  defp note_trial_template(_row, _answer), do: :ok

  defp transient(row, reason, retry_ms, opts) do
    if row.attempts >= @max_sends or opts[:sync] == true do
      fail(row, reason)
    else
      case Messages.transition(row, "queued", %{}, broadcast: false) do
        {:ok, queued} ->
          Messages.broadcast_status(queued.uuid, "queued")
          {:retry, retry_seconds(retry_ms, row.attempts), queued}

        {:noop, current} ->
          {:done, current}
      end
    end
  end

  defp retry_seconds(retry_ms, _attempts) when is_integer(retry_ms) and retry_ms > 0,
    do: retry_ms |> div(1000) |> max(1) |> min(@max_snooze)

  defp retry_seconds(_retry_ms, attempts),
    do: Enum.at(@backoff, attempts - 1, List.last(@backoff))

  defp fail(row, reason) do
    reason = if is_map(reason), do: reason, else: %{}

    # The code only: the provider's own words can name the number.
    attrs = %{error_code: error_code(reason)}

    case Messages.transition(row, "failed", attrs, from: "sending") do
      {:ok, failed} ->
        after_failure(failed, Map.get(reason, :kind))
        {:done, failed}

      {:noop, current} ->
        {:done, current}
    end
  end

  defp after_failure(failed, kind) do
    case kind do
      :number -> Messages.on_number_failure(failed)
      :account -> Alerts.notice("account_failure")
      _ -> :ok
    end
  end

  defp error_code(%{code: code}) when is_binary(code) and code != "", do: code
  defp error_code(%{code: code}) when is_integer(code), do: Integer.to_string(code)
  defp error_code(_reason), do: "provider_error"

  defp normalize_status(module, status) when is_binary(status) do
    if function_exported?(module, :normalize_status, 1),
      do: module.normalize_status(status),
      else: "sent"
  end

  defp normalize_status(_module, _status), do: "sent"

  # ── effects, after the commit ─────────────────────────────────────────

  defp run_effects(effects), do: Enum.each(effects, &run_effect/1)

  defp run_effect({:status, %Message{uuid: uuid, status: status}}),
    do: Messages.broadcast_status(uuid, status)

  defp run_effect({:status, uuid, status}), do: Messages.broadcast_status(uuid, status)
  defp run_effect({:alert, kind}), do: Alerts.notice(kind)
  defp run_effect({:after_hold, row}), do: Messages.after_hold(row)
end
