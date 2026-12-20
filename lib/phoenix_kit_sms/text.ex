defmodule PhoenixKitSms.Text do
  @moduledoc """
  The text of a message: its encoding and size in SMS parts, rendering a
  template, and fitting a text into the module's limits.

  ## Encoding and size

  A text is `:gsm7` when every character is in the GSM 03.38 basic set or its
  extension table (an extension character counts as two), otherwise `:ucs2`
  (counted in UTF-16 units: an emoji is two). One part holds 160 GSM-7 units or
  70 UCS-2 units. Longer texts use parts of 153 and 67. The estimate keeps
  escape sequences and UTF-16 surrogate pairs together within a part.

  ## Limits

  A message is at most `480` characters and at most `4` parts
  (GSM-7 612 / Unicode 268 characters); the lower limit applies (`fit/2`).
  """

  use Gettext, backend: PhoenixKitSms.Gettext

  alias PhoenixKitSms.Locale

  @max_chars 480
  @max_parts 4

  @gsm_basic ("@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡" <>
                "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà")
             |> String.to_charlist()
             |> MapSet.new()

  @gsm_extension "^{}\\[~]|€\f" |> String.to_charlist() |> MapSet.new()

  @separator_chars ":;,-–—|·•"
  @closers [")", "]", "}", ">", "\"", "'", "»", "“", "”", "’"]
  @link_end ~r/\A[#{Regex.escape(@separator_chars)}.!?]*(?:[\s\p{Z}]|\z)/u

  @doc "The encoding the text needs."
  @spec encoding(String.t()) :: :gsm7 | :ucs2
  def encoding(text) when is_binary(text) do
    if text |> codepoints() |> Enum.all?(&gsm_char?/1), do: :gsm7, else: :ucs2
  end

  @doc """
  Cleans a free-form text (an API body): format characters (zero-width, bidi)
  are dropped, control characters other than a line break — NUL included — and
  line/paragraph separators become spaces, the ends are trimmed. Line breaks stay
  (they are in the GSM-7 set and a message may use them).
  """
  @spec clean(String.t()) :: String.t()
  def clean(text) when is_binary(text) do
    text
    |> String.replace(~r/\p{Cf}/u, "")
    |> String.replace(~r/[\p{Cc}\p{Zl}\p{Zp}]/u, fn
      "\n" -> "\n"
      _ -> " "
    end)
    |> String.trim()
  end

  @doc "The number of SMS parts the text takes (at least one)."
  @spec segments(String.t()) :: pos_integer()
  def segments(text) when is_binary(text) do
    points = codepoints(text)
    gsm? = Enum.all?(points, &gsm_char?/1)
    {single, multi} = if gsm?, do: {160, 153}, else: {70, 67}

    {units, parts, _used} =
      Enum.reduce(points, {0, 1, 0}, fn point, {total, parts, used} ->
        width = units(point, gsm?)

        if used + width > multi,
          do: {total + width, parts + 1, width},
          else: {total + width, parts, used + width}
      end)

    if units <= single, do: 1, else: parts
  end

  @doc """
  Renders `template` with `vars` (string keys) in one pass: a placeholder is
  `{{name}}`, an unknown or empty one renders as nothing, and a value is never
  searched for placeholders again.

  The result is one clean line: control and format characters (zero-width,
  bidi overrides) are dropped or become spaces, and runs of spaces collapse.
  An empty value takes with it the separator the template put next to it
  (`"{{title}}: {{text}}"` with no title is `"text"`, with no text is `"title"`;
  `"{{a}}: {{b}}, {{c}}"` with no `b` is `"a: c"`) — and only that: the
  template's own bullets, a value's own dashes and colons, and words of the
  template are never touched.
  """
  @spec render(String.t(), %{optional(String.t()) => term()}) :: String.t()
  def render(template, vars) when is_binary(template) and is_map(vars) do
    {literals, names} = parse(template)
    values = Enum.map(names, &(vars |> Map.get(&1) |> to_text() |> clean_value()))

    literals
    |> Enum.map(&clean_value_keep_edges/1)
    |> assemble(values)
    |> collapse_spaces()
    |> String.normalize(:nfc)
  end

  @doc """
  Renders and fits a notification for preview or delivery. A link too long
  for an SMS is an empty value during rendering, so its template wrappers
  and separators disappear with it.
  """
  @spec render_fitted(String.t(), %{optional(String.t()) => term()}) :: String.t()
  def render_fitted(template, vars) do
    url = vars["url"] |> to_text() |> clean_value() |> String.normalize(:nfc)

    # The notification text can itself be a copy of the same URL.
    vars =
      if fits?(url) do
        vars
      else
        Map.reject(vars, fn {_key, value} -> value == vars["url"] end)
      end

    template |> render(vars) |> fit(url)
  end

  @doc """
  Cuts `text` to the module's limits (480 characters, 4 parts) when it needs it.

  `url` is the link inside the text. The link is never cut: when the text must
  be shortened and `url` occurs in it, the text before the link is shortened
  first (the link and what follows it stay), and when that is not enough the
  text after the link is cut instead, the text before it kept, so the link
  stays where it is. The cut is marked with `…`, or with `...` when the result
  stays GSM-7 (a Unicode ellipsis would turn the whole text into UCS-2 and cut
  the room to 268 characters). Only when the link alone does not fit is it
  removed (a prefix of an address can be another address) and the rest cut.
  If a message needs shortening and the link appears several times, the
  last copy stays and earlier copies are removed before cutting any text.
  """
  @spec fit(String.t(), String.t() | nil) :: String.t()
  def fit(text, url) when is_binary(text) do
    text = String.normalize(text, :nfc)
    url = if is_binary(url), do: String.normalize(url, :nfc), else: url

    cond do
      fits?(text) -> text
      is_binary(url) and url != "" and String.contains?(text, url) -> fit_around_url(text, url)
      true -> cut(text)
    end
  end

  @doc """
  A one-line note for the editor: characters, SMS parts and encoding, in
  `locale`.
  """
  @spec note(String.t(), String.t() | nil) :: String.t()
  def note(text, locale) when is_binary(text) do
    Gettext.with_locale(PhoenixKitSms.Gettext, Locale.base(locale), fn -> format_note(text) end)
  end

  @doc """
  The same note in the locale of the process (the signed-in person's own, as
  everything else on a page). For text shown to someone about text in another
  language: the editor of a notification's wording.
  """
  @spec note(String.t()) :: String.t()
  def note(text) when is_binary(text), do: note(text, Gettext.get_locale(PhoenixKitSms.Gettext))

  defp format_note(text) do
    encoding = if encoding(text) == :gsm7, do: "GSM-7", else: "Unicode"

    gettext("Characters: %{chars} · SMS: %{parts} (%{encoding})",
      chars: String.length(text),
      parts: segments(text),
      encoding: encoding
    )
  end

  # ── internals ─────────────────────────────────────────────────────────

  defp codepoints(text), do: for(<<c::utf8 <- String.normalize(text, :nfc)>>, do: c)

  defp gsm_char?(c), do: MapSet.member?(@gsm_basic, c) or MapSet.member?(@gsm_extension, c)

  defp units(point, true), do: if(MapSet.member?(@gsm_extension, point), do: 2, else: 1)
  defp units(point, false), do: if(point > 0xFFFF, do: 2, else: 1)

  defp fits?(text), do: String.length(text) <= @max_chars and segments(text) <= @max_parts

  defp to_text(nil), do: ""
  defp to_text(value) when is_binary(value), do: value
  defp to_text(value), do: to_string(value)

  # A value: format characters out, control characters to spaces, one line.
  defp clean_value(text) do
    text
    |> clean_value_keep_edges()
    |> collapse_spaces()
  end

  defp collapse_spaces(text) do
    text
    |> String.replace(~r/[\s\p{Z}]+/u, " ")
    |> String.trim()
  end

  # A piece of the template between placeholders keeps its edge spaces: they
  # separate it from the values around it.
  defp clean_value_keep_edges(text) do
    text
    |> String.replace(~r/\p{Cf}/u, "")
    |> String.replace(~r/[\p{Cc}\p{Zl}\p{Zp}]/u, " ")
  end

  # The template as the literals around its placeholders (one more than the
  # placeholders) and the placeholders' names.
  defp parse(template) do
    pieces = Regex.split(~r/\{\{\s*([A-Za-z0-9_.\-]+)\s*\}\}/, template, include_captures: true)

    {literals, names} =
      pieces
      |> Enum.with_index()
      |> Enum.split_with(fn {_piece, index} -> rem(index, 2) == 0 end)

    names =
      Enum.map(names, fn {placeholder, _} ->
        [_, name] = Regex.run(~r/\{\{\s*([A-Za-z0-9_.\-]+)\s*\}\}/, placeholder)
        name
      end)

    {Enum.map(literals, &elem(&1, 0)), names}
  end

  # Interleaves literals and values. An empty value (or a run of them with only
  # glue between) swallows the separator the template left next to it: at the
  # start the one after, at the end the one before, in the middle the weaker
  # of the two. A literal with words in it is never touched.
  defp assemble(literals, values) do
    lits = List.to_tuple(literals)
    vals = List.to_tuple(values)
    build(1, tuple_size(vals), lits, vals, elem(lits, 0), [])
  end

  # `current` is the literal in front of placeholder `i`.
  defp build(i, n, _lits, _vals, current, acc) when i > n,
    do: IO.iodata_to_binary(Enum.reverse([current | acc]))

  defp build(i, n, lits, vals, current, acc) do
    case elem(vals, i - 1) do
      "" ->
        last = empty_run_end(i, n, lits, vals)
        after_literal = elem(lits, last)
        merged = merge(current, after_literal, i == 1, last == n)
        build(last + 1, n, lits, vals, merged, acc)

      value ->
        build(i + 1, n, lits, vals, elem(lits, i), [value, current | acc])
    end
  end

  defp empty_run_end(j, n, lits, vals) when j < n do
    if elem(vals, j) == "" and glue?(elem(lits, j)),
      do: empty_run_end(j + 1, n, lits, vals),
      else: j
  end

  defp empty_run_end(j, _n, _lits, _vals), do: j

  # `first?`/`last?`: the empty run opens / closes the template.
  defp merge(before, after_literal, first?, last?) do
    {before, after_literal} = drop_wrapper(before, after_literal)
    merge_glue(before, after_literal, first? and before == "", last? and after_literal == "")
  end

  # An empty value between brackets or quotes takes them with it.
  defp drop_wrapper(before, after_literal) do
    with [opening] <- Regex.run(~r/[(\[{<"'«„“‘]\z/u, before),
         <<closer::utf8, rest::binary>> <- after_literal,
         true <- <<closer::utf8>> in @closers do
      {binary_part(before, 0, byte_size(before) - byte_size(opening)), rest}
    else
      _ -> {before, after_literal}
    end
  end

  defp merge_glue(_before, _after, true, true), do: ""

  defp merge_glue(before, after_literal, at_start, at_end) do
    cond do
      at_start and glue?(after_literal) -> ""
      at_end and glue?(before) -> ""
      glue?(before) and glue?(after_literal) -> stronger(before, after_literal)
      true -> before <> after_literal
    end
  end

  defp stronger(a, b), do: if(separator_in?(a) or not separator_in?(b), do: a, else: b)

  defp separator_in?(text), do: text |> String.graphemes() |> Enum.any?(&separator?/1)

  # Only spaces and separator punctuation (the empty string too).
  defp glue?(literal),
    do: literal |> String.graphemes() |> Enum.all?(&(separator?(&1) or &1 =~ ~r/\A[\s\p{Z}]\z/u))

  defp separator?(grapheme), do: String.contains?(@separator_chars, grapheme)

  defp descending(n), do: n..0//-1

  defp fit_around_url(text, url) do
    if fits?(url) do
      case String.split(text, url) do
        [before, after_url] -> keep_url(before, url, after_url)
        literals -> fit_copies(literals, url)
      end
    else
      text |> String.replace(url, "") |> collapse_spaces() |> fit(nil)
    end
  end

  # Only discard a complete copy. The same bytes may start a longer path,
  # query or fragment. Keep the final link in place while merging separators.
  defp fit_copies(literals, url) do
    {[_ | suffixes] = earlier, [after_url]} = Enum.split(literals, -1)
    values = Enum.map(suffixes, &if(link_end?(&1), do: "", else: url))

    if "" in values do
      assemble(literals, values ++ [url]) |> collapse_spaces() |> fit(url)
    else
      keep_url(Enum.join(earlier, url), url, after_url)
    end
  end

  defp link_end?(suffix), do: String.starts_with?(suffix, @closers) or suffix =~ @link_end

  # The link fits on its own: it stays whole, and the text around it gives way
  # — first the text before it, then the text after it.
  defp keep_url(before, url, after_url) do
    spacing = trailing_whitespace(before)
    head = before |> String.trim_trailing() |> String.slice(0, @max_chars)

    cut_before(head, spacing <> url <> after_url) ||
      cut_after(head, spacing <> url, after_url) ||
      cut_before(head, spacing <> url)
  end

  # Shorten the text before the link; `tail` (the link and its follow-up) stays.
  # A tail that alone is over the limit fits with no head at all: answered
  # without trying each length of the head over the whole (unbounded) tail.
  defp cut_before(head, tail) do
    if String.length(String.trim_leading(tail)) > @max_chars,
      do: nil,
      else: shorten_head(head, tail)
  end

  defp shorten_head(head, tail) do
    Enum.find_value(descending(String.length(head)), fn n ->
      candidate =
        case String.slice(head, 0, n) do
          "" -> String.trim_leading(tail)
          kept -> cut_with_mark(kept, tail)
        end

      if fits?(candidate), do: candidate
    end)
  end

  # Keep the text before the link and cut what follows it.
  defp cut_after(head, link, after_url) do
    base = head <> link
    rest = String.slice(after_url, 0, @max_chars)

    if fits?(base), do: longest_tail(base, rest)
  end

  defp longest_tail(base, rest) do
    Enum.find_value(descending(String.length(rest)), fn m ->
      candidate = base_with_tail(base, String.slice(rest, 0, m))
      if fits?(candidate), do: candidate
    end)
  end

  defp base_with_tail(base, tail) do
    case String.trim(tail) do
      "" -> base
      kept -> cut_with_mark(base <> " " <> kept, "")
    end
  end

  defp cut(text) do
    best =
      Enum.find_value(descending(min(@max_chars, String.length(text))), fn n ->
        candidate = cut_with_mark(String.slice(text, 0, n), "")
        if fits?(candidate), do: candidate
      end)

    best || ""
  end

  # `kept` + a mark + `tail`; the mark is `...` while the text stays GSM-7.
  defp cut_with_mark(kept, tail) do
    kept = String.trim_trailing(kept)
    plain = kept <> "..." <> tail

    if encoding(plain) == :gsm7, do: plain, else: kept <> "…" <> tail
  end

  defp trailing_whitespace(text) do
    case Regex.run(~r/[\s\p{Z}]*\z/u, text) do
      [ws] -> ws
      _ -> ""
    end
  end
end
