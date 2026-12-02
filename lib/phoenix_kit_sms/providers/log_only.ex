defmodule PhoenixKitSms.Providers.LogOnly do
  @moduledoc """
  A provider that sends nothing: `send/3` answers success with a local id.
  It is the default provider of the test suite, where no network call may
  happen. Real runs in `log_only` mode never reach a provider at all.
  """

  @behaviour PhoenixKitSms.Provider

  alias PhoenixKitSms.Text

  @impl true
  def send(%{body: body}, _credentials, _opts) do
    {:ok,
     %{
       provider_message_id: "LOG" <> Base.encode16(:crypto.strong_rand_bytes(8)),
       status: "sent",
       segments: Text.segments(body)
     }}
  end

  @impl true
  def verify_callback(_url, _params, _headers, _credentials), do: :error

  @impl true
  def parse_callback(_params), do: :ignore

  @impl true
  def capability, do: :sms_send

  @impl true
  def provider_key, do: "log_only"
end
