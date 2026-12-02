defmodule PhoenixKitSms.GateTest do
  use PhoenixKitSms.SmsCase

  alias PhoenixKitSms.{Gate, Messages}

  @now ~U[2026-12-02 10:00:00Z]

  defp attrs(extra \\ %{}), do: Map.merge(%{to: "+37255551234", source: "api"}, extra)

  describe "mode" do
    test "log_only is logged, whoever asks" do
      put_config!(:mode, "log_only")
      assert Gate.decide(attrs(), @now) == :logged
      assert Gate.decide(attrs(%{source: "verification"}), @now) == :logged
    end

    test "allowlist sends numbers on the list and blocks the rest" do
      put_config!(:mode, "allowlist")
      put_config!(:allowlist, ["+37255551234"])

      assert Gate.decide(attrs(), @now) == :send
      assert Gate.decide(attrs(%{to: "+37255559999"}), @now) == {:blocked, "not_allowed"}
    end

    test "live sends" do
      live!()
      assert Gate.decide(attrs(), @now) == :send
    end
  end

  describe "window" do
    setup do
      live!()
      :ok
    end

    test "a row that respects the window is held with the next opening when it is closed" do
      closed_window!()
      now = DateTime.utc_now()

      assert {:held, %DateTime{} = until} = Gate.decide(attrs(%{respect_window: true}), now)
      assert DateTime.compare(until, now) == :gt
    end

    test "the same through a stored row (the flag travels in the row)" do
      closed_window!()

      msg = insert_message!(%{tags: Messages.respect_window_tags(%{})})
      assert Messages.respect_window?(msg)
      assert {:held, %DateTime{}} = Gate.decide(msg, DateTime.utc_now())
    end

    test "an open window sends" do
      put_config!(:timezone, "Europe/Tallinn")
      put_config!(:window_days, [1, 2, 3, 4, 5, 6, 7])
      put_config!(:window_from, "00:00")
      put_config!(:window_to, "23:59")
      put_config!(:window_enabled, true)

      # 10:00 UTC is 12:00 in Tallinn in December
      assert Gate.decide(attrs(%{respect_window: true}), @now) == :send
    end

    test "a row that does not respect the window ignores it" do
      closed_window!()
      assert Gate.decide(attrs(), DateTime.utc_now()) == :send
    end

    test "verification ignores the window even when asked to respect it" do
      closed_window!()

      assert Gate.decide(
               attrs(%{source: "verification", respect_window: true}),
               DateTime.utc_now()
             ) == :send
    end

    test "fails closed: no usable timezone or window holds without a release time" do
      put_config!(:window_enabled, true)
      put_config!(:timezone, "")
      legacy_site_zone!()

      assert Gate.decide(attrs(%{respect_window: true}), @now) == {:held, nil}
    end

    test "mode is decided before the window" do
      closed_window!()
      put_config!(:mode, "log_only")
      assert Gate.decide(attrs(%{respect_window: true}), DateTime.utc_now()) == :logged

      put_config!(:mode, "allowlist")

      assert Gate.decide(attrs(%{respect_window: true}), DateTime.utc_now()) ==
               {:blocked, "not_allowed"}
    end
  end
end
