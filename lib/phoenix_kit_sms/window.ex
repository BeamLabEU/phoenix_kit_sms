defmodule PhoenixKitSms.Window do
  @moduledoc """
  The working-hours window: when a notification SMS may go out.

  A window is the map `PhoenixKitSms.Config.window/0` returns:
  `%{enabled: boolean, days: [1..7], from: Time.t(), to: Time.t(), timezone: String.t() | nil}`,
  days numbered Monday = 1. The window is half-open, `[from, to)`, in the
  local time of `timezone`. A disabled window is always open.

  It fails closed. `state/2` is the full answer, and a bad configuration is
  never `:open`:

    * `{:invalid, :no_timezone}` — the window is on and `timezone` is not an
      IANA zone (the legacy offsets `"0"`, `"2"` are not zones);
    * `{:invalid, :invalid_window}` — no days, a day outside 1–7, or
      `from >= to`: the window could never open.

  `open?/2` is a plain boolean for places that only ask "may it go now":
  `true` only for `:open`. Callers that must tell "closed" from "broken" (the
  first holds with a release time, the second without one) use `state/2`.
  Daylight saving is the time-zone helper's: an opening time that does not
  exist on a clock change resolves to the instant the clocks jump to, and one
  that happens twice resolves to the pass that is still ahead.
  """

  alias PhoenixKit.Utils.TimeZone

  @type window :: %{
          enabled: boolean(),
          days: [integer()],
          from: Time.t(),
          to: Time.t(),
          timezone: String.t() | nil
        }

  @type invalid :: {:invalid, :no_timezone | :invalid_window}

  @doc "Whether `now` (UTC) is inside the window, closed, or the window is unusable."
  @spec state(window(), DateTime.t()) :: :open | :closed | invalid()
  def state(%{enabled: false}, %DateTime{}), do: :open

  def state(%{enabled: true} = window, %DateTime{} = now) do
    case usable(window) do
      :ok ->
        local = TimeZone.shift(now, window.timezone)
        if inside?(window, local), do: :open, else: :closed

      reason ->
        {:invalid, reason}
    end
  end

  @doc "`true` only when `state/2` is `:open`."
  @spec open?(window(), DateTime.t()) :: boolean()
  def open?(window, now), do: state(window, now) == :open

  @doc """
  The first instant (UTC) at or after `now` at which the window is open; when it
  is open now (or disabled), `now` itself. Otherwise always later than `now`.
  """
  @spec next_opening(window(), DateTime.t()) :: {:ok, DateTime.t()} | invalid()
  def next_opening(%{enabled: false}, %DateTime{} = now), do: {:ok, now}

  def next_opening(%{enabled: true} = window, %DateTime{} = now) do
    case usable(window) do
      :ok ->
        local = TimeZone.shift(now, window.timezone)

        if inside?(window, local),
          do: {:ok, now},
          else: find_opening(window, DateTime.to_date(local), now, 0)

      reason ->
        {:invalid, reason}
    end
  end

  # ── internals ─────────────────────────────────────────────────────────

  defp usable(%{timezone: zone, days: days, from: from, to: to}) do
    cond do
      not TimeZone.identifier?(zone) -> :no_timezone
      not valid_days?(days) or Time.compare(from, to) != :lt -> :invalid_window
      true -> :ok
    end
  end

  defp valid_days?([_ | _] = days), do: Enum.all?(days, &(is_integer(&1) and &1 in 1..7))
  defp valid_days?(_days), do: false

  defp inside?(window, local) do
    Date.day_of_week(local) in window.days and
      Time.compare(DateTime.to_time(local), window.from) != :lt and
      Time.compare(DateTime.to_time(local), window.to) == :lt
  end

  # A week and a day cover every weekday once: an opening is found by then.
  defp find_opening(_window, _today, _now, offset) when offset > 7,
    do: {:invalid, :invalid_window}

  defp find_opening(window, today, now, offset) do
    date = Date.add(today, offset)

    with true <- Date.day_of_week(date) in window.days,
         {:ok, at} <- opening_after(NaiveDateTime.new!(date, window.from), window.timezone, now) do
      {:ok, at}
    else
      _ -> find_opening(window, today, now, offset + 1)
    end
  end

  # The wall time `naive` as a UTC instant after `now`: an ambiguous wall time
  # (the repeated hour) is tried at both passes; none ahead is `:past`.
  defp opening_after(naive, zone, now) do
    candidates =
      case DateTime.from_naive(naive, zone, TimeZone.database()) do
        {:ambiguous, first, second} -> [first, second]
        {:ok, one} -> [one]
        {:gap, _before, after_gap} -> [after_gap]
        {:error, _reason} -> []
      end

    candidates
    |> Enum.map(&DateTime.shift_zone!(&1, "Etc/UTC", TimeZone.database()))
    |> Enum.find(&(DateTime.compare(&1, now) == :gt))
    |> case do
      nil -> :past
      at -> {:ok, at}
    end
  end
end
