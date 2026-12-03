defmodule PhoenixKitSms.Providers.Twilio.Validator do
  @moduledoc """
  The connection check core's Integrations page runs ("Test Connection"):
  reads the account with the Account SID and Auth Token.

  The answer of that request carries the account's own Auth Token. The body is
  read for two things only — whether the account's `status` is `active`, and
  whether its `type` is `Trial` — and is never logged, stored or put in a
  message: the messages below are fixed texts.
  They are translated into the operator's locale, which core's probe sets on
  its own Gettext backend in the checking process.

  A trial account passes with a `:fact` that says its messages go out as a
  Twilio template. It is a notice for the operator only: sending does not read
  it (`PhoenixKitSms.Providers.Twilio` learns it from the refusal itself).
  """

  @behaviour PhoenixKit.Integrations.Validator

  use Gettext, backend: PhoenixKitSms.Gettext

  alias PhoenixKitSms.Providers.Twilio

  # Core cuts a probe off at 15 s; answer before that, in the module's words.
  @receive_timeout 10_000

  @doc false
  @spec receive_timeout() :: pos_integer()
  def receive_timeout, do: @receive_timeout

  @impl true
  def validate_connection(data) do
    locale = PhoenixKitWeb.Gettext |> Gettext.get_locale() |> base_locale()
    Gettext.with_locale(PhoenixKitSms.Gettext, locale, fn -> verdict(data) end)
  end

  defp verdict(data) when is_map(data) do
    case Twilio.account(data) do
      {:ok, sid, token} ->
        check(sid, token)

      {:error, _} ->
        {:error, gettext("Enter the Account SID (starts with AC) and the Auth Token")}
    end
  end

  defp verdict(_data), do: {:error, gettext("Enter the Account SID and the Auth Token")}

  defp check(sid, token) do
    options = [url: "/2010-04-01/Accounts/#{sid}.json", auth: {:basic, "#{sid}:#{token}"}]

    case Twilio.request(options, :get, @receive_timeout) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        account_status(body)

      {:ok, %Req.Response{status: 401}} ->
        {:error, gettext("Twilio refused the Account SID or the Auth Token")}

      {:ok, %Req.Response{status: 404}} ->
        {:error, gettext("Twilio does not know this Account SID")}

      {:ok, %Req.Response{status: status}} ->
        {:inconclusive, gettext("Twilio answered with HTTP %{status}", status: status)}

      {:error, _exception} ->
        {:inconclusive, gettext("Could not reach Twilio")}
    end
  end

  defp account_status(%{"status" => status}) when is_binary(status) and status != "active",
    do: {:error, gettext("The Twilio account is not active")}

  defp account_status(%{"type" => "Trial"}),
    do:
      {:ok, %{fact: gettext("Trial account: a Twilio template is sent instead of your own text")}}

  defp account_status(_body), do: :ok

  defp base_locale(locale) when is_binary(locale), do: locale |> String.split(["-", "_"]) |> hd()
  defp base_locale(_locale), do: "en"
end
