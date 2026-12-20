defmodule PhoenixKitSms.Phone do
  @moduledoc """
  Phone numbers in E.164 form.

  The rule is deliberately strict: a number is accepted only when the country
  code is written (`+…`, or `00…` which becomes `+…`). A number without it is
  refused with `{:error, :no_country_code}` so the caller can ask for it; the
  module never guesses a country and uses no phone-number library.
  """

  @separators ~r/[\s\-()]/u
  @max_input 64

  @doc """
  Normalises `input` to E.164.

  Spaces, dashes and round brackets are removed (a bracketed `(0)` — the
  trunk prefix of `+44 (0) 20…` — makes the number invalid instead of
  silently becoming a digit). A `+` or `00` prefix is required; the number then has 8 to 15 digits and a country code that does not
  start with `0`.

      iex> PhoenixKitSms.Phone.normalize("+372 5555 1234")
      {:ok, "+37255551234"}

      iex> PhoenixKitSms.Phone.normalize("5555 1234")
      {:error, :no_country_code}
  """
  @spec normalize(term()) :: {:ok, String.t()} | {:error, :invalid | :no_country_code}
  def normalize(input) when is_binary(input) do
    cond do
      # No number is this long: refuse it before it is worked on.
      byte_size(input) > @max_input -> {:error, :invalid}
      not String.valid?(input) -> {:error, :invalid}
      # A trunk prefix written as "(0)" is not part of the number.
      Regex.match?(~r/\(\s*0\s*\)/u, input) -> {:error, :invalid}
      true -> input |> String.replace(@separators, "") |> classify()
    end
  end

  def normalize(_input), do: {:error, :invalid}

  defp classify("+" <> digits), do: check(digits)
  defp classify("00" <> digits), do: check(digits)

  defp classify(stripped) do
    if stripped =~ ~r/\A[0-9]+\z/, do: {:error, :no_country_code}, else: {:error, :invalid}
  end

  defp check(digits) do
    if digits =~ ~r/\A[1-9][0-9]{7,14}\z/, do: {:ok, "+" <> digits}, else: {:error, :invalid}
  end
end
