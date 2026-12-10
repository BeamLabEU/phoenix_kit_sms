defmodule PhoenixKitSms.GettextCatalogueTest do
  @moduledoc """
  Every string the extractor found has a translation in each shipped language,
  so a new string cannot ship half-translated. After adding or changing one:
  `mix gettext.extract --merge`, fill the new `msgstr` in `et` and `ru` (`en`
  stays empty: the msgid is the English text), and clear every `#, fuzzy` the
  merge produced (Gettext ignores a fuzzy entry).
  """
  use ExUnit.Case, async: true

  @locales ~w(et ru)

  test "every extracted msgid resolves to a translation in et and ru" do
    backend = PhoenixKitSms.Gettext
    messages = Expo.PO.parse_file!("priv/gettext/default.pot").messages
    assert length(messages) > 100

    untranslated =
      for locale <- @locales, message <- messages, reduce: [] do
        acc ->
          msgid = IO.iodata_to_binary(message.msgid)

          result =
            case message do
              %Expo.Message.Plural{msgid_plural: plural} ->
                plural = IO.iodata_to_binary(plural)
                backend.lngettext(locale, "default", nil, msgid, plural, 5, %{})

              %Expo.Message.Singular{} ->
                backend.lgettext(locale, "default", nil, msgid, %{})
            end

          # `{:default, _}` is no translation: an empty msgstr, or a fuzzy one.
          if match?({:default, _}, result), do: [{locale, msgid} | acc], else: acc
      end

    assert untranslated == []
  end

  test "the package ships its catalogue" do
    assert "priv" in Mix.Project.config()[:package][:files]
  end
end
