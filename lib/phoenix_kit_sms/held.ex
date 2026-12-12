defmodule PhoenixKitSms.Held do
  @moduledoc """
  Held rows whose time has come (or never had one), as the sweeper (R8) finds
  them. `due/2` is the one place that decides what happens to each:

    * `blocked` when it is stale: `no_timezone` for a row that has had no release
      time for 24 hours (R25: the window could not be evaluated for a day, so
      the age is counted from the row's creation); `stale` for a row whose
      release time passed more than 24 hours ago (the module was off or the
      queue stalled — the age is counted from the release time, so a message
      held over a weekend is released on Monday, not expired);
    * a row of a user → the release is the per-user step, not this one: the
      release time is refreshed from the gate (so a row held without one gets
      it once a zone is set) and `PhoenixKitSms.Messages.after_hold/1` is
      called, which is where a release job is scheduled for the user;
    * a row without a user → the gate decides again: `:send` makes it `queued`
      with a send job, `held` with a time sets the new time, and a mode that
      changed since makes it `logged` or `blocked`. While the settings cannot
      be read nothing is decided: the row waits for the next pass.
  """

  import Ecto.Query

  alias Ecto.Multi
  alias PhoenixKit.RepoHelper
  alias PhoenixKitSms.{Config, Gate, Messages}
  alias PhoenixKitSms.Schemas.Message
  alias PhoenixKitSms.Workers.SendWorker

  @stale_after 86_400
  @batch 200
  # A run looks at no more than @batch * @max_pages rows; the rest waits for the next.
  @max_pages 25

  @doc """
  Handles every held row that is due at `now`; returns how many it looked at.
  Option `page_size:` (default #{@batch}) is the rows read at a time.
  """
  @spec due(DateTime.t(), keyword()) :: non_neg_integer()
  def due(now \\ DateTime.utc_now(), opts \\ []) do
    walk(now, opts[:page_size] || @batch, nil, 0, 0)
  end

  # Pages through the due rows by uuid (time-ordered), so rows that cannot
  # progress (a user's row waiting for the release job) never hide the ones behind them.
  defp walk(_now, _size, _cursor, @max_pages, seen), do: seen

  defp walk(now, size, cursor, page, seen) do
    rows = page_after(cursor, now, size)
    Enum.each(rows, &handle(&1, now))
    seen = seen + length(rows)

    case List.last(rows) do
      last when length(rows) == size -> walk(now, size, last.uuid, page + 1, seen)
      _ -> seen
    end
  end

  defp page_after(cursor, now, size) do
    query =
      from(m in Message,
        where: m.status == "held" and (is_nil(m.hold_until) or m.hold_until <= ^now),
        order_by: [asc: m.uuid],
        limit: ^size
      )

    query = if cursor, do: from(m in query, where: m.uuid > ^cursor), else: query
    RepoHelper.repo().all(query)
  end

  defp handle(row, now) do
    cond do
      stale?(row, now) -> expire(row)
      row.user_uuid -> hand_to_release(row, now)
      true -> release(row, now)
    end
  end

  @doc "Without a release time the age is the row's. Otherwise it is how long the row is overdue."
  @spec stale?(Message.t(), DateTime.t()) :: boolean()
  def stale?(%{hold_until: nil, inserted_at: at}, now), do: older?(now, at)
  def stale?(%{hold_until: until}, now), do: older?(now, until)

  defp older?(now, at), do: DateTime.diff(now, at, :second) > @stale_after

  @doc false
  def expire(row, opts \\ []) do
    code = if row.hold_until, do: "stale", else: "no_timezone"
    Messages.transition(row, "blocked", %{error_code: code}, Keyword.put(opts, :from, "held"))
  end

  defp hand_to_release(row, now) do
    row =
      case Gate.decide(row, now) do
        {:held, nil} ->
          row

        {:held, until} ->
          Messages.update_hold(row, until)

        # The gate would let it go (or end it) now. The release job is scheduled
        # only for a row with a time, so a row held without one (the window
        # could not be evaluated when it was written, and has since been fixed
        # or switched off) gets "now": otherwise it would wait for nothing until
        # it expires as `no_timezone`. The release job decides it again.
        _now_decidable when is_nil(row.hold_until) ->
          Messages.update_hold(row, %{now | microsecond: {elem(now.microsecond, 0), 6}})

        _now_decidable ->
          row
      end

    Messages.after_hold(row)
  end

  # A mode that cannot be read answers `log_only`, which would end the row unsent.
  defp release(row, now) do
    if Config.readable?(), do: decide(row, now), else: :ok
  end

  defp decide(row, now) do
    case Gate.decide(row, now) do
      :send -> queue(row, now)
      :logged -> Messages.transition(row, "logged", %{}, from: "held")
      {:blocked, code} -> Messages.transition(row, "blocked", %{error_code: code}, from: "held")
      {:held, until} when until != nil -> Messages.update_hold(row, until)
      {:held, nil} -> :ok
    end
  end

  # held -> queued and its job in one transaction.
  defp queue(row, now) do
    Multi.new()
    |> Multi.run(:row, fn _repo, _ ->
      case Messages.transition(row, "queued", %{queued_at: now}, broadcast: false, from: "held") do
        {:ok, queued} -> {:ok, queued}
        {:noop, _current} -> {:error, :not_held}
      end
    end)
    |> Multi.run(:job, fn _repo, %{row: queued} ->
      %{"message_uuid" => queued.uuid} |> SendWorker.new() |> Oban.insert()
    end)
    |> RepoHelper.repo().transaction()
    |> case do
      {:ok, %{row: queued}} -> Messages.broadcast_status(queued.uuid, "queued")
      {:error, _step, _reason, _changes} -> :ok
    end
  end
end
