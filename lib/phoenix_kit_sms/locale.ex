defmodule PhoenixKitSms.Locale do
  @moduledoc """
  Language codes for message text and recipient links.

  The catalogue is named by base language (`uk`, `de`, `fr`, `ru`, `et`, `en`),
  and Gettext does not reduce a dialect itself: `"uk-UA"` or `"de_AT"` would
  read as English. A text for a person (the confirmation code, the summary, a
  note) is therefore always looked up under the base language of their locale.

  `base/1` follows core's `PhoenixKit.Utils.RecipientLocale.global_locale/1`.
  Links use `for_url/1` so core can route regional variants separately.
  """

  alias PhoenixKit.Utils.RecipientLocale

  @doc """
  The base language of `locale`, lower-cased: `"uk"` for `"uk-UA"`, `"UK_ua"`
  and `"uk"`. `nil` and an empty string read as English; an unknown language is
  left as it is (Gettext then falls back to the msgid, which is English).
  """
  @spec base(String.t() | nil) :: String.t()
  def base(locale) when is_binary(locale), do: RecipientLocale.global_locale(locale)
  def base(_locale), do: "en"

  @doc """
  Keeps the dialect for core's router, which chooses the URL segment from
  the site's enabled languages. Core recognises a hyphen as the separator.
  `nil` or a malformed preference reads as English.
  """
  @spec for_url(String.t() | nil) :: String.t()
  def for_url(locale) when is_binary(locale) do
    if Regex.match?(~r/\A[a-zA-Z]{2,3}(?:[-_][a-zA-Z0-9]+)*\z/, locale),
      do: locale |> String.downcase() |> String.replace("_", "-"),
      else: "en"
  end

  def for_url(_locale), do: "en"
end
