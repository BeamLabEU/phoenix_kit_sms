defmodule PhoenixKitSms.Web.SettingsForm do
  @moduledoc """
  The settings page's form, apart from the page: the values it shows, checking
  what comes back from it, and writing what changed.

  `parse/2` checks **every** value before `save/2` writes any: a crafted value
  (an unknown mode, a negative limit, a day 9, a time 25:00) is an error and
  nothing is stored. A key the form did not send stays as it is. Only the
  settings that really changed are written, so a save that changes nothing writes
  nothing.

  The allowlist is written with `history: false`: core's settings history keeps
  the old and the new value of every setting in the activity feed, and a list of
  phone numbers must not be there. The page writes its own entry that names the
  keys changed, never a value.
  """

  use Gettext, backend: PhoenixKitSms.Gettext

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.TimeZone
  alias PhoenixKitSms.{Config, Phone, UUID}

  @fields ~w(integration_uuid mode allowlist window_enabled days window_from window_to timezone
             limit_user_day limit_global_day retention_days summary_threshold)

  @max_allowlist 200

  @type changes :: %{atom() => term()}
  @type errors :: [{String.t(), String.t()}]

  @doc "The form's values as the current settings: a map with string keys and string values."
  @spec values() :: map()
  def values do
    %{
      "integration_uuid" => Config.integration_uuid() || "",
      "mode" => to_string(Config.mode()),
      "allowlist" => Enum.join(Config.allowlist(), "\n"),
      "window_enabled" => to_string(Config.get(:window_enabled)),
      "days" => Enum.map(Config.get(:window_days), &Integer.to_string/1),
      "window_from" => Config.get(:window_from),
      "window_to" => Config.get(:window_to),
      "timezone" => Config.get(:timezone) || "",
      "limit_user_day" => to_string(Config.limit_user_day()),
      "limit_global_day" => to_string(Config.limit_global_day()),
      "retention_days" => to_string(Config.retention_days()),
      "summary_threshold" => to_string(Config.summary_threshold())
    }
  end

  @doc """
  Checks the submitted values. `offered` is the list of connection uuids the page
  offered. Returns `{:ok, changes}` — only what differs from the current settings,
  as `%{key => value}` for `Config.put/3` — or `{:error, errors}` with the
  form field and a sentence for each, and `:timezone_required` among the
  fields when the window was switched on with no zone to count in.
  """
  @spec parse(term(), [String.t()]) :: {:ok, changes()} | {:error, errors()}
  def parse(params, offered) when is_map(params) do
    {typed, errors} =
      Enum.reduce(@fields, {%{}, []}, fn field, acc -> read_field(field, params, offered, acc) end)

    errors = Enum.reverse(errors) ++ cross_checks(typed)

    if errors == [],
      do: {:ok, typed |> Enum.reject(&same?/1) |> Map.new()},
      else: {:error, errors}
  end

  def parse(_params, _offered), do: {:error, [{"form", gettext("The form could not be read.")}]}

  # A field the form did not send stays as it is.
  defp read_field(field, params, offered, {typed, errors}) do
    case params do
      %{^field => raw} -> field |> read(raw, offered) |> record(field, typed, errors)
      _absent -> {typed, errors}
    end
  end

  defp record({:ok, key, value}, _field, typed, errors), do: {Map.put(typed, key, value), errors}
  defp record({:error, message}, field, typed, errors), do: {typed, [{field, message} | errors]}

  @doc """
  Writes the changes (from `parse/2`). `actor` is the signed-in user's uuid.
  Returns the keys written, or `{:error, key}` for the first that could not be (the
  values were checked before, so this is a database failure).
  """
  @spec save(changes(), String.t() | nil) :: {:ok, [atom()]} | {:error, atom()}
  def save(changes, actor) do
    changes
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, []}, fn {key, value}, {:ok, written} ->
      case Config.put(key, value, write_opts(key, actor)) do
        {:ok, _} -> {:cont, {:ok, [key | written]}}
        {:error, _reason} -> {:halt, {:error, key}}
      end
    end)
    |> case do
      {:ok, written} -> {:ok, Enum.reverse(written)}
      error -> error
    end
  end

  defp write_opts(:allowlist, _actor), do: [history: false]
  defp write_opts(_key, actor), do: [actor_uuid: actor, source: "settings"]

  # ── reading one field ─────────────────────────────────────────────────

  defp read("integration_uuid", raw, offered) when is_binary(raw) do
    cond do
      raw == "" ->
        {:ok, :integration_uuid, nil}

      match?({:ok, _}, UUID.normalize(raw)) and elem(UUID.normalize(raw), 1) in offered ->
        {:ok, :integration_uuid, elem(UUID.normalize(raw), 1)}

      true ->
        {:error, gettext("Choose one of the connections in the list.")}
    end
  end

  defp read("mode", raw, _offered) when is_binary(raw),
    do: checked(:mode, raw, gettext("Choose a mode."))

  defp read("allowlist", raw, _offered) when is_binary(raw), do: allowlist(raw)

  defp read("window_enabled", raw, _offered) when is_binary(raw),
    do: checked(:window_enabled, raw, gettext("Window on or off could not be read."))

  defp read("days", raw, _offered) when is_list(raw) do
    if Enum.all?(raw, &is_binary/1),
      do: days(raw),
      else: {:error, gettext("The value could not be read.")}
  end

  defp read("window_from", raw, _offered) when is_binary(raw), do: time(:window_from, raw)
  defp read("window_to", raw, _offered) when is_binary(raw), do: time(:window_to, raw)

  defp read("timezone", raw, _offered) when is_binary(raw) do
    case Config.check(:timezone, raw) do
      :ok -> {:ok, :timezone, if(raw == "", do: nil, else: raw)}
      {:error, _} -> {:error, gettext("Choose a time zone from the list.")}
    end
  end

  defp read("limit_user_day", raw, _offered) when is_binary(raw),
    do: integer(:limit_user_day, raw, 1)

  defp read("limit_global_day", raw, _offered) when is_binary(raw),
    do: integer(:limit_global_day, raw, 1)

  defp read("retention_days", raw, _offered) when is_binary(raw),
    do: integer(:retention_days, raw, 0)

  defp read("summary_threshold", raw, _offered) when is_binary(raw),
    do: integer(:summary_threshold, raw, 1)

  defp read(_field, _raw, _offered), do: {:error, gettext("The value could not be read.")}

  defp days(raw) do
    days = Enum.reject(raw, &(&1 == ""))
    empty = gettext("Choose at least one working day.")

    case Config.check(:window_days, days) do
      :ok ->
        {:ok, :window_days,
         days |> Enum.map(&(&1 |> String.trim() |> String.to_integer())) |> Enum.sort()}

      {:error, _} ->
        {:error, empty}
    end
  end

  defp checked(key, raw, message) do
    case Config.check(key, raw) do
      :ok -> {:ok, key, if(key == :window_enabled, do: raw == "true", else: raw)}
      {:error, _} -> {:error, message}
    end
  end

  defp time(key, raw) do
    case Config.check(key, raw) do
      :ok -> {:ok, key, canonical_time(raw)}
      {:error, _} -> {:error, gettext("Write the time as hours and minutes, like 09:00.")}
    end
  end

  defp canonical_time(raw) do
    [h, m] = raw |> String.trim() |> String.split(":")
    String.pad_leading(h, 2, "0") <> ":" <> m
  end

  defp integer(key, raw, min) do
    case Config.check(key, raw) do
      :ok -> {:ok, key, raw |> String.trim() |> String.to_integer()}
      {:error, _} -> {:error, number_message(min)}
    end
  end

  defp number_message(0), do: gettext("Write a whole number, 0 or more.")
  defp number_message(_min), do: gettext("Write a whole number, 1 or more.")

  # One number per line, or separated by commas or semicolons.
  defp allowlist(raw) do
    entries =
      raw
      |> String.split(~r/[\n\r,;]+/, trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if length(entries) > @max_allowlist do
      {:error, gettext("At most %{max} numbers.", max: @max_allowlist)}
    else
      case normalize_all(entries) do
        {:ok, numbers} -> {:ok, :allowlist, numbers |> Enum.reverse() |> Enum.uniq()}
        {:error, entry} -> {:error, invalid_number(entry)}
      end
    end
  end

  defp normalize_all(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case Phone.normalize(entry) do
        {:ok, number} -> {:cont, {:ok, [number | acc]}}
        {:error, _} -> {:halt, {:error, entry}}
      end
    end)
  end

  defp invalid_number(entry) do
    entry = String.slice(entry, 0, 40)

    gettext(
      "“%{number}” is not a number in international form. Write it with the country code, like +372 5555 1234.",
      number: entry
    )
  end

  # ── what only the whole form can say ──────────────────────────────────

  defp cross_checks(typed) do
    window_times(typed) ++ zone_required(typed)
  end

  defp window_times(typed) do
    from = Map.get(typed, :window_from, Config.get(:window_from))
    to = Map.get(typed, :window_to, Config.get(:window_to))

    if from < to,
      do: [],
      else: [{"window_to", gettext("The window must end after it starts.")}]
  end

  # R25: a window that is on needs a zone to count in; never "window off".
  defp zone_required(typed) do
    enabled = Map.get(typed, :window_enabled, Config.get(:window_enabled))

    zone =
      if Map.has_key?(typed, :timezone),
        do: typed.timezone || site_zone(),
        else: Config.get(:timezone)

    if enabled and is_nil(zone),
      do: [{"timezone", gettext("Choose a time zone before switching working hours on.")}],
      else: []
  end

  defp site_zone do
    zone = Settings.get_setting_cached("time_zone", "0")
    if TimeZone.identifier?(zone), do: zone
  end

  # ── what changed ──────────────────────────────────────────────────────

  defp same?({:allowlist, numbers}), do: numbers == Config.allowlist()
  defp same?({:integration_uuid, uuid}), do: uuid == Config.integration_uuid()
  defp same?({:mode, mode}), do: mode == to_string(Config.mode())
  defp same?({:timezone, zone}), do: zone == Config.get(:timezone)

  defp same?({:window_days, days}), do: days == Config.get(:window_days)
  defp same?({key, value}), do: value == Config.get(key)
end
