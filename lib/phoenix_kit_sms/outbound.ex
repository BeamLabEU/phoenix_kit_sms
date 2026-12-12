defmodule PhoenixKitSms.Outbound do
  @moduledoc """
  The body of `PhoenixKitSms.send/3`: checks the input, lets
  `PhoenixKitSms.Gate` decide the row's fate, writes the row (with its job)
  through `PhoenixKitSms.Messages.create/1`, and — for a verification message —
  sends it on the spot.

  ## A verification message

  `source: "verification"` carries a one-time code. The code is never stored:
  the row's `body` holds the text with the `:mask` string replaced by `••••••`,
  so the real text exists only in the caller and in the outgoing request. For
  that reason such a message is always sent inside the caller (`sync` is
  implied: there is no job, so the code is never in job args and no worker
  could send the masked text), it honours the mode (`log_only` is `logged`,
  an allowlist miss is `blocked`), it ignores the working window and the cap per
  number, and it counts against the site's daily cap and is stopped by it. A
  provider failure comes back as a `failed` row — without a job there is no
  retry. `:mask` is required for `verification` and allowed for nothing else; a
  mask that is not in the text is refused (`{:error, :invalid_mask}`), so a code
  can never be stored in clear.

  `:summary_count` marks the message as a summary of that many held
  notifications (`PhoenixKitSms.Workers.ReleaseWorker`).

  `:guard` is a function of no arguments that the row's own transaction runs
  just before the row is written (`PhoenixKitSms.Messages.create/1`); `:ok`
  lets the message through, `{:error, reason}` stops it and `send/3` returns
  that error. The verification budget is counted there, under locks.
  """

  alias PhoenixKitSms.{Config, Gate, Messages, Phone, Text, UUID}
  alias PhoenixKitSms.Schemas.Message
  alias PhoenixKitSms.Workers.SendWorker

  @mask "••••••"
  @uuid_opts ~w(user_uuid notification_uuid integration_uuid)a

  @type error ::
          :settings_unreadable
          | :disabled
          | :invalid_number
          | :empty_body
          | :invalid_body
          | :invalid_tags
          | :invalid_mask
          | :in_transaction
          | :send_failed
          | :dedup_conflict
          | atom()
          | Ecto.Changeset.t()

  @spec send(term(), term(), keyword()) :: {:ok, Message.t()} | {:error, error()}
  def send(to, body, opts) do
    opts = if is_list(opts), do: opts, else: []

    with :ok <- readable(),
         :ok <- enabled(),
         {:ok, number} <- number(to),
         {:ok, text} <- text(body),
         source = Keyword.get(opts, :source, "api"),
         {:ok, stored} <- stored_text(text, source, opts[:mask]),
         :ok <- check_transaction(source),
         {:ok, uuids} <- uuids(opts),
         {:ok, tags} <-
           tags(opts[:tags], opts[:respect_window] == true and source != "verification") do
      verification? = source == "verification"
      attrs = attrs(number, text, stored, source, uuids, opts, tags, verification?)

      case Messages.create(attrs) do
        {:ok, %Message{status: "queued"} = row} when verification? -> send_now(row, text)
        other -> other
      end
    end
  end

  # Unread, the switch answers "off" and the mode `log_only`: a failure would
  # pass for a decision, and a row logged that way is never sent.
  defp readable do
    if Config.readable?(), do: :ok, else: {:error, :settings_unreadable}
  end

  defp enabled do
    if PhoenixKitSms.enabled?(), do: :ok, else: {:error, :disabled}
  end

  # A synchronous send needs its own commit. An outer rollback would erase
  # both the send marker and the verification budget entry after the call.
  defp check_transaction("verification") do
    if PhoenixKit.RepoHelper.repo().in_transaction?(), do: {:error, :in_transaction}, else: :ok
  end

  defp check_transaction(_source), do: :ok

  defp number(to) when is_binary(to) do
    case Phone.normalize(to) do
      {:ok, number} -> {:ok, number}
      {:error, _reason} -> {:error, :invalid_number}
    end
  end

  defp number(_to), do: {:error, :invalid_number}

  # Control characters (NUL included: Postgres refuses it) become spaces, format
  # characters go; invalid UTF-8 is the caller's mistake, not an empty text.
  defp text(body) when is_binary(body) do
    if String.valid?(body) do
      case Text.clean(body) do
        "" -> {:error, :empty_body}
        cleaned -> {:ok, Text.fit(cleaned, nil)}
      end
    else
      {:error, :invalid_body}
    end
  end

  defp text(_body), do: {:error, :empty_body}

  defp stored_text(text, "verification", mask) when is_binary(mask) and mask != "" do
    if String.contains?(text, mask),
      do: {:ok, String.replace(text, mask, @mask)},
      else: {:error, :invalid_mask}
  end

  defp stored_text(_text, "verification", _mask), do: {:error, :invalid_mask}
  defp stored_text(_text, _source, nil), do: {:ok, nil}
  defp stored_text(_text, _source, _mask), do: {:error, :invalid_mask}

  # A uuid option that is not a uuid is the caller's mistake, not a silent nil.
  defp uuids(opts) do
    Enum.reduce_while(@uuid_opts, {:ok, %{}}, fn key, {:ok, acc} ->
      case uuid_option(Keyword.get(opts, key)) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, uuid} -> {:cont, {:ok, Map.put(acc, key, uuid)}}
        :error -> {:halt, {:error, invalid(key)}}
      end
    end)
  end

  defp uuid_option(nil), do: {:ok, nil}
  defp uuid_option(value), do: UUID.normalize(value)

  defp invalid(key) do
    %Message{} |> Ecto.Changeset.change() |> Ecto.Changeset.add_error(key, "is invalid")
  end

  defp tags(tags, respect?) do
    case Messages.validate_tags(tags) do
      {:ok, clean} -> {:ok, if(respect?, do: Messages.respect_window_tags(clean), else: clean)}
      :error -> {:error, :invalid_tags}
    end
  end

  defp attrs(number, text, stored, source, uuids, opts, tags, verification?) do
    base = %{
      to: number,
      body: stored || text,
      encoding: text |> Text.encoding() |> Atom.to_string(),
      segments: Text.segments(text),
      source: source,
      mode: Config.mode() |> Atom.to_string(),
      integration_uuid: Map.get(uuids, :integration_uuid) || Config.integration_uuid(),
      user_uuid: uuids[:user_uuid],
      notification_uuid: uuids[:notification_uuid],
      type_key: type_key(opts[:type_key]),
      tags: tags,
      dedup_key: if(verification?, do: nil, else: dedup_key(opts[:dedup_key])),
      sync: verification?,
      guard: guard(opts[:guard]),
      summary_count: summary_count(opts[:summary_count])
    }

    Map.merge(base, fate(base))
  end

  defp summary_count(count) when is_integer(count) and count > 0, do: count
  defp summary_count(_count), do: nil

  defp guard(fun) when is_function(fun, 0), do: fun
  defp guard(_other), do: nil

  defp type_key(key) when is_binary(key) and key != "", do: key
  defp type_key(_key), do: nil

  defp dedup_key(key) when is_binary(key) do
    case String.trim(key) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp dedup_key(_key), do: nil

  defp fate(base) do
    now = DateTime.utc_now()

    case Gate.decide(base, now) do
      :send -> %{status: "queued", queued_at: now}
      :logged -> %{status: "logged"}
      {:blocked, code} -> %{status: "blocked", error_code: code}
      {:held, until} -> %{status: "held", hold_until: until}
    end
  end

  # A verification message goes now, in the caller: no job, no retry. When the
  # send step itself fails before the request, the caller is told so (not given
  # a `queued` row nobody will send) and the row is failed.
  defp send_now(row, text) do
    case SendWorker.run(row.uuid, sync: true, body: text) do
      {:done, %Message{} = sent} -> {:ok, sent}
      _not_sent -> fail_unsent(row)
    end
  end

  defp fail_unsent(row) do
    Messages.transition(row, "failed", %{error_code: "send_failed"}, from: ["queued"])
    {:error, :send_failed}
  end
end
