defmodule PhoenixKitSms.Config do
  @moduledoc """
  The module's settings (`phoenix_kit_settings`, module `"sms"`, keys `sms_*`)
  and their defaults. `sms_enabled` is the module switch (`PhoenixKitSms.enabled?/0`).

  | Key | Default |
  |---|---|
  | `sms_integration_uuid` | none — the connection used for sending (never "any connected one") |
  | `sms_mode` | `log_only` — `log_only`, `allowlist` or `live` |
  | `sms_allowlist` | `[]` — E.164 numbers allowed in `allowlist` mode (a JSON setting) |
  | `sms_window_enabled` | `true` — hold notification SMS outside the window |
  | `sms_window_days` | Monday to Friday (`1`–`7`, Monday = 1) |
  | `sms_window_from`, `sms_window_to` | `09:00`, `18:00` — local time |
  | `sms_timezone` | the site time zone when that is an IANA name, else none |
  | `sms_limit_user_day` | `20` — SMS per recipient number per rolling 24 h (1–10 000) |
  | `sms_limit_global_day` | `200` — SMS for the site per rolling 24 h (1–1 000 000) |
  | `sms_retention_days` | `90` — log retention, `0` keeps everything (0–3650) |
  | `sms_summary_threshold` | `2` — held messages for one person from which a summary replaces them (2–50) |

  `get(:enabled)` / `put(:enabled, boolean)` read and write the same
  `sms_enabled` flag as `PhoenixKitSms.enabled?/0`.

  Apart from these, `sms_alert_watchers` (a JSON setting, `{"uuids": […]}`) names
  the users told when SMS stop going out (`PhoenixKitSms.Alerts`); when it is
  empty or none of the chosen is active, every active Owner is told. It has its
  own functions: `alert_watchers/0`, `put_alert_watchers/2` and
  `remove_alert_watcher/1`.

  A stored value that cannot be read (a number that is not a number, a mode
  nobody knows) reads as the default; for the mode that is the safe `log_only`.
  Keys are written without the `sms_` prefix, as atoms or strings:
  `get(:mode)`, `put("mode", "live")`.
  """

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Settings
  alias PhoenixKit.Settings.{History, Queries}
  alias PhoenixKit.Utils.TimeZone
  alias PhoenixKitSms.{Phone, UUID}

  @module "sms"
  @watchers_key "sms_alert_watchers"
  @modes ~w(log_only allowlist live)

  @kinds %{
    enabled: :boolean,
    integration_uuid: :uuid,
    mode: :mode,
    allowlist: :allowlist,
    window_enabled: :boolean,
    window_days: :days,
    window_from: :time,
    window_to: :time,
    timezone: :timezone,
    limit_user_day: {:integer, 1, 10_000},
    limit_global_day: {:integer, 1, 1_000_000},
    retention_days: {:integer, 0, 3650},
    summary_threshold: {:integer, 2, 50}
  }

  @defaults %{
    enabled: false,
    integration_uuid: nil,
    mode: "log_only",
    allowlist: [],
    window_enabled: true,
    window_days: [1, 2, 3, 4, 5],
    window_from: "09:00",
    window_to: "18:00",
    limit_user_day: 20,
    limit_global_day: 200,
    retention_days: 90,
    summary_threshold: 2
  }

  @doc """
  The smallest and the largest value a numeric setting takes. A write outside is
  refused; a stored value above the largest reads as the largest, one below the
  smallest as the default.
  """
  @spec bounds(atom()) :: {integer(), integer()}
  def bounds(name) do
    {:integer, min, max} = Map.fetch!(@kinds, name)
    {min, max}
  end

  @doc "The setting keys this module owns, without the `sms_` prefix."
  @spec keys() :: [atom()]
  def keys, do: Map.keys(@kinds)

  @doc """
  The value of a setting, decoded (integers, booleans, a list of numbers or
  days, `"HH:MM"` strings) and defaulted. An unknown key is `nil`.
  """
  @spec get(atom() | String.t()) :: term()
  def get(key) do
    case normalize_key(key) do
      {:ok, name} -> read(name, Map.fetch!(@kinds, name))
      :error -> nil
    end
  end

  @doc """
  Writes a setting after checking it. `opts` go to `PhoenixKit.Settings` (for
  example `actor_uuid:`). The allowlist always skips value history, including
  the actor and source options that would require recording the numbers.
  Returns `{:ok, term}` or `{:error, reason}`:
  `:unknown_key`, `:invalid_mode`, `:invalid_uuid`, `:invalid_timezone`,
  `:invalid_days`, `:invalid_time`, `:invalid_boolean`, `:invalid_number`,
  `{:invalid_number, input}` for an allowlist entry.
  """
  @spec put(atom() | String.t(), term(), keyword()) :: {:ok, term()} | {:error, term()}
  def put(key, value, opts \\ []) do
    case normalize_key(key) do
      {:ok, name} ->
        with {:ok, stored} <- encode(Map.fetch!(@kinds, name), value) do
          write(name, stored, opts)
        end

      :error ->
        {:error, :unknown_key}
    end
  end

  @doc """
  Checks a value the way `put/3` would, writing nothing: `:ok`, or the same
  `{:error, reason}`. The settings page checks every field before it writes any.
  """
  @spec check(atom() | String.t(), term()) :: :ok | {:error, term()}
  def check(key, value) do
    case normalize_key(key) do
      {:ok, name} -> with {:ok, _stored} <- encode(Map.fetch!(@kinds, name), value), do: :ok
      :error -> {:error, :unknown_key}
    end
  end

  @doc """
  Whether the settings that decide if a person can be sent an SMS (the module's
  switch, the mode, the connection) can be read now. The getters answer their
  defaults (off, no connection) when they cannot, so a caller for which a failed
  read is not "not set up" asks this first.
  """
  @spec readable?() :: boolean()
  def readable? do
    Enum.all?([:enabled, :mode, :integration_uuid], fn name ->
      match?({:ok, _}, Settings.fetch_setting_cached(setting_key(name)))
    end)
  end

  @doc "The sending mode as an atom; anything unreadable is `:log_only`."
  @spec mode() :: :log_only | :allowlist | :live
  def mode do
    case get(:mode) do
      "allowlist" -> :allowlist
      "live" -> :live
      _ -> :log_only
    end
  end

  @doc "The numbers allowed in `allowlist` mode (E.164)."
  @spec allowlist() :: [String.t()]
  def allowlist, do: get(:allowlist)

  @doc "The uuid of the integration used for sending, or `nil`."
  @spec integration_uuid() :: String.t() | nil
  def integration_uuid, do: get(:integration_uuid)

  @doc "The working-hours window (see `PhoenixKitSms.Window`)."
  @spec window() :: PhoenixKitSms.Window.window()
  def window do
    %{
      enabled: get(:window_enabled),
      days: get(:window_days),
      from: time(get(:window_from), ~T[09:00:00]),
      to: time(get(:window_to), ~T[18:00:00]),
      timezone: get(:timezone)
    }
  end

  @spec limit_user_day() :: pos_integer()
  def limit_user_day, do: get(:limit_user_day)

  @spec limit_global_day() :: pos_integer()
  def limit_global_day, do: get(:limit_global_day)

  @spec retention_days() :: non_neg_integer()
  def retention_days, do: get(:retention_days)

  @doc "Reads the retention for cleanup without defaulting a failed read to 90 days."
  @spec fetch_retention_days() :: {:ok, non_neg_integer()} | :error
  def fetch_retention_days do
    with {:ok, value} <- Settings.fetch_setting_cached(setting_key(:retention_days)) do
      {:ok, decode_integer(:retention_days, value, @kinds.retention_days)}
    end
  end

  @spec summary_threshold() :: pos_integer()
  def summary_threshold, do: get(:summary_threshold)

  # ── the alert watchers ────────────────────────────────────────────────

  @doc """
  The uuids of the users chosen to be told when SMS stop going out
  (`sms_alert_watchers`). When it is empty or none of the chosen is active,
  every active Owner is told; that is decided where they are told
  (`PhoenixKitSms.Alerts.watchers/0`).
  """
  @spec alert_watchers() :: [String.t()]
  def alert_watchers,
    do: @watchers_key |> Settings.get_json_setting_cached(nil) |> watcher_uuids()

  @doc """
  Sets who is told when SMS stop going out: user uuids, repeats dropped.
  Anything that is not a uuid is `{:error, :invalid_uuid}` and nothing is
  written. `opts` go to `PhoenixKit.Settings`.
  """
  @spec put_alert_watchers([term()], keyword()) :: {:ok, term()} | {:error, term()}
  def put_alert_watchers(uuids, opts \\ []) when is_list(uuids) do
    cast = Enum.map(uuids, &UUID.normalize/1)

    if Enum.all?(cast, &match?({:ok, _}, &1)) do
      list = cast |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
      Settings.update_json_setting_with_module(@watchers_key, %{"uuids" => list}, @module, opts)
    else
      {:error, :invalid_uuid}
    end
  end

  @doc """
  Takes `user_uuid` out of `sms_alert_watchers`, reading and writing under the
  setting's row lock. The settings page saves without that lock (it checks, then
  writes), so a save at the very same moment can win and put the user back.
  `{:ok, :unchanged}` when it was not in the list.
  """
  @spec remove_alert_watcher(String.t()) :: {:ok, term()} | {:error, term()}
  def remove_alert_watcher(user_uuid) when is_binary(user_uuid) do
    repo = RepoHelper.repo()
    result = repo.transaction(fn -> take_off_watchers(repo, user_uuid) end)

    # The write dropped the cached value before this transaction committed; a
    # reader in between could have cached the old list again.
    if match?({:ok, %_{}}, result),
      do: PhoenixKit.Cache.invalidate_now(:settings, [@watchers_key])

    result
  end

  # Inside the transaction of `remove_alert_watcher/1`.
  defp take_off_watchers(repo, user_uuid) do
    stored = History.lock_current(@watchers_key)
    uuids = watcher_uuids(stored && stored.value_json)

    if user_uuid in uuids,
      do: write_watchers(repo, List.delete(uuids, user_uuid)),
      else: :unchanged
  end

  defp write_watchers(repo, uuids) do
    case put_alert_watchers(uuids) do
      {:ok, setting} -> setting
      {:error, reason} -> repo.rollback(reason)
    end
  end

  defp watcher_uuids(%{"uuids" => uuids}) when is_list(uuids) do
    for value <- uuids, {:ok, uuid} <- [UUID.normalize(value)], do: uuid
  end

  defp watcher_uuids(_none), do: []

  # ── reading ───────────────────────────────────────────────────────────

  defp read(:allowlist, :allowlist) do
    case Settings.get_json_setting_cached(setting_key(:allowlist), nil) do
      %{"numbers" => numbers} when is_list(numbers) -> Enum.filter(numbers, &is_binary/1)
      _ -> @defaults.allowlist
    end
  end

  defp read(:timezone, :timezone) do
    case raw(:timezone) do
      zone when is_binary(zone) -> if TimeZone.identifier?(zone), do: zone, else: site_zone()
      _ -> site_zone()
    end
  end

  defp read(name, :uuid) do
    with value when is_binary(value) <- raw(name),
         {:ok, uuid} <- UUID.normalize(value) do
      uuid
    else
      _ -> @defaults[name]
    end
  end

  defp read(name, :mode), do: pick(raw(name), @modes, @defaults[name])

  defp read(name, :boolean) do
    case raw(name) do
      "true" -> true
      "false" -> false
      _ -> @defaults[name]
    end
  end

  defp read(name, :days) do
    with value when is_binary(value) <- raw(name),
         {:ok, days} <- decode_days(value) do
      days
    else
      _ -> @defaults[name]
    end
  end

  defp read(name, :time) do
    case raw(name) do
      value when is_binary(value) ->
        if match?({:ok, _}, parse_time(value)), do: value, else: @defaults[name]

      _ ->
        @defaults[name]
    end
  end

  defp read(name, {:integer, _, _} = kind), do: decode_integer(name, raw(name), kind)

  defp decode_integer(name, value, {:integer, min, max}) do
    with true <- is_binary(value),
         {int, ""} when int >= min <- Integer.parse(String.trim(value)) do
      min(int, max)
    else
      _ -> @defaults[name]
    end
  end

  defp raw(name) do
    case Settings.get_setting_cached(setting_key(name), nil) do
      "" -> nil
      value -> value
    end
  end

  defp pick(value, allowed, default), do: if(value in allowed, do: value, else: default)

  defp site_zone do
    zone = Settings.get_setting_cached("time_zone", "0")
    if TimeZone.identifier?(zone), do: zone
  end

  defp time(value, default) do
    case parse_time(value) do
      {:ok, time} -> time
      :error -> default
    end
  end

  # ── writing ───────────────────────────────────────────────────────────

  defp write(:allowlist, numbers, opts) do
    Settings.update_json_setting_with_module(
      setting_key(:allowlist),
      %{"numbers" => numbers},
      @module,
      opts |> Keyword.drop([:actor_uuid, :source]) |> Keyword.put(:history, false)
    )
  end

  # Core refuses to create a row with an empty value, but clearing a key that
  # never had a row is already the state asked for: nothing to write.
  defp write(name, "", opts) do
    key = setting_key(name)

    case Queries.get_setting_by_key(key) do
      nil -> {:ok, :unchanged}
      _row -> Settings.update_setting_with_module(key, "", @module, opts)
    end
  end

  defp write(name, stored, opts) do
    Settings.update_setting_with_module(setting_key(name), stored, @module, opts)
  end

  defp encode(:uuid, value) when value in [nil, ""], do: {:ok, ""}

  defp encode(:uuid, value) when is_binary(value) do
    case UUID.normalize(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_uuid}
    end
  end

  defp encode(:uuid, _value), do: {:error, :invalid_uuid}

  defp encode(:mode, value) when is_atom(value) and value not in [nil, true, false],
    do: encode(:mode, Atom.to_string(value))

  defp encode(:mode, value) when is_binary(value) do
    if value in @modes, do: {:ok, value}, else: {:error, :invalid_mode}
  end

  defp encode(:mode, _value), do: {:error, :invalid_mode}

  defp encode(:boolean, value) when is_boolean(value), do: {:ok, to_string(value)}
  defp encode(:boolean, value) when value in ["true", "false"], do: {:ok, value}
  defp encode(:boolean, _value), do: {:error, :invalid_boolean}

  defp encode(:days, value) when is_list(value) do
    days = value |> Enum.map(&to_int/1) |> Enum.uniq() |> Enum.sort()

    if days != [] and Enum.all?(days, &(is_integer(&1) and &1 in 1..7)),
      do: {:ok, Enum.join(days, ",")},
      else: {:error, :invalid_days}
  end

  defp encode(:days, _value), do: {:error, :invalid_days}

  defp encode(:time, %Time{} = time), do: {:ok, Calendar.strftime(time, "%H:%M")}

  defp encode(:time, value) when is_binary(value) do
    case parse_time(value) do
      {:ok, time} -> {:ok, Calendar.strftime(time, "%H:%M")}
      :error -> {:error, :invalid_time}
    end
  end

  defp encode(:time, _value), do: {:error, :invalid_time}

  defp encode(:timezone, value) when value in [nil, ""], do: {:ok, ""}

  defp encode(:timezone, value) when is_binary(value) do
    if TimeZone.identifier?(value), do: {:ok, value}, else: {:error, :invalid_timezone}
  end

  defp encode(:timezone, _value), do: {:error, :invalid_timezone}

  defp encode({:integer, min, max}, value) do
    case to_int(value) do
      int when is_integer(int) and int >= min and int <= max -> {:ok, Integer.to_string(int)}
      _ -> {:error, :invalid_number}
    end
  end

  defp encode(:allowlist, value) when is_list(value) do
    value
    |> Enum.reduce_while({:ok, []}, fn input, {:ok, acc} ->
      case Phone.normalize(input) do
        {:ok, number} -> {:cont, {:ok, [number | acc]}}
        {:error, _} -> {:halt, {:error, {:invalid_number, input}}}
      end
    end)
    |> case do
      {:ok, numbers} -> {:ok, numbers |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp encode(:allowlist, _value), do: {:error, :invalid_number}

  # ── helpers ───────────────────────────────────────────────────────────

  defp setting_key(name), do: "sms_" <> Atom.to_string(name)

  defp normalize_key(key) when is_atom(key) and key not in [nil, true, false],
    do: normalize_key(Atom.to_string(key))

  defp normalize_key(key) when is_binary(key) do
    name = String.replace_prefix(key, "sms_", "")

    case Enum.find(Map.keys(@kinds), &(Atom.to_string(&1) == name)) do
      nil -> :error
      atom -> {:ok, atom}
    end
  end

  defp normalize_key(_key), do: :error

  defp to_int(value) when is_integer(value), do: value

  defp to_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp to_int(_value), do: nil

  defp decode_days(value) do
    days = value |> String.split(",", trim: true) |> Enum.map(&to_int/1)

    if days != [] and Enum.all?(days, &(is_integer(&1) and &1 in 1..7)),
      do: {:ok, days |> Enum.uniq() |> Enum.sort()},
      else: :error
  end

  defp parse_time(value) when is_binary(value) do
    case Regex.run(~r/\A(\d{1,2}):(\d{2})\z/, String.trim(value)) do
      [_, h, m] -> Time.new(String.to_integer(h), String.to_integer(m), 0)
      _ -> :error
    end
    |> case do
      {:ok, time} -> {:ok, time}
      _ -> :error
    end
  end

  defp parse_time(_value), do: :error
end
