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

    test "the link is always the end of the text" do
      for locale <- ["en", "ru", "et", "xx", nil] do
        assert String.ends_with?(Summary.text(7, @url, locale), @url)
      end
    end

    test "a dialect is reduced to its base language, an unknown language falls back to English" do
      assert Summary.text(3, @url, "ru-RU") =~ "новых уведомления"
      assert Summary.text(3, @url, "xx") =~ "new notifications"
    end

    test "the process locale is left as it was" do
      Gettext.put_locale(PhoenixKitSms.Gettext, "et")
      _ = Summary.text(3, @url, "ru")
      assert Gettext.get_locale(PhoenixKitSms.Gettext) == "et"
    end
  end
end
