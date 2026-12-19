defmodule PhoenixKitSms.Locale do
  @moduledoc """
  The language code this module's Gettext backend is given.

  The catalogue is named by base language (`uk`, `de`, `fr`, `ru`, `et`, `en`),
  and Gettext does not reduce a dialect itself: `"uk-UA"` or `"de_AT"` would
  read as English. A text for a person (the confirmation code, the summary, a
  note) is therefore always looked up under the base language of their locale.

  This is core's `PhoenixKit.Utils.RecipientLocale.global_locale/1` (the locale
  the web installs for module backends) plus a `nil`: the release job and the
  settings check have no locale of their own.
  """

  @fallback "en"

  @doc """
  The base language of `locale`, lower-cased: `"uk"` for `"uk-UA"`, `"UK_ua"`
  and `"uk"`. `nil` and an empty string read as English; an unknown language is
  left as it is (Gettext then falls back to the msgid, which is English).
  """
  @spec base(String.t() | nil) :: String.t()
  def base(locale) when is_binary(locale) do
    case locale |> String.split(["-", "_"]) |> hd() |> String.downcase() do
      "" -> @fallback
      base -> base
    end
  end

  def base(_locale), do: @fallback
end
