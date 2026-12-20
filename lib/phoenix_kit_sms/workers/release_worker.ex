defmodule PhoenixKitSms.Workers.ReleaseWorker do
  @moduledoc """
  Releases a person's held messages when the working window opens (R6, R7): one
  job per person, scheduled at the earliest release time they have, unique per
  person while it waits (`states: [:available, :scheduled]`, `period: :infinity`).
  `schedule/1` is what `PhoenixKitSms.Messages.after_hold/1` calls — for a row
  written as `held` and again by the sweeper — and it moves a waiting job
  earlier when an earlier time appears.

  ## A run

  Nothing happens while the module is off (the rows stay held and the sweeper
  hands them over again once it is on). Settings that cannot be read are not
  "off", although the switch answers so: the job then fails and Oban tries
  again. Otherwise the window is checked again:
  still closed (the settings changed since) → the held rows get the next
  opening as their time and the job is set for it; a window that cannot be
  evaluated (no time zone) → nothing, the rows stay held (R25).

  Before release or postponement, rows overdue for more than a day expire
  under the same rules as the sweeper. The person's held rows are **taken in one
  transaction** — selected `FOR UPDATE`, so a second run waits and finds
  nothing, and every move is `from: "held"`, so a row the sweeper (or anyone)
  settled meanwhile is left alone. Then, by the person's state **now**
  (`PhoenixKitSms.Account`):

    * no confirmed number (or one confirmed in test mode that no longer counts,
      R24), an inactive account, the channel or the notification's type turned
      off → the row is `blocked` (`turned_off`); nothing is sent;
    * fewer rows than `sms_summary_threshold` → each is sent as it is, to the
      person's **current** number, through the gate (mode, allowlist) and the
      send worker (limits);
    * otherwise ONE summary message ("You have N new notifications" and a link,
      `PhoenixKitSms.Summary`, in the person's language) goes through the same
      path, and the rows become `merged` with its `summary_uuid`. A summary
      that is itself held later counts for the notifications it stands for.

  Rows that are not notifications (a host's own messages with a person and the
  window flag) are released as they are, to their own number, never summed up.

  Broadcasts are sent after the commit.
  """

  use Oban.Worker,
    queue: :sms,
    max_attempts: 5,
    unique: [keys: [:user_uuid], period: :infinity, states: [:available, :scheduled]]

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Utils.RecipientLocale

  alias PhoenixKitSms.{
    Account,
    Config,
    Gate,
    Held,
    Locale,
    Messages,
    Paths,
    Summary,
    Text,
    UUID,
    Window
  }

  alias PhoenixKitSms.Schemas.Message
  alias PhoenixKitSms.Workers.SendWorker

  require Logger

  @doc """
  Makes sure a release is waiting for the person: one job, at the earliest
  release time of their held rows (now when that has passed); a waiting job
  that is later than that is moved earlier. No held row with a time, no job.
  Never raises.
  """
  @spec schedule(term()) :: :ok
  def schedule(user_uuid) do
    with {:ok, uuid} <- UUID.normalize(user_uuid),
         %DateTime{} = earliest <- earliest_hold(uuid) do
      insert(uuid, later_of(earliest, DateTime.utc_now()))
    end

    :ok
  rescue
    exception ->
      Logger.error(
        "[PhoenixKitSms] scheduling a release failed (#{inspect(exception.__struct__)})"
      )

      :ok
  catch
    kind, _reason ->
      Logger.error("[PhoenixKitSms] scheduling a release failed (#{inspect(kind)})")
      :ok
  end

  defp earliest_hold(user_uuid) do
    RepoHelper.repo().one(
      from(m in Message,
        where: m.user_uuid == ^user_uuid and m.status == "held" and not is_nil(m.hold_until),
        select: min(m.hold_until)
      )
    )
  end

  defp later_of(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  defp insert(user_uuid, at) do
    case %{"user_uuid" => user_uuid} |> new(scheduled_at: at) |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true, state: "scheduled", scheduled_at: waiting} = job} ->
        if DateTime.compare(at, waiting) == :lt, do: Oban.update_job(job, %{scheduled_at: at})

      _other ->
        :ok
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_uuid" => user_uuid}}) do
    if Config.readable?(),
      do: release_when_on(user_uuid),
      else: {:error, failure_text({:settings, :unreadable})}
  end

  def perform(_job), do: :ok

  defp release_when_on(user_uuid) do
    with true <- PhoenixKitSms.enabled?(),
         {:ok, uuid} <- UUID.normalize(user_uuid) do
      release(uuid)
    else
      _ -> :ok
    end
  end

  # ── the window ────────────────────────────────────────────────────────

  defp release(user_uuid) do
    now = DateTime.utc_now()
    window = Config.window()

    case Window.state(window, now) do
      :open -> take(user_uuid, now, :release)
      :closed -> postpone(user_uuid, window, now)
      {:invalid, _reason} -> :ok
    end
  end

  # The window closed again before the job ran: the next opening is the new time.
  defp postpone(user_uuid, window, now) do
    case Window.next_opening(window, now) do
      {:ok, at} ->
        until = %{at | microsecond: {elem(at.microsecond, 0), 6}}
        with :ok <- take(user_uuid, now, {:postpone, until}), do: schedule(user_uuid)

      {:invalid, _reason} ->
        :ok
    end
  end

  # ── taking the rows ───────────────────────────────────────────────────

  defp take(user_uuid, now, action) do
    repo = RepoHelper.repo()

    case repo.transaction(fn -> process_held(repo, user_uuid, now, action) end) do
      {:ok, changes} ->
        Enum.each(changes, fn {uuid, status} -> Messages.broadcast_status(uuid, status) end)
        :ok

      {:error, reason} ->
        {:error, failure_text(reason)}
    end
  end

  # What goes into `oban_jobs.errors`: the step and a short class, never the
  # reason itself (a changeset prints the number and the text).
  @doc false
  @spec failure_text(term()) :: String.t()
  def failure_text({step, reason}) when step in [:summary, :job, :lookup, :settings],
    do: "release failed: #{step} (#{error_class(reason)})"

  def failure_text(reason), do: "release failed: #{error_class(reason)}"

  defp error_class({:error, reason}), do: error_class(reason)
  defp error_class(%Ecto.Changeset{}), do: "invalid row"
  defp error_class(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_class(_reason), do: "error"

  defp process_held(repo, user_uuid, now, action) do
    rows =
      repo.all(
        from(m in Message,
          where: m.user_uuid == ^user_uuid and m.status == "held",
          order_by: [asc: m.inserted_at, asc: m.uuid],
          lock: "FOR UPDATE"
        )
      )

    {expired, fresh} = Enum.split_with(rows, &Held.stale?(&1, now))

    blocked =
      for row <- expired,
          {:ok, moved} <- [Held.expire(row, broadcast: false)],
          do: {moved.uuid, moved.status}

    blocked ++ process_fresh(repo, fresh, user_uuid, now, action)
  end

  defp process_fresh(repo, rows, _user_uuid, _now, {:postpone, until}) do
    ids = Enum.map(rows, & &1.uuid)
    repo.update_all(from(m in Message, where: m.uuid in ^ids), set: [hold_until: until])
    []
  end

  defp process_fresh(repo, rows, user_uuid, now, :release) do
    {notifications, others} = Enum.split_with(rows, &(&1.source == "notification"))

    Enum.flat_map(others, &release_row(&1, nil, now)) ++
      release_notifications(repo, notifications, user_uuid, now)
  end

  defp release_notifications(_repo, [], _user_uuid, _now), do: []

  defp release_notifications(repo, rows, user_uuid, now) do
    # A user who is gone ends the rows (`number_for(nil)` is `:none`); a lookup
    # that failed ends nothing: the whole release is rolled back and tried again.
    user =
      case Account.fetch(user_uuid) do
        {:ok, user} -> user
        :missing -> nil
        {:error, :lookup} -> repo.rollback({:lookup, :lookup})
      end

    number = Account.number_for(user)
    config = if user, do: Account.config(user), else: %{}

    {live, off} =
      Enum.split_with(rows, fn row ->
        match?({:ok, _}, number) and Account.message_routed?(config, row)
      end)

    blocked = Enum.flat_map(off, &block(&1, "turned_off"))

    case {number, live} do
      {{:ok, to}, [_ | _]} ->
        blocked ++ send_live(repo, live, user, user_uuid, to, now)

      _ ->
        blocked
    end
  end

  defp send_live(repo, live, user, user_uuid, number, now) do
    if length(live) >= Config.summary_threshold(),
      do: summarise(repo, live, user, user_uuid, number),
      else: Enum.flat_map(live, &release_row(&1, number, now))
  end

  defp summarise(repo, live, user, user_uuid, number) do
    count = live |> Enum.map(&(&1.summary_count || 1)) |> Enum.sum()
    locale = RecipientLocale.for_rendering(user)

    link = Paths.notifications_url(Locale.for_url(locale))
    body = count |> Summary.text(link, locale) |> Text.fit(link)

    opts = [
      source: "notification",
      respect_window: true,
      user_uuid: user_uuid,
      summary_count: count
    ]

    case PhoenixKitSms.send(number, body, opts) do
      {:ok, %Message{} = summary} ->
        merged =
          Enum.flat_map(live, fn row ->
            attrs = %{summary_uuid: summary.uuid, summary_count: count}
            move(row, "merged", attrs)
          end)

        [{summary.uuid, summary.status} | merged]

      {:error, reason} ->
        repo.rollback({:summary, reason})
    end
  end

  # ── one row ───────────────────────────────────────────────────────────

  # `number` is where it goes now (a notification: the person's current one);
  # `nil` leaves the row's own.
  defp release_row(row, number, now) do
    to = number || row.to

    case Gate.decide(%{row | to: to}, now) do
      :send -> queue(row, to, now)
      :logged -> move(row, "logged", %{to: to})
      {:blocked, code} -> move(row, "blocked", %{to: to, error_code: code})
      {:held, _until} -> []
    end
  end

  defp queue(row, to, now) do
    case move(row, "queued", %{to: to, queued_at: now}) do
      [{uuid, _status}] = moved ->
        case %{"message_uuid" => uuid} |> SendWorker.new() |> Oban.insert() do
          {:ok, _job} -> moved
          {:error, reason} -> RepoHelper.repo().rollback({:job, reason})
        end

      [] ->
        []
    end
  end

  defp block(row, code), do: move(row, "blocked", %{error_code: code})

  # Only a row that is still held moves; the broadcast is left to the commit.
  defp move(row, status, attrs) do
    case Messages.transition(row, status, attrs, from: "held", broadcast: false) do
      {:ok, moved} -> [{moved.uuid, moved.status}]
      {:noop, _current} -> []
    end
  end
end
