defmodule PhoenixKitSms.Health do
  @moduledoc """
  Checks of the setup around the module that the settings page turns into
  banners: whether the host's Oban runs the module's queue, whether core can give
  a notification a source id (duplicate protection), whether the working window
  has a time zone, and what the chosen connection is.

  None of them writes anything or raises.
  """

  alias PhoenixKitSms.{Config, Providers}

  @doc """
  Whether the host's Oban runs queues but not the module's: rows would sit in
  `queued` with nothing to send them. A node that runs no queues at all (a web
  node, a test) is missing nothing — core's own rule (`PhoenixKit.ObanQueues.missing/2`).
  When Oban is not running or core does not know the rule, it is `false`.
  """
  @spec queue_missing?() :: boolean()
  def queue_missing? do
    if Code.ensure_loaded?(PhoenixKit.ObanQueues) and
         function_exported?(PhoenixKit.ObanQueues, :missing, 2) do
      queue_missing?(Oban.config().queues)
    else
      false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc false
  @spec queue_missing?(keyword()) :: boolean()
  def queue_missing?(queues) do
    declared =
      for {name, limit} <- PhoenixKitSms.oban_queues(),
          do: %{name: name, limit: limit, kind: nil, owner: PhoenixKitSms}

    PhoenixKit.ObanQueues.missing([queues: queues], declared) != []
  end

  @doc """
  Whether the running core gives a notification channel the id of what caused it
  (`source_uuid`), which the module's duplicate protection needs. A core that has
  `Channels.shown/0` has it.
  """
  @spec core_dedup?(module()) :: boolean()
  def core_dedup?(channels \\ PhoenixKit.Notifications.Channels) do
    Code.ensure_loaded?(channels) and function_exported?(channels, :shown, 0)
  end

  @doc "Whether the working window is on but has no valid time zone to count in."
  @spec timezone_missing?() :: boolean()
  def timezone_missing? do
    window = Config.window()
    window.enabled and is_nil(window.timezone)
  end

  @doc """
  The state of the chosen connection, given the connections the page lists
  (`%{uuid, status, …}`): `:ok` (usable by the send path), `:none` (nothing
  chosen) or `{:unusable, status}` — `status` is the connection's own
  (`"error"`, `"disconnected"`, …), `nil` when it is gone.
  """
  @spec connection_state([map()]) :: :ok | :none | {:unusable, String.t() | nil}
  def connection_state(connections) do
    case Config.integration_uuid() do
      nil ->
        :none

      uuid ->
        case Providers.fetch(uuid) do
          {:ok, _connection} ->
            :ok

          {:error, :no_connection} ->
            {:unusable, Enum.find_value(connections, &(&1.uuid == uuid && &1.status))}
        end
    end
  end
end
