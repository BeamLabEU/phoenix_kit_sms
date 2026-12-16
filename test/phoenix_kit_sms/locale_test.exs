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
