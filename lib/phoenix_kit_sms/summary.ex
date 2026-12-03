defmodule PhoenixKitSms.Summary do
  @moduledoc """
  The text of the one SMS that replaces several held messages: how many new
  notifications there are, and where to read them.

  It is written in the **recipient's** language, whatever language the process
  that builds it runs in (the release job has none of its own): the language is
  installed for this module's Gettext backend for the duration of the call
  only. The count takes the plural forms of the language (English and
  Estonian two, Russian three).
  """

  use Gettext, backend: PhoenixKitSms.Gettext

  @doc """
  `"You have 3 new notifications: <url>"` in `locale` (a code such as `"ru"` or
  `"ru-RU"`; `nil` or an unknown one reads as English).
  """
  @spec text(pos_integer(), String.t(), String.t() | nil) :: String.t()
  def text(count, url, locale) when is_integer(count) and count > 0 and is_binary(url) do
    Gettext.with_locale(PhoenixKitSms.Gettext, base(locale), fn ->
      ngettext(
        "You have %{count} new notification: %{url}",
        "You have %{count} new notifications: %{url}",
        count,
        url: url
      )
    end)
  end

  defp base(locale) when is_binary(locale) and locale != "" do
    locale |> String.split(~r/[-_]/) |> hd() |> String.downcase()
  end

  defp base(_locale), do: "en"
end
