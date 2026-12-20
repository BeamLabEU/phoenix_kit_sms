defmodule PhoenixKitSms.PhoneTest do
  use ExUnit.Case, async: true

  alias PhoenixKitSms.Phone

  describe "normalize/1" do
    test "an absurdly long input is refused before it is worked on" do
      assert Phone.normalize("+" <> String.duplicate("1", 10_000)) == {:error, :invalid}

      assert Phone.normalize(String.duplicate(" ", 10_000) <> "+37255551234") ==
               {:error, :invalid}
    end

    test "strips spaces, dashes and brackets from a number with a plus" do
      assert Phone.normalize("+372 5555 1234") == {:ok, "+37255551234"}
      assert Phone.normalize("+372-5555-1234") == {:ok, "+37255551234"}
      assert Phone.normalize(" +372 (5555) 1234 ") == {:ok, "+37255551234"}
    end

    test "turns a leading 00 into a plus" do
      assert Phone.normalize("00372(5555)1234") == {:ok, "+37255551234"}
      assert Phone.normalize("00 372 5555 1234") == {:ok, "+37255551234"}
    end

    test "never guesses a country code" do
      assert Phone.normalize("5555 1234") == {:error, :no_country_code}
      assert Phone.normalize("8 5555 1234") == {:error, :no_country_code}
      assert Phone.normalize("(555) 555-1234") == {:error, :no_country_code}
      assert Phone.normalize("055551234") == {:error, :no_country_code}
    end

    test "refuses what is not a number" do
      assert Phone.normalize("+12") == {:error, :invalid}
      assert Phone.normalize("+abc") == {:error, :invalid}
      assert Phone.normalize("abc") == {:error, :invalid}
      assert Phone.normalize("") == {:error, :invalid}
      assert Phone.normalize("   ") == {:error, :invalid}
      assert Phone.normalize("+37255551234x") == {:error, :invalid}
      assert Phone.normalize("+372+55551234") == {:error, :invalid}
      assert Phone.normalize("++37255551234") == {:error, :invalid}
      assert Phone.normalize(nil) == {:error, :invalid}
      assert Phone.normalize(37_255_551_234) == {:error, :invalid}
    end

    test "keeps 8 to 15 digits and a country code that does not start with 0" do
      assert Phone.normalize("+1234567") == {:error, :invalid}
      assert Phone.normalize("+12345678") == {:ok, "+12345678"}
      assert Phone.normalize("+123456789012345") == {:ok, "+123456789012345"}
      assert Phone.normalize("+1234567890123456") == {:error, :invalid}
      assert Phone.normalize("+0372555512") == {:error, :invalid}
      assert Phone.normalize("000372555512") == {:error, :invalid}
    end

    test "a trunk (0) after the country code is refused, not folded into the number" do
      assert Phone.normalize("+372 (0) 5555 1234") == {:error, :invalid}
      assert Phone.normalize("+372(0)55551234") == {:error, :invalid}
      assert Phone.normalize("0044 (0) 20 7946 0958") == {:error, :invalid}
      assert Phone.normalize("+44 ( 0 ) 20 7946 0958") == {:error, :invalid}
      assert Phone.normalize("+44 (\u00A00\u00A0) 20 7946 0958") == {:error, :invalid}
    end

    test "invalid UTF-8 is invalid, not a crash" do
      assert Phone.normalize(<<255, 43, 51>>) == {:error, :invalid}
      assert Phone.normalize("+372" <> <<255>> <> "55551234") == {:error, :invalid}
    end

    test "does not accept Arabic-Indic or other non-ASCII digits" do
      assert Phone.normalize("+٣٧٢٥٥٥٥١٢٣٤") == {:error, :invalid}
    end
  end
end
