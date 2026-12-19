defmodule PhoenixKitSms.GettextCatalogueTest do
  @moduledoc """
  Every string the extractor found has a translation in each shipped language,
  so a new string cannot ship half-translated. After adding or changing one:
  `mix gettext.extract --merge`, fill the new `msgstr` in every language but
  `en` (where it repeats the msgid), and clear every `#, fuzzy` the merge
  produced (Gettext ignores a fuzzy entry). A new language is
  `mix gettext.merge priv/gettext --locale <code>`, then its translations, then
  its code in `@locales` here.
  """
  use ExUnit.Case, async: true

  alias PhoenixKitSms.Text

  # Every shipped language but English, which has no translation to lack.
  @locales ~w(et ru uk de fr)

  # How many forms each language's `Plural-Forms` header declares.
  @nplurals %{"en" => 2, "et" => 2, "de" => 2, "fr" => 2, "ru" => 3, "uk" => 3}

  @po_dir "priv/gettext"
  @url "https://x.y/z"

  test "the shipped languages are the ones this suite checks" do
    assert Enum.sort(Gettext.known_locales(PhoenixKitSms.Gettext)) ==
             Enum.sort(["en" | @locales])
  end

  test "every extracted msgid resolves to a translation in every language" do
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

  describe "each .po file" do
    for locale <- ["en" | @locales] do
      test "#{locale}: the same msgids as the template, whole, not fuzzy, placeholders kept" do
        pot = messages("#{@po_dir}/default.pot")
        po = messages("#{@po_dir}/#{unquote(locale)}/LC_MESSAGES/default.po")

        assert po |> Enum.map(&msgid/1) |> Enum.sort() == pot |> Enum.map(&msgid/1) |> Enum.sort()
        # no obsolete (`#~`) entries and no fuzzy ones
        assert for(m <- po, m.obsolete, do: msgid(m)) == []
        assert for(m <- po, "fuzzy" in List.flatten(m.flags), do: msgid(m)) == []

        for message <- po, form <- forms(message) do
          assert form != "", "#{unquote(locale)}: empty msgstr for #{inspect(msgid(message))}"

          assert tokens(form) == tokens(english(message)),
                 "#{unquote(locale)}: placeholders or markup differ for #{inspect(msgid(message))}"
        end
      end

      test "#{locale}: the Plural-Forms header and every plural entry agree" do
        file = Expo.PO.parse_file!("#{@po_dir}/#{unquote(locale)}/LC_MESSAGES/default.po")
        assert plural_forms(file).nplurals == @nplurals[unquote(locale)]

        for %Expo.Message.Plural{msgstr: msgstr} = message <- file.messages do
          assert map_size(msgstr) == @nplurals[unquote(locale)],
                 "#{msgid(message)}: wrong number of forms"
        end
      end
    end

    test "French counts 0 and 1 as singular" do
      forms = plural_forms(Expo.PO.parse_file!("#{@po_dir}/fr/LC_MESSAGES/default.po"))
      assert Enum.map([0, 1, 2], &Expo.PluralForms.index(forms, &1)) == [0, 0, 1]
    end

    test "Ukrainian and Russian use the standard three Slavic forms" do
      for locale <- ~w(ru uk) do
        forms = plural_forms(Expo.PO.parse_file!("#{@po_dir}/#{locale}/LC_MESSAGES/default.po"))

        indexes =
          Map.new([1, 2, 5, 11, 21, 22, 25, 101], &{&1, Expo.PluralForms.index(forms, &1)})

        assert indexes == %{1 => 0, 2 => 1, 5 => 2, 11 => 2, 21 => 0, 22 => 1, 25 => 2, 101 => 0}
      end
    end
  end

  defp messages(path), do: Expo.PO.parse_file!(path).messages

  defp msgid(message), do: IO.iodata_to_binary(message.msgid)

  defp plural_forms(file) do
    [header | _] = Expo.Messages.get_header(file, "Plural-Forms")
    Expo.PluralForms.parse!(String.trim(header))
  end

  # Every translated text of an entry: one, or one per plural form.
  defp forms(%Expo.Message.Singular{msgstr: msgstr}), do: [IO.iodata_to_binary(msgstr)]

  defp forms(%Expo.Message.Plural{msgstr: msgstr}),
    do: Enum.map(msgstr, fn {_index, form} -> IO.iodata_to_binary(form) end)

  test "en repeats every msgid, so an English reader sees exactly the source text" do
    differing =
      for message <- messages("#{@po_dir}/en/LC_MESSAGES/default.po"),
          not english_entry?(message),
          do: msgid(message)

    assert differing == []
  end

  defp english_entry?(%Expo.Message.Singular{msgid: id, msgstr: str}),
    do: IO.iodata_to_binary(str) == IO.iodata_to_binary(id)

  defp english_entry?(%Expo.Message.Plural{} = m) do
    IO.iodata_to_binary(m.msgstr[0]) == IO.iodata_to_binary(m.msgid) and
      IO.iodata_to_binary(m.msgstr[1]) == IO.iodata_to_binary(m.msgid_plural)
  end

  describe "texts that go out as an SMS stay GSM-7" do
    # One part holds 160 GSM-7 characters but only 70 of any other. A stray `ç`,
    # `ê`, `«` or non-breaking space in a body halves that, and costs money.
    test "en, de and fr: the code, the summary, the test body and the four alerts" do
      for locale <- ~w(en de fr), {what, text} <- bodies(locale) ++ alerts(locale) do
        assert Text.encoding(text) == :gsm7, "#{locale} #{what}: #{inspect(text)}"
      end
    end

    test "et: the code, the summary and the test body (an alert may need õ)" do
      for {what, text} <- bodies("et") do
        assert Text.encoding(text) == :gsm7, "et #{what}: #{inspect(text)}"
      end
    end
  end

  # `{:ok, _}` only: a msgid the catalogue does not have comes back as
  # `{:default, msgid}`, the English text, which is GSM-7 and would pass. The
  # msgids below are copies of the ones in the code, so one that was reworded
  # there must fail here rather than leave its translations unchecked.
  defp lookup(locale, msgid, bindings \\ %{}) do
    {:ok, text} = PhoenixKitSms.Gettext.lgettext(locale, "default", nil, msgid, bindings)
    text
  end

  defp lookup_plural(locale, msgid, plural, n, bindings) do
    {:ok, text} =
      PhoenixKitSms.Gettext.lngettext(locale, "default", nil, msgid, plural, n, bindings)

    text
  end

  defp bodies(locale) do
    one = "You have %{count} new notification: %{url}"
    many = "You have %{count} new notifications: %{url}"

    [
      {"code", lookup(locale, "Your confirmation code: %{code}", %{code: "123456"})},
      {"summary, one", lookup_plural(locale, one, many, 1, %{count: 1, url: @url})},
      {"summary, many", lookup_plural(locale, one, many, 5, %{count: 5, url: @url})},
      {"test body", lookup(locale, "This is a test SMS from the site.")}
    ]
  end

  defp alerts(locale) do
    for msgid <- [
          "SMS to one number are not being sent: its daily limit was reached",
          "SMS are not being sent: the site's daily SMS limit was reached",
          "SMS are not being sent: there is no working SMS connection",
          "SMS are not being sent: the SMS provider refused a message (check the account)"
        ],
        do: {msgid, lookup(locale, msgid)}
  end

  # Every `%{name}` and markdown token of a text, repeats included, sorted (a
  # translation may move them): it must keep exactly the ones of the English
  # text.
  defp tokens(text) do
    ~r/%\{\w+\}|\*\*|`|\]\([^)]*\)|\[/
    |> Regex.scan(text)
    |> List.flatten()
    |> Enum.sort()
  end

  # The text whose tokens every translation must keep (a plural entry's
  # forms all carry the count).
  defp english(%Expo.Message.Singular{msgid: msgid}), do: IO.iodata_to_binary(msgid)
  defp english(%Expo.Message.Plural{msgid_plural: plural}), do: IO.iodata_to_binary(plural)

  test "the package ships its catalogue" do
    assert "priv" in Mix.Project.config()[:package][:files]
  end
end
