defmodule PhoenixKitSms.Web.SettingsFormTest do
  @moduledoc "The settings form apart from the page: what a save writes, and what it says when a write fails."

  use PhoenixKitSms.SmsCase

  alias PhoenixKitSms.Config
  alias PhoenixKitSms.Web.SettingsForm

  describe "save/3" do
    test "writes the keys in order and returns them" do
      assert {:ok, [:limit_user_day, :retention_days]} =
               SettingsForm.save(%{retention_days: 30, limit_user_day: 5}, nil)

      assert Config.limit_user_day() == 5
      assert Config.retention_days() == 30
    end

    test "a failed window write cannot turn on paid sending" do
      put = fn
        :window_from, _value, _opts -> {:error, :boom}
        key, value, opts -> Config.put(key, value, opts)
      end

      for mode <- ["live", "allowlist"] do
        assert {:error, :window_from, []} =
                 SettingsForm.save(%{mode: mode, window_from: "11:00"}, nil, put)

        assert Config.mode() == :log_only
      end
    end

    test "switching off paid sending takes priority over other writes" do
      live!()

      put = fn
        :allowlist, _value, _opts -> {:error, :boom}
        key, value, opts -> Config.put(key, value, opts)
      end

      assert {:error, :allowlist, [:mode]} =
               SettingsForm.save(%{mode: "log_only", allowlist: []}, nil, put)

      assert Config.mode() == :log_only
    end

    test "a failed write returns the keys written before it" do
      put = fn
        :retention_days, _value, _opts -> {:error, :boom}
        key, value, opts -> Config.put(key, value, opts)
      end

      assert {:error, :retention_days, [:limit_user_day]} =
               SettingsForm.save(%{retention_days: 30, limit_user_day: 5}, nil, put)

      assert Config.limit_user_day() == 5
    end

    test "a raise is a failed write too" do
      put = fn
        :retention_days, _value, _opts -> raise "database gone"
        key, value, opts -> Config.put(key, value, opts)
      end

      assert {:error, :retention_days, [:limit_user_day]} =
               SettingsForm.save(%{retention_days: 30, limit_user_day: 5}, nil, put)
    end

    test "a raise is logged by its module only, never its message" do
      put = fn
        :retention_days, _value, _opts -> raise ArgumentError, "secret +37255550001"
        key, value, opts -> Config.put(key, value, opts)
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :retention_days, [:limit_user_day]} =
                   SettingsForm.save(%{retention_days: 30, limit_user_day: 5}, nil, put)
        end)

      assert log =~ "ArgumentError"
      refute log =~ "secret"
      refute log =~ "37255550001"
    end

    test "an exit (a pool timeout) is a failed write too, not a crash" do
      put = fn
        :retention_days, _value, _opts -> exit(:timeout)
        key, value, opts -> Config.put(key, value, opts)
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :retention_days, [:limit_user_day]} =
                   SettingsForm.save(%{retention_days: 30, limit_user_day: 5}, nil, put)
        end)

      assert log =~ "exit"
    end

    test "the allowlist is written without core's value history" do
      assert {:ok, [:allowlist]} = SettingsForm.save(%{allowlist: ["+37255550001"]}, nil)
      assert Config.allowlist() == ["+37255550001"]
    end
  end

  describe "parse/3" do
    test "only what differs from the loaded form is a change" do
      loaded = SettingsForm.snapshot()
      assert {:ok, %{}, []} = SettingsForm.parse(%{"limit_user_day" => "20"}, [], loaded)

      assert {:ok, %{limit_user_day: 21}, []} =
               SettingsForm.parse(%{"limit_user_day" => "21"}, [], loaded)
    end

    test "checks the resulting window against a concurrent edit to the other end" do
      loaded = SettingsForm.snapshot()
      put_config!(:window_to, "13:00")

      assert {:error, [{"window_to", _}]} =
               SettingsForm.parse(%{"window_from" => "15:00", "window_to" => "18:00"}, [], loaded)
    end

    test "days given twice are one" do
      loaded = %{SettingsForm.snapshot() | window_days: [1, 2, 3, 4, 5]}

      assert {:ok, %{}, []} =
               SettingsForm.parse(%{"days" => ["1", "1", "2", "3", "4", "5", ""]}, [], loaded)
    end

    test "a key someone else changed to another value is a conflict, not a write" do
      loaded = SettingsForm.snapshot()
      put_config!(:limit_user_day, 9)

      assert {:ok, %{}, [:limit_user_day]} =
               SettingsForm.parse(%{"limit_user_day" => "5"}, [], loaded)

      # the same value they set needs no write and is no conflict
      assert {:ok, %{}, []} = SettingsForm.parse(%{"limit_user_day" => "9"}, [], loaded)
    end
  end
end
