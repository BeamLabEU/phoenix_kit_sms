defmodule PhoenixKitSms.UUID do
  @moduledoc """
  A strict check for the text form of a UUID.

  `Ecto.UUID.cast/1` (and `PhoenixKit.Utils.UUID.valid?/1` built on it) also
  accepts any 16-byte binary as a raw UUID, so a 16-character name such as
  `"twilio:Test line"` passes. Anything that goes into a lookup or a setting
  goes through here first: only the 36-character hyphenated form is a UUID.
  """

  @pattern ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

  @doc "Whether `value` is a UUID in its hyphenated text form."
  @spec valid?(term()) :: boolean()
  def valid?(value) when is_binary(value), do: Regex.match?(@pattern, value)
  def valid?(_value), do: false

  @doc "The lower-case form of a valid UUID, else `:error`."
  @spec normalize(term()) :: {:ok, String.t()} | :error
  def normalize(value) do
    if valid?(value), do: {:ok, String.downcase(value)}, else: :error
  end
end
