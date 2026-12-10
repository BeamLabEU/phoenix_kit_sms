defmodule PhoenixKitSms.CallbackUrl do
  @moduledoc """
  The address a provider reports a message's status to.

  It is built from the site's own address (`PhoenixKit.Utils.Routes.url/2`, no
  locale segment) — never from an incoming request — so the address the module
  gives the provider and the one it verifies the signature against are one
  string, behind any proxy:

      <site>/<prefix>/webhooks/sms/twilio/<integration_uuid>?message=<message_uuid>

  The message's own uuid rides in the query, so a callback that arrives before
  the provider's id is stored still finds its row.

  A provider can reach only a public address. The address is "public" when it
  is `https` and the host is not `localhost`, a single-label name, `.local`,
  `.test`, `.localhost`, or an address in a loopback, private, link-local,
  unspecified or unique-local range (IPv4 `127/8`, `10/8`, `172.16/12`,
  `192.168/16`, `169.254/16`, `0/8`; IPv6 `::1`, `::`, `fc00::/7`, `fe80::/10`,
  IPv4-mapped ones judged as IPv4). Otherwise there is no address
  (`:not_public`): no callback is requested, the message stays `sent`, and the
  settings page says so.
  """

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitSms.Schemas.Message
  alias PhoenixKitSms.UUID

  @doc "The path (without host) a provider's callbacks for an integration go to."
  @spec path(String.t()) :: String.t()
  def path(integration_uuid), do: "/webhooks/sms/twilio/" <> integration_uuid

  @doc """
  The status-callback address for a message (a row or its uuid) sent through
  an integration, or `:not_public`.
  """
  @spec for(Message.t() | String.t(), String.t()) :: {:ok, String.t()} | :not_public
  def for(%Message{uuid: uuid}, integration_uuid), do: __MODULE__.for(uuid, integration_uuid)

  def for(message_uuid, integration_uuid) do
    with {:ok, message_uuid} <- UUID.normalize(message_uuid),
         {:ok, integration_uuid} <- UUID.normalize(integration_uuid),
         url = Routes.url(path(integration_uuid), locale: :none),
         true <- public?(url) do
      {:ok, url <> "?" <> URI.encode_query(%{"message" => message_uuid})}
    else
      _ -> :not_public
    end
  end

  @doc "Whether a URL is one a provider on the internet can reach."
  @spec public?(String.t()) :: boolean()
  def public?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        public_host?(host |> String.downcase() |> String.trim_trailing("."))

      _ ->
        false
    end
  end

  def public?(_url), do: false

  defp public_host?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} -> public_address?(address)
      {:error, _} -> public_name?(host)
    end
  end

  defp public_name?(host) do
    String.contains?(host, ".") and
      host != "localhost" and
      not Enum.any?(~w(.local .test .localhost), &String.ends_with?(host, &1))
  end

  defp public_address?({a, b, _c, _d}) do
    not (a in [0, 10, 127] or
           (a == 169 and b == 254) or
           (a == 172 and b in 16..31) or
           (a == 192 and b == 168))
  end

  # IPv4-mapped (::ffff:a.b.c.d) is judged as the IPv4 address it carries.
  defp public_address?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}) do
    public_address?({div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)})
  end

  defp public_address?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp public_address?({0, 0, 0, 0, 0, 0, 0, 1}), do: false

  defp public_address?({first, _, _, _, _, _, _, _}) do
    # fc00::/7 (unique local) and fe80::/10 (link-local)
    not (first in 0xFC00..0xFDFF or first in 0xFE80..0xFEBF)
  end
end
