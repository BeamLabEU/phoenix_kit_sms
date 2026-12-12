defmodule PhoenixKitSms.ConfigTest do
  use PhoenixKitSms.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKit.Settings.Queries
  alias PhoenixKitSms.Config

  describe "defaults" do
    test "match the design's table" do
      assert Config.get(:mode) == "log_only"
      assert Config.get(:allowlist) == []
      assert Config.get(:integration_uuid) == nil
      assert Config.get(:window_enabled) == true
      assert Config.get(:window_days) == [1, 2, 3, 4, 5]
      assert Config.get(:window_from) == "09:00"
      assert Config.get(:window_to) == "18:00"
      assert Config.get(:limit_user_day) == 20
      assert Config.get(:limit_global_day) == 200
      assert Config.get(:retention_days) == 90
      assert Config.get(:summary_threshold) == 2
    end

    test "the module switch is the same flag as enabled?/0" do
      assert Config.get(:enabled) == false
      assert {:ok, _} = Config.put(:enabled, true)
      assert PhoenixKitSms.enabled?() == true
      assert Config.get(:sms_enabled) == true
      assert {:ok, _} = PhoenixKitSms.disable_system()
      assert Config.get(:enabled) == false
      assert {:error, :invalid_boolean} = Config.put(:enabled, "yes")
    end

    test "typed helpers" do
      assert Config.mode() == :log_only
      assert Config.allowlist() == []
      assert Config.integration_uuid() == nil
      assert Config.limit_user_day() == 20
      assert Config.limit_global_day() == 200
      assert Config.retention_days() == 90
      assert Config.summary_threshold() == 2

      assert %{enabled: true, days: [1, 2, 3, 4, 5], from: ~T[09:00:00], to: ~T[18:00:00]} =
               Config.window()
    end

    test "keys are accepted with or without the sms_ prefix, as atoms or strings" do
      assert Config.get(:sms_mode) == "log_only"
      assert Config.get("mode") == "log_only"
      assert Config.get("sms_mode") == "log_only"
      assert Config.get(:nonsense) == nil
    end
  end

  describe "the timezone default" do
    test "is the site zone when that is an IANA name" do
      {:ok, _} = Settings.update_setting("time_zone", "Europe/Tallinn")
      assert Config.get(:timezone) == "Europe/Tallinn"
      assert Config.window().timezone == "Europe/Tallinn"
    end

    test "is unset when the site zone is the legacy offset" do
      {:ok, _} = Settings.update_setting("time_zone", "0")
      assert Config.get(:timezone) == nil
      assert Config.window().timezone == nil

      {:ok, _} = Settings.update_setting("time_zone", "2")
      assert Config.get(:timezone) == nil
    end

    test "its own value wins over the site zone" do
      {:ok, _} = Settings.update_setting("time_zone", "Europe/Tallinn")
      assert {:ok, _} = Config.put(:timezone, "Europe/Berlin")
      assert Config.get(:timezone) == "Europe/Berlin"
    end

    test "clearing a key that was never written succeeds and reads as the default" do
      assert Queries.get_setting_by_key("sms_timezone") == nil
      assert {:ok, _} = Config.put(:timezone, "")
      assert {:ok, _} = Config.put(:timezone, nil)
      assert Config.get(:timezone) == nil

      assert Queries.get_setting_by_key("sms_integration_uuid") == nil
      assert {:ok, _} = Config.put(:integration_uuid, "")
      assert {:ok, _} = Config.put(:integration_uuid, nil)
      assert Config.integration_uuid() == nil
    end

    test "an invalid name is refused, an empty one goes back to the default" do
      assert {:error, :invalid_timezone} = Config.put(:timezone, "Mars/Olympus")
      assert {:error, :invalid_timezone} = Config.put(:timezone, "0")
      {:ok, _} = Config.put(:timezone, "Europe/Berlin")
      assert {:ok, _} = Config.put(:timezone, "")
      assert Config.get(:timezone) == nil
    end
  end

  describe "put/2 round trips" do
    test "mode" do
      for mode <- ~w(allowlist live log_only) do
        assert {:ok, _} = Config.put(:mode, mode)
        assert Config.get(:mode) == mode
        assert Config.mode() == String.to_existing_atom(mode)
      end

      assert {:ok, _} = Config.put(:mode, :live)
      assert Config.mode() == :live
      assert {:error, :invalid_mode} = Config.put(:mode, "everything")
      assert Config.mode() == :live
    end

    test "a stored mode nobody knows reads as log_only" do
      {:ok, _} = Settings.update_setting_with_module("sms_mode", "yolo", "sms")
      assert Config.mode() == :log_only
    end

    test "direct allowlist writes keep phone numbers out of settings history" do
      assert {:ok, _} = Config.put(:allowlist, ["+37255551234"])
      assert {:ok, _} = Config.put(:allowlist, [], source: "settings")

      for entry <- Repo.all(PhoenixKit.Activity.Entry) do
        refute inspect(entry.metadata) =~ "37255551234"
      end
    end

    test "allowlist is normalised, de-duplicated and kept as JSON" do
      assert {:ok, _} =
               Config.put(:allowlist, ["+372 5555 1234", "00372 5555 1234", "+358 40 123 4567"])

      assert Config.allowlist() == ["+37255551234", "+358401234567"]
    end

    test "an allowlist with a number that is not a number is refused as a whole" do
      assert {:error, {:invalid_number, "5555 1234"}} =
               Config.put(:allowlist, ["+37255551234", "5555 1234"])

      assert Config.allowlist() == []
    end

    test "a long allowlist survives (more than 1000 characters)" do
      numbers = for n <- 1..120, do: "+3725555#{String.pad_leading(Integer.to_string(n), 4, "0")}"
      assert {:ok, _} = Config.put(:allowlist, numbers)
      assert Config.allowlist() == numbers
    end

    test "integration uuid" do
      uuid = "0197a000-0000-7000-8000-000000000001"
      assert {:ok, _} = Config.put(:integration_uuid, uuid)
      assert Config.integration_uuid() == uuid
      assert {:error, :invalid_uuid} = Config.put(:integration_uuid, "twilio")
      # sixteen bytes of text are not a uuid, however Ecto.UUID.cast/1 reads them
      assert {:error, :invalid_uuid} = Config.put(:integration_uuid, "abcdefghijklmnop")
      assert {:error, :invalid_uuid} = Config.put(:integration_uuid, "twilio:Test line")
      assert {:ok, _} = Config.put(:integration_uuid, nil)
      assert Config.integration_uuid() == nil
    end

    test "the window" do
      assert {:ok, _} = Config.put(:window_enabled, false)
      assert {:ok, _} = Config.put(:window_days, [6, 7, 6])
      assert {:ok, _} = Config.put(:window_from, "10:30")
      assert {:ok, _} = Config.put(:window_to, "16:00")
      assert {:ok, _} = Config.put(:timezone, "Europe/Tallinn")

      assert Config.window() == %{
               enabled: false,
               days: [6, 7],
               from: ~T[10:30:00],
               to: ~T[16:00:00],
               timezone: "Europe/Tallinn"
             }
    end

    test "window values out of range are refused" do
      assert {:error, :invalid_days} = Config.put(:window_days, [0])
      assert {:error, :invalid_days} = Config.put(:window_days, [8])
      assert {:error, :invalid_days} = Config.put(:window_days, [])
      assert {:error, :invalid_time} = Config.put(:window_from, "25:00")
      assert {:error, :invalid_time} = Config.put(:window_to, "noon")
      assert {:error, :invalid_boolean} = Config.put(:window_enabled, "maybe")
    end

    test "numbers" do
      assert {:ok, _} = Config.put(:limit_user_day, 5)
      assert {:ok, _} = Config.put(:limit_global_day, "50")
      assert {:ok, _} = Config.put(:retention_days, 0)
      assert {:ok, _} = Config.put(:summary_threshold, 3)

      assert Config.limit_user_day() == 5
      assert Config.limit_global_day() == 50
      assert Config.retention_days() == 0
      assert Config.summary_threshold() == 3

      assert {:error, :invalid_number} = Config.put(:limit_user_day, 0)
      assert {:error, :invalid_number} = Config.put(:limit_user_day, -1)
      assert {:error, :invalid_number} = Config.put(:limit_user_day, "many")
      assert {:error, :invalid_number} = Config.put(:retention_days, -1)
      assert {:error, :invalid_number} = Config.put(:summary_threshold, 0)
      assert {:error, :invalid_number} = Config.put(:summary_threshold, 1)
      assert Config.limit_user_day() == 5
    end

    test "numbers have an upper bound, written as the edge and refused past it" do
      for {key, {min, max}} <- [
            limit_user_day: {1, 10_000},
            limit_global_day: {1, 1_000_000},
            retention_days: {0, 3650},
            summary_threshold: {2, 50}
          ] do
        assert Config.bounds(key) == {min, max}
        assert {:ok, _} = Config.put(key, max)
        assert {:ok, _} = Config.put(key, min)
        assert {:error, :invalid_number} = Config.put(key, max + 1)

        assert {:error, :invalid_number} =
                 Config.put(key, 10_000_000_000_000_000_000_000_000_000_000)

        assert {:error, :invalid_number} = Config.put(key, Integer.to_string(max + 1))
        assert {:error, :invalid_number} = Config.check(key, max + 1)
      end
    end

    test "an unknown key is refused" do
      assert {:error, :unknown_key} = Config.put(:nonsense, 1)
    end

    test "settings are stored under module sms" do
      {:ok, _} = Config.put(:mode, "live")
      assert %{module: "sms"} = Queries.get_setting_by_key("sms_mode")
    end
  end

  describe "damaged stored values read as defaults, never crash" do
    test "integers, times, days and booleans" do
      for {key, value} <- [
            {"sms_limit_user_day", "lots"},
            {"sms_retention_days", "-4"},
            {"sms_window_from", "later"},
            {"sms_window_days", "mon"},
            {"sms_window_enabled", "perhaps"}
          ] do
        {:ok, _} = Settings.update_setting_with_module(key, value, "sms")
      end

      assert Config.limit_user_day() == 20
      assert Config.retention_days() == 90
      assert Config.get(:window_from) == "09:00"
      assert Config.get(:window_days) == [1, 2, 3, 4, 5]
      assert Config.get(:window_enabled) == true
    end
  end

  describe "a stored number past its bound" do
    test "reads as the bound" do
      for {key, value, read, bound} <- [
            {"sms_retention_days", "10000000", :retention_days, 3650},
            {"sms_limit_user_day", "1" <> String.duplicate("0", 30), :limit_user_day, 10_000},
            {"sms_limit_global_day", "5000000", :limit_global_day, 1_000_000},
            {"sms_summary_threshold", "500", :summary_threshold, 50}
          ] do
        {:ok, _} = Settings.update_setting_with_module(key, value, "sms")
        assert Config.get(read) == bound
      end
    end
  end

  describe "check/2" do
    test "accepts what put/3 accepts and writes nothing" do
      assert :ok = Config.check(:mode, "live")
      assert :ok = Config.check("limit_user_day", "5")
      assert :ok = Config.check(:allowlist, ["+372 5555 1234"])
      assert Config.get(:mode) == "log_only"
      assert Config.get(:limit_user_day) == 20
    end

    test "refuses what put/3 refuses, with the same reason" do
      assert {:error, :invalid_mode} = Config.check(:mode, "yolo")
      assert {:error, :invalid_number} = Config.check(:limit_user_day, "-1")
      assert {:error, :invalid_days} = Config.check(:window_days, ["9"])
      assert {:error, :invalid_time} = Config.check(:window_from, "25:00")
      assert {:error, :invalid_timezone} = Config.check(:timezone, "Mars/Olympus")
      assert {:error, {:invalid_number, "5555"}} = Config.check(:allowlist, ["5555"])
      assert {:error, :unknown_key} = Config.check(:nope, "x")
    end
  end
end
