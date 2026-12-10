defmodule PhoenixKitSms.Web.WebhookController do
  @moduledoc """
  The provider's status callback.

  The request is checked before anything is written:

    1. the module is off → `200`, nothing read or written;
    2. the integration id in the path and the message id in the query must be
       UUIDs, the integration must exist (`PhoenixKitSms.Providers.fetch/2` with
       `any_status: true`: a connection whose last check failed still verifies —
       the provider does not redeliver), the site must have a public
       address (`PhoenixKitSms.CallbackUrl`) → otherwise `403`;
    3. the signature is verified with that integration's credentials over
       `conn.body_params` (the query string is already in the signed address)
       and the address **the module builds**, never the one the request came
       to → a bad or missing signature is `403`.

  Only then is the row looked up: an unknown message, one that belongs to
  another integration or whose provider id differs, and a callback without a
  status are `200` with nothing written. Otherwise the callback is stored as an
  event and may move the status (`PhoenixKitSms.Messages.record_callback/4`);
  number failures disable the affected channel and account failures alert the watchers.

  The request body, the signature and the numbers in it are never logged.
  """

  use Phoenix.Controller, formats: [:json]

  require Logger

  alias PhoenixKitSms.{Alerts, CallbackUrl, Messages, Providers, UUID}

  def twilio(conn, %{"integration_uuid" => integration}) do
    if PhoenixKitSms.enabled?() do
      conn |> Plug.Conn.fetch_query_params() |> handle(integration)
    else
      reply(conn, 200)
    end
  rescue
    exception ->
      Logger.error("[PhoenixKitSms] a status callback failed (#{inspect(exception.__struct__)})")
      reply(conn, 500)
  catch
    kind, _reason ->
      Logger.error("[PhoenixKitSms] a status callback failed (#{inspect(kind)})")
      reply(conn, 500)
  end

  defp handle(conn, integration) do
    with {:ok, integration} <- UUID.normalize(integration),
         {:ok, message_uuid} <- UUID.normalize(conn.query_params["message"]),
         {:ok, connection} <- Providers.fetch(integration, any_status: true),
         {:ok, url} <- CallbackUrl.for(message_uuid, integration),
         params when is_map(params) and not is_struct(params) <- conn.body_params,
         :ok <-
           connection.module.verify_callback(
             url,
             params,
             conn.req_headers,
             connection.credentials
           ) do
      process(conn, connection, integration, message_uuid, params)
    else
      _ -> reply(conn, 403)
    end
  end

  defp process(conn, connection, integration, message_uuid, params) do
    with {:ok, parsed} <- connection.module.parse_callback(params),
         %{} = row <- Messages.get(message_uuid),
         true <- row.integration_uuid == integration,
         true <- row.provider_message_id in [nil, parsed.provider_message_id] do
      case Messages.record_callback(row, parsed, params, provider: connection.provider) do
        {:ok, moved} -> handle_failure(moved, connection.module)
        _ -> :ok
      end
    end

    reply(conn, 200)
  end

  defp handle_failure(%{status: status, error_code: code} = row, module)
       when status in ~w(failed undelivered) do
    if function_exported?(module, :failure_kind, 1) do
      case module.failure_kind(code) do
        :number -> Messages.on_number_failure(row)
        :account -> Alerts.notice("account_failure")
        _ -> :ok
      end
    end
  end

  defp handle_failure(_row, _module), do: :ok

  defp reply(conn, status), do: Plug.Conn.send_resp(conn, status, "")
end
