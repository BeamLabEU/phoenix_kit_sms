defmodule PhoenixKitSms.Providers do
  @moduledoc """
  Provider lookup: from a provider key to the module that speaks to it, and
  from the configured integration to what a send needs.
  """

  alias PhoenixKit.Integrations
  alias PhoenixKitSms.Providers.{Connection, LogOnly, Twilio}
  alias PhoenixKitSms.UUID

  @modules %{"twilio" => Twilio, "log_only" => LogOnly}

  @doc "The module for a provider key, or `nil`."
  @spec module(term()) :: module() | nil
  def module(key) when is_binary(key), do: Map.get(@modules, key)
  def module(_key), do: nil

  @doc """
  The usable connection behind an integration uuid, as a
  `PhoenixKitSms.Providers.Connection` (its credentials do not show in
  `inspect`).

  Credentials are read as the site's own (`owner: :system`). Core calls a
  connection that is saved with every required field "having credentials"
  even when its last check failed, so the status is read here: only a
  connection that is `connected` (checked) or `configured` (saved, not
  checked yet) is used; one in `error` or `disconnected` state, one of a
  provider this module has no code for, a deleted one, and anything that is
  not a UUID (a bare name would be looked up by name) is `{:error, :no_connection}`.
  """
  @spec fetch(term()) :: {:ok, Connection.t()} | {:error, :no_connection}
  def fetch(uuid) do
    with {:ok, uuid} <- UUID.normalize(uuid),
         {:ok, %{"provider" => provider, "status" => status} = data} <-
           Integrations.get_credentials(uuid, owner: :system),
         true <- status in ["connected", "configured"],
         module when not is_nil(module) <- module(provider),
         sender when is_binary(sender) and sender != "" <- data["sender"] do
      {:ok,
       %Connection{
         module: module,
         provider: provider,
         integration_uuid: uuid,
         sender: sender,
         credentials: data
       }}
    else
      _ -> {:error, :no_connection}
    end
  end
end
