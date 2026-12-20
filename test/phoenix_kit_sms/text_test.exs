defmodule PhoenixKitSms.TextTest do
  use ExUnit.Case, async: true

  alias PhoenixKitSms.Text

  @url "https://x.y/z"

  describe "encoding/1 and segments/1" do
    test "plain Latin text is GSM-7" do
      assert Text.encoding("Tere") == :gsm7
      assert Text.segments("Tere") == 1
    end

    test "161 Latin characters are two segments, 160 are one" do
      assert Text.segments(String.duplicate("a", 160)) == 1
      assert Text.segments(String.duplicate("a", 161)) == 2
      assert Text.segments(String.duplicate("a", 306)) == 2
      assert Text.segments(String.duplicate("a", 307)) == 3
    end

    test "Cyrillic is UCS-2: 70 characters are one segment, 71 are two" do
      assert Text.encoding("Привет") == :ucs2
      assert Text.segments(String.duplicate("я", 70)) == 1
      assert Text.segments(String.duplicate("я", 71)) == 2
      assert Text.segments(String.duplicate("я", 134)) == 2
      assert Text.segments(String.duplicate("я", 135)) == 3
    end

    test "õ forces UCS-2, ä does not" do
      assert Text.encoding("õ") == :ucs2
      assert Text.encoding("ä") == :gsm7
      assert Text.encoding("Müük, äri, öö, ü") == :gsm7
    end

    test "extension characters count twice" do
      assert Text.encoding("€") == :gsm7
      assert Text.segments(String.duplicate("€", 80)) == 1
      assert Text.segments(String.duplicate("€", 81)) == 2
      assert Text.segments(String.duplicate("a", 159) <> "€") == 2
    end

    test "an emoji counts as two UCS-2 units" do
      assert Text.encoding("hi 😀") == :ucs2
      assert Text.segments(String.duplicate("😀", 35)) == 1
      assert Text.segments(String.duplicate("😀", 36)) == 2
    end

    test "a two-unit character stays whole across multipart boundaries" do
      for {character, per_part} <- [{"€", 76}, {"😀", 33}] do
        assert Text.segments(String.duplicate(character, 2 * per_part)) == 2
        assert Text.segments(String.duplicate(character, 2 * per_part + 1)) == 3
        long = String.duplicate(character, 4 * per_part + 1)
        assert Text.segments(long) == 5
        assert Text.segments(Text.fit(long, nil)) == 4
      end
    end

    test "an empty text is one segment" do
      assert Text.segments("") == 1
    end
  end

  describe "the GSM-7 tables" do
    @basic "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡" <>
             "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà"
    @extension "^{}\\[~]|€\f"

    test "every character of GSM 03.38's basic table is one unit" do
      for char <- String.graphemes(@basic) do
        assert Text.encoding(char) == :gsm7, inspect(char)
        assert Text.segments(String.duplicate(char, 160)) == 1, inspect(char)
        assert Text.segments(String.duplicate(char, 161)) == 2, inspect(char)
      end
    end

    test "every character of the extension table is GSM-7 and counts twice" do
      for char <- String.graphemes(@extension) do
        assert Text.encoding(char) == :gsm7, inspect(char)
        assert Text.segments(String.duplicate(char, 80)) == 1, inspect(char)
        assert Text.segments(String.duplicate(char, 81)) == 2, inspect(char)
      end
    end

    test "letters outside the tables make the text UCS-2" do
      for char <- ~w(õ Õ š ž Š Ž ç á í ó ú ê À ` ´ ’ – …) ++ ["\t", "\u200B"] do
        assert Text.encoding(char) == :ucs2, inspect(char)
      end
    end
  end

  describe "render/2" do
    @template "{{title}}: {{text}} {{url}}"

    test "an empty title leaves no dangling separator and newlines become spaces" do
      vars = %{"title" => "", "text" => "A\nB", "url" => @url}
      assert Text.render(@template, vars) == "A B #{@url}"
    end

    test "an empty text leaves single spaces" do
      vars = %{"title" => "Order", "text" => "", "url" => @url}
      assert Text.render(@template, vars) == "Order: #{@url}"
    end

    test "an empty url leaves no trailing space" do
      vars = %{"title" => "Order", "text" => "paid", "url" => ""}
      assert Text.render(@template, vars) == "Order: paid"
    end

    test "text and url empty leave the title without its colon" do
      vars = %{"title" => "Order", "text" => "", "url" => ""}
      assert Text.render(@template, vars) == "Order"
    end

    test "all values empty give an empty text" do
      assert Text.render(@template, %{"title" => "", "text" => "", "url" => ""}) == ""
      assert Text.render(@template, %{}) == ""
    end

    test "only the title and the url survive an empty text in a longer template" do
      vars = %{"title" => "A", "text" => "", "url" => @url}
      assert Text.render("{{title}}: {{text}}, {{url}}", vars) == "A: #{@url}"
    end

    test "the url keeps its own colon and slashes" do
      vars = %{"title" => "", "text" => "", "url" => "https://x.y/a:b/-"}
      assert Text.render(@template, vars) == "https://x.y/a:b/-"
    end

    test "control characters become spaces, runs collapse" do
      vars = %{"title" => "A\tB\r\nC\u0000D", "text" => "x   y", "url" => ""}
      assert Text.render(@template, vars) == "A B C D: x y"
    end

    test "values are substituted in one pass: a placeholder inside a value stays text" do
      vars = %{"title" => "{{url}}", "text" => "t", "url" => @url}
      assert Text.render(@template, vars) == "{{url}}: t #{@url}"
    end

    test "placeholders tolerate spaces and unknown names render empty" do
      assert Text.render("{{ title }} {{nope}}!", %{"title" => "Hi"}) == "Hi !"
    end

    test "a template without a url placeholder is fine" do
      assert Text.render("{{title}}", %{"title" => "Hi", "url" => @url}) == "Hi"
    end

    test "the result is NFC: a decomposed ä is the GSM-7 letter, not two characters" do
      decomposed = "a\u0308"
      rendered = Text.render("{{text}}", %{"text" => decomposed})
      assert rendered == "ä"
      assert Text.encoding(rendered) == :gsm7
      assert Text.fit(decomposed, nil) == "ä"
    end

    test "format characters (zero-width, bidi overrides) are removed" do
      vars = %{"title" => "Or\u200Bder", "text" => "\u202Egnidnap\uFEFF", "url" => ""}
      rendered = Text.render(@template, vars)
      assert rendered == "Order: gnidnap"
      assert Text.encoding(rendered) == :gsm7
    end

    test "a bullet or dash of the template itself is kept" do
      assert Text.render("• {{title}}", %{"title" => "Order"}) == "• Order"
      assert Text.render("- {{title}} {{text}}", %{"title" => "A", "text" => "B"}) == "- A B"
    end

    test "separators that belong to a value are not eaten" do
      vars = %{"title" => "Order -", "text" => "- ready", "url" => ""}
      assert Text.render(@template, vars) == "Order -: - ready"

      vars = %{"title" => "Price:", "text" => "- 5", "url" => ""}
      assert Text.render(@template, vars) == "Price:: - 5"
    end

    test "a bullet of the template with an empty value after it goes with the value" do
      assert Text.render("• {{title}}", %{"title" => ""}) == ""
    end

    test "an empty value in the middle takes one separator, not both" do
      vars = %{"title" => "A", "text" => "", "url" => "B"}
      assert Text.render("{{title}}: {{text}}, {{url}}", vars) == "A: B"
      assert Text.render("{{title}} - {{text}} - {{url}}", vars) == "A - B"
    end

    test "words of the template around an empty value stay" do
      vars = %{"title" => "Hi", "text" => ""}
      assert Text.render("{{title}} and {{text}} again", vars) == "Hi and again"
    end

    test "an empty value takes its brackets and quotes with it" do
      assert Text.render("{{a}} ({{b}})", %{"a" => "A", "b" => ""}) == "A"
      assert Text.render("{{a}} ({{b}})", %{"a" => "A", "b" => "B"}) == "A (B)"
      assert Text.render("{{a}}: \"{{b}}\" {{c}}", %{"a" => "A", "b" => "", "c" => "C"}) == "A: C"
      assert Text.render("({{b}}) {{a}}", %{"a" => "A", "b" => ""}) == "A"
    end

    test "variable names may contain dashes and dots" do
      assert Text.render("{{first-name}} {{a.b}}", %{"first-name" => "X", "a.b" => "Y"}) == "X Y"
    end

    test "non-string values are turned into text" do
      assert Text.render("{{text}}", %{"text" => 12}) == "12"
    end
  end

  describe "fit/2" do
    test "a text that fits is returned unchanged" do
      assert Text.fit("Short text #{@url}", @url) == "Short text #{@url}"
      assert Text.fit("Short text", nil) == "Short text"
      assert Text.fit("#{@url} - #{@url}", @url) == "#{@url} - #{@url}"
    end

    test "an overflowing text drops earlier copies before cutting around the last link" do
      url = "https://x.y/" <> String.duplicate("a", 250)
      assert Text.fit("Order: #{url} #{url} #{url} thanks", url) == "Order: #{url} thanks"
      assert Text.fit("#{url}, #{url}", url) == url

      result = Text.fit("See #{url} " <> String.duplicate("слово ", 100) <> url, url)
      assert String.ends_with?(result, url)
      refute String.replace(result, url, "") =~ "https"
      assert Text.segments(result) <= 4
      assert String.length(result) <= 480
    end

    test "a longer address with the same prefix is not a redundant copy" do
      longer = @url <> "/details"
      text = "#{longer} " <> String.duplicate("word ", 100) <> @url
      result = Text.fit(text, @url)
      assert String.starts_with?(result, longer <> " ")
      assert String.ends_with?(result, @url)
    end

    test "a long Cyrillic text keeps the whole url and shows it was cut" do
      body = String.duplicate("слово ", 100)
      result = Text.fit(body <> @url, @url)

      assert String.ends_with?(result, @url)
      assert result =~ "…"
      assert Text.segments(result) <= 4
      assert String.length(result) <= 480
    end

    test "a long Latin text stays GSM-7 and within 480 characters" do
      body = String.duplicate("word ", 120)
      result = Text.fit(body <> @url, @url)

      assert String.ends_with?(result, @url)
      assert Text.encoding(result) == :gsm7
      assert String.length(result) <= 480
      assert Text.segments(result) <= 4
      assert String.length(result) > 400
    end

    test "a long text without a url is cut with an ellipsis" do
      result = Text.fit(String.duplicate("слово ", 100), nil)

      assert String.ends_with?(result, "…")
      assert Text.segments(result) <= 4
      assert String.length(result) <= 480
    end

    test "a url that is not at the end is kept whole with what follows it" do
      text = String.duplicate("слово ", 100) <> @url <> " (ref 7)"
      result = Text.fit(text, @url)

      assert result =~ "#{@url} (ref 7)"
      assert result =~ "…"
      assert Text.segments(result) <= 4
    end

    test "a url that is not in the text is ignored" do
      result = Text.fit(String.duplicate("слово ", 100), "https://not.there/")
      assert Text.segments(result) <= 4
    end

    test "a url longer than the whole message is dropped, never cut" do
      url = "https://x.y/" <> String.duplicate("a", 500)
      result = Text.fit("Order paid " <> url, url)

      assert result == "Order paid"
      assert Text.fit(url, url) == ""

      assert Text.fit(String.duplicate("a", 490) <> " " <> url, url) ==
               String.duplicate("a", 477) <> "..."
    end

    test "the link first: it stays whole and the text after it is cut" do
      url = "https://x.y/abc"
      result = Text.fit(url <> " " <> String.duplicate("tail ", 150), url)

      assert String.starts_with?(result, url <> " tail")
      assert String.length(result) <= 480
      assert Text.segments(result) <= 4
      assert String.ends_with?(result, "...")
    end

    test "the link in the middle: it stays whole, the text before it is kept, the text after is cut" do
      url = "https://x.y/abc"
      result = Text.fit("See " <> url <> " " <> String.duplicate("слово ", 100), url)

      assert String.starts_with?(result, "See " <> url <> " слово")
      assert String.length(result) <= 268
      assert Text.segments(result) <= 4
      assert String.ends_with?(result, "…")
    end

    test "the link in the middle with a short tail: the text before it gives way" do
      url = "https://x.y/abc"
      result = Text.fit(String.duplicate("word ", 150) <> url <> " thanks", url)

      assert String.ends_with?(result, "... " <> url <> " thanks")
      assert String.length(result) <= 480
    end

    test "the link last: the text before it is shortened, the link whole" do
      url = "https://x.y/abc"
      result = Text.fit(String.duplicate("word ", 150) <> url, url)

      assert String.ends_with?(result, "... " <> url)
      assert String.length(result) <= 480
      assert Text.segments(result) <= 4
    end

    # Was seconds: every length of the text before the link was tried against
    # the whole text after it (core's message preview runs this on each keystroke).
    test "a long text on both sides of the link is cut at once" do
      url = "https://x.y/abc"
      text = String.duplicate("word ", 120) <> url <> " " <> String.duplicate("слово ", 20_000)

      {micros, result} = :timer.tc(fn -> Text.fit(text, url) end)

      assert result =~ url
      assert String.length(result) <= 480
      assert Text.segments(result) <= 4
      assert micros < 1_500_000, "took #{div(micros, 1000)} ms"
    end

    test "the link whole even when it fills most of the message" do
      url = "https://x.y/" <> String.duplicate("a", 440)
      result = Text.fit("Hi " <> url <> " " <> String.duplicate("z", 100), url)

      assert result =~ url
      assert String.length(result) <= 480
    end

    test "an emoji is never cut in half" do
      result = Text.fit(String.duplicate("😀", 400), nil)
      assert String.valid?(result)
      assert Text.segments(result) <= 4
    end
  end

  describe "note/2" do
    test "names characters, SMS count and encoding" do
      assert Text.note("Tere", "en") =~ "4"
      assert Text.note("Tere", "en") =~ "GSM-7"
      assert Text.note(String.duplicate("я", 71), "en") =~ "2"
      assert Text.note("Привет", "en") =~ "Unicode"
    end

    test "is translated" do
      assert Text.note("Tere", "et") != Text.note("Tere", "en")
      # with no locale given, the process's own
      Gettext.with_locale(PhoenixKitSms.Gettext, "et", fn ->
        assert Text.note("Tere") == Text.note("Tere", "et")
      end)

      assert Text.note("Tere", "ru") != Text.note("Tere", "en")
      assert Text.note("Tere", "et-EE") == Text.note("Tere", "et")
    end
  end

  describe "note/2 — the editor's line in the person's language" do
    test "each shipped language, a dialect reduced to its base" do
      for {locale, start} <- [
            {"en", "Characters: 5 · SMS: 1"},
            {"et", "Märke: 5 · SMS-e: 1"},
            {"ru", "Символов: 5 · SMS: 1"},
            {"uk", "Символів: 5 · SMS: 1"},
            {"uk-UA", "Символів: 5 · SMS: 1"},
            {"de", "Zeichen: 5 · SMS: 1"},
            {"de-AT", "Zeichen: 5 · SMS: 1"},
            {"fr", "Caractères : 5 · SMS : 1"},
            {"fr_CA", "Caractères : 5 · SMS : 1"}
          ] do
        assert Text.note("Hello", locale) =~ start, locale
      end
    end
  end
end
