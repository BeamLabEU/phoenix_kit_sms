defmodule PhoenixKitSms.LocaleTest do
  use ExUnit.Case, async: true

  alias PhoenixKitSms.Locale

  test "a dialect is reduced to its base language, in lower case" do
    for {given, base} <- [
          {"uk", "uk"},
          {"uk-UA", "uk"},
          {"uk_UA", "uk"},
          {"UK", "uk"},
          {"De_at", "de"},
          {"fr-CA", "fr"},
          {"ru-RU", "ru"},
          {"et", "et"},
          {"pt-BR", "pt"}
        ] do
      assert Locale.base(given) == base
    end
  end

  test "URL locales keep regional variants and reject malformed or missing preferences" do
    assert Locale.for_url("FR_ca") == "fr-ca"
    assert Locale.for_url("zh-Hant-TW") == "zh-hant-tw"
    assert Locale.for_url("UK") == "uk"

    for locale <- [nil, :uk, "", "-UA", "fr/ca", "de?x", "en#anchor"] do
      assert Locale.for_url(locale) == "en"
    end
  end

  test "nothing, or an empty code, reads as English" do
    assert Locale.base(nil) == "en"
    assert Locale.base("") == "en"
    assert Locale.base("-UA") == "en"
    assert Locale.base(:uk) == "en"
  end

  test "every language the module ships resolves to a catalogue of its own, dialects included" do
    known = Gettext.known_locales(PhoenixKitSms.Gettext)
    assert length(known) >= 6

    for locale <- known, dialect <- ["#{locale}-XX", "#{String.upcase(locale)}_xx", locale] do
      assert Locale.base(dialect) == locale
      assert Locale.base(dialect) in known
    end
  end
end
