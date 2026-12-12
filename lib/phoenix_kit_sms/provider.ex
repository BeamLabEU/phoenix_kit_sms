defmodule PhoenixKitSms.Provider do
  @moduledoc """
  What an SMS provider module implements: one module per provider key.

  `send/3` takes the message (a map or struct with `:to` and `:body`), the
  integration's credentials (the decrypted data map, string keys) and options
  (`:status_callback` — the URL the provider reports status to, absent when the
  site has no public address; `:verbatim` — `true` when only this exact text is
  of any use, as with a confirmation code, so a provider must not send another
  in its place). Its result:

    * `{:ok, %{provider_message_id: id, status: status, segments: n | nil}}` —
      the provider accepted the message; `status` is the provider's own word,
      `normalize_status/1` of the provider turns it into the module's.
    * `{:error, {:permanent, reason}}` — the provider refused it and a retry
      cannot help.
    * `{:error, {:transient, reason}}` or `{:error, {:transient, reason}, retry_ms}` —
      the provider provably did not accept it; retry (after `retry_ms`).
    * `{:error, {:unknown_outcome, reason}}` — the request may have left and
      been accepted (a timeout, a dropped connection, an answer that cannot
      be read). Never retried blindly: the status callback decides.

  A provider that sent one of its own fixed texts instead of `:body` (Twilio on
  a trial account) names it under `:trial_template`, in the `{:ok, …}` map or in
  the reason of an `:unknown_outcome`.

  A `reason` carries no credential and no response body beyond the provider's
  own error code and short message.
  """

  @type message :: %{
          required(:to) => String.t(),
          required(:body) => String.t(),
          optional(atom()) => term()
        }
  @type credentials :: %{optional(String.t()) => term()}
  @type reason :: term()

  @type send_ok :: %{
          required(:provider_message_id) => String.t(),
          required(:status) => String.t(),
          required(:segments) => pos_integer() | nil,
          optional(:error_code) => String.t(),
          optional(:trial_template) => String.t()
        }

  @type send_result ::
          {:ok, send_ok()}
          | {:error, {:permanent | :transient | :unknown_outcome, reason()}}
          | {:error, {:transient, reason()}, retry_ms :: pos_integer()}

  @type callback :: %{
          required(:provider_message_id) => String.t(),
          required(:status) => String.t(),
          required(:error_code) => String.t() | nil,
          optional(:provider_status) => String.t()
        }

  @callback send(message(), credentials(), keyword()) :: send_result()

  @doc "Whether a status callback really comes from the provider (signature check)."
  @callback verify_callback(
              url :: String.t(),
              params :: map(),
              headers :: [{String.t(), String.t()}] | map(),
              credentials()
            ) :: :ok | :error

  @doc "Reads a status callback; `:ignore` for one that carries no status."
  @callback parse_callback(params :: map()) :: {:ok, callback()} | :ignore

  @callback capability() :: atom()
  @callback provider_key() :: String.t()
end
