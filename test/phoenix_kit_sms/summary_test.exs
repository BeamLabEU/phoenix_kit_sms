defmodule PhoenixKitSms.SummaryTest do
  use ExUnit.Case, async: true

  alias PhoenixKitSms.Summary

  @url "https://sms.example.org/admin/notifications"

  describe "text/3 — the count in the recipient's language" do
    test "English" do
      assert Summary.text(2, @url, "en") == "You have 2 new notifications: " <> @url
      assert Summary.text(1, @url, "en") == "You have 1 new notification: " <> @url
    end

    test "Russian has three forms" do
      # 1, 21 → one; 2–4, 22 → few; 5–20, 25 → many
      assert Summary.text(21, @url, "ru") =~ ~r/^У вас 21 новое уведомление: /
      assert Summary.text(2, @url, "ru") =~ ~r/^У вас 2 новых уведомления: /
      assert Summary.text(22, @url, "ru") =~ ~r/^У вас 22 новых уведомления: /
      assert Summary.text(5, @url, "ru") =~ ~r/^У вас 5 новых уведомлений: /
      assert Summary.text(11, @url, "ru") =~ ~r/^У вас 11 новых уведомлений: /
      assert Summary.text(25, @url, "ru") =~ ~r/^У вас 25 новых уведомлений: /
    end

    test "Estonian has two forms" do
      assert Summary.text(1, @url, "et") =~ ~r/^Sul on 1 uus teavitus: /
      assert Summary.text(3, @url, "et") =~ ~r/^Sul on 3 uut teavitust: /
    end

    test "Ukrainian has three forms" do
      # 1, 21 → one; 2–4, 22 → few; 5–20, 25 → many
      assert Summary.text(1, @url, "uk") == "У вас 1 нове сповіщення: " <> @url
      assert Summary.text(21, @url, "uk") == "У вас 21 нове сповіщення: " <> @url
      assert Summary.text(3, @url, "uk") == "У вас 3 нові сповіщення: " <> @url
      assert Summary.text(22, @url, "uk") == "У вас 22 нові сповіщення: " <> @url
      assert Summary.text(5, @url, "uk") == "У вас 5 нових сповіщень: " <> @url
      assert Summary.text(11, @url, "uk") == "У вас 11 нових сповіщень: " <> @url
      assert Summary.text(25, @url, "uk") == "У вас 25 нових сповіщень: " <> @url
    end

    test "German has two forms" do
      assert Summary.text(1, @url, "de") == "Sie haben 1 neue Benachrichtigung: " <> @url
      assert Summary.text(3, @url, "de") == "Sie haben 3 neue Benachrichtigungen: " <> @url
    end

    test "French has two forms, and one is the singular" do
      assert Summary.text(1, @url, "fr") == "Vous avez 1 nouvelle notification : " <> @url
      assert Summary.text(2, @url, "fr") == "Vous avez 2 nouvelles notifications : " <> @url
    end

    test "the German and French texts stay GSM-7, the cheap encoding" do
      for locale <- ~w(de fr), count <- [1, 2, 7] do
        assert PhoenixKitSms.Text.encoding(Summary.text(count, @url, locale)) == :gsm7
      end
    end

    test "the link is always the end of the text" do
      for locale <- ["en", "ru", "et", "uk", "de", "fr", "xx", nil] do
        assert String.ends_with?(Summary.text(7, @url, locale), @url)
      end
    end

    test "a dialect is reduced to its base language, an unknown language falls back to English" do
      assert Summary.text(3, @url, "ru-RU") =~ "новых уведомления"
      assert Summary.text(3, @url, "xx") =~ "new notifications"
      assert Summary.text(3, @url, "uk-UA") =~ "нові сповіщення"
      assert Summary.text(3, @url, "uk_UA") =~ "нові сповіщення"
      assert Summary.text(3, @url, "de-AT") =~ "neue Benachrichtigungen"
      assert Summary.text(3, @url, "DE_at") =~ "neue Benachrichtigungen"
      assert Summary.text(3, @url, "fr-CA") =~ "nouvelles notifications"
      assert Summary.text(3, @url, "") =~ "new notifications"
    end

    test "the process locale is left as it was" do
      Gettext.put_locale(PhoenixKitSms.Gettext, "et")
      _ = Summary.text(3, @url, "ru")
      assert Gettext.get_locale(PhoenixKitSms.Gettext) == "et"
    end
  end
end
