defmodule PhoenixKitSms.Providers.Connection do
  @moduledoc """
  What a send needs from the configured integration: the provider's module,
  its key, the integration's uuid, the sender and the decrypted `credentials`
  (the integration's data map, string keys, the Auth Token included).

  `credentials` is hidden from `inspect`, so a log line, a crash report or a
  stacktrace that prints this struct does not carry the secret.
  """

  @derive {Inspect, except: [:credentials]}
  @enforce_keys [:module, :provider, :credentials, :sender]
  defstruct [:module, :provider, :integration_uuid, :credentials, :sender]

  @type t :: %__MODULE__{
          module: module(),
          provider: String.t(),
          integration_uuid: String.t() | nil,
          credentials: map(),
          sender: String.t()
        }
end
