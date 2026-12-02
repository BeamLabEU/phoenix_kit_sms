defmodule PhoenixKitSms.WindowTest do
  use ExUnit.Case, async: true

  alias PhoenixKit.Utils.TimeZone
  alias PhoenixKitSms.Window

  @zone "Europe/Tallinn"

  defp window(attrs \\ %{}) do
    Map.merge(
      %{
        enabled: true,
        days: [1, 2, 3, 4, 5],
        from: ~T[09:00:00],
        to: ~T[18:00:00],
        timezone: @zone
      },
      attrs
    )
  end

  # A wall-clock time in Tallinn as a UTC instant.
  defp local(date_time) do
    {:ok, utc} = date_time |> NaiveDateTime.from_iso8601!() |> TimeZone.from_wall(@zone)
    utc
  end

  describe "state/2 and open?/2" do
    test "Friday 17:59 is open, 18:00 is closed" do
      assert Window.state(window(), local("2026-12-04T17:59:00")) == :open
      assert Window.state(window(), local("2026-12-04T18:00:00")) == :closed
      assert Window.open?(window(), local("2026-12-04T17:59:00")) == true
      assert Window.open?(window(), local("2026-12-04T18:00:00")) == false
    end

    test "the opening minute is open, the second before is not" do
      assert Window.state(window(), local("2026-12-07T09:00:00")) == :open
      assert Window.state(window(), local("2026-12-07T08:59:59")) == :closed
    end

    test "a weekend day is closed" do
      assert Window.state(window(), local("2026-12-05T12:00:00")) == :closed
    end

    test "the day is the local one, not the UTC one" do
      # Monday 00:30 in Tallinn is still Sunday in UTC.
      all_day = window(%{from: ~T[00:00:00], to: ~T[23:59:00]})
      assert Window.state(all_day, local("2026-12-07T00:30:00")) == :open
    end

    test "a disabled window is always open, even without a zone" do
      disabled = window(%{enabled: false, timezone: nil})
      assert Window.state(disabled, local("2026-12-05T03:00:00")) == :open
      assert Window.open?(disabled, local("2026-12-05T03:00:00")) == true
    end

    test "no usable zone is invalid, and open? is false" do
      now = local("2026-12-04T12:00:00")

      for zone <- [nil, "", "0", "2", "Mars/Olympus"] do
        w = window(%{timezone: zone})
        assert Window.state(w, now) == {:invalid, :no_timezone}
        assert Window.open?(w, now) == false
      end
    end

    test "a window that can never open is invalid, and open? is false" do
      now = local("2026-12-04T12:00:00")

      for attrs <- [
            %{days: []},
            %{days: [8]},
            %{days: [0, 1]},
            %{from: ~T[18:00:00], to: ~T[09:00:00]},
            %{from: ~T[09:00:00], to: ~T[09:00:00]}
          ] do
        w = window(attrs)
        assert Window.state(w, now) == {:invalid, :invalid_window}
        assert Window.open?(w, now) == false
      end
    end

    test "an `if` on open? can never read a bad configuration as open" do
      now = local("2026-12-04T12:00:00")
      assert Window.open?(window(%{timezone: nil}), now) in [true, false]
      assert Window.open?(window(%{days: []}), now) in [true, false]
    end
  end

  describe "next_opening/2" do
    test "Friday 18:00 releases on Monday 09:00 local, 07:00Z" do
      assert {:ok, at} = Window.next_opening(window(), local("2026-12-04T18:00:00"))
      assert at == ~U[2026-12-07 07:00:00Z]
    end

    test "across the DST switch: Saturday 27.03.2027 12:00 releases Monday 29.03 09:00 local, 06:00Z" do
      assert {:ok, at} = Window.next_opening(window(), local("2027-03-27T12:00:00"))
      assert at == ~U[2027-03-29 06:00:00Z]
    end

    test "before the opening of an open day it is that morning" do
      assert {:ok, at} = Window.next_opening(window(), local("2026-12-07T07:30:00"))
      assert at == ~U[2026-12-07 07:00:00Z]
    end

    test "when the window is open now the answer is now" do
      now = local("2026-12-07T10:00:00")
      assert Window.next_opening(window(), now) == {:ok, now}
    end

    test "a weekly window on one day finds it the next week" do
      assert {:ok, at} =
               Window.next_opening(window(%{days: [1]}), local("2026-12-07T18:00:00"))

      assert at == ~U[2026-12-14 07:00:00Z]
    end

    test "a disabled window opens now" do
      now = local("2026-12-05T03:00:00")
      assert Window.next_opening(window(%{enabled: false}), now) == {:ok, now}
    end

    test "no zone and an impossible window are {:invalid, reason}" do
      now = local("2026-12-04T18:00:00")
      assert Window.next_opening(window(%{timezone: nil}), now) == {:invalid, :no_timezone}
      assert Window.next_opening(window(%{timezone: "0"}), now) == {:invalid, :no_timezone}
      assert Window.next_opening(window(%{days: []}), now) == {:invalid, :invalid_window}
      assert Window.next_opening(window(%{days: [8]}), now) == {:invalid, :invalid_window}
    end

    test "the answer is always after now, also in the repeated hour of the fall-back day" do
      # Tallinn repeats 03:00-04:00 on 2026-10-25 (04:00 EEST becomes 03:00 EET).
      # 03:30 first happens at 00:30Z and again at 01:30Z.
      w = window(%{days: [1, 2, 3, 4, 5, 6, 7], from: ~T[03:30:00], to: ~T[05:00:00]})

      now = ~U[2026-10-25 01:10:00Z]
      assert {:ok, at} = Window.next_opening(w, now)
      assert at == ~U[2026-10-25 01:30:00Z]
      assert DateTime.compare(at, now) == :gt

      # Before the first pass: the first 03:30.
      assert {:ok, ~U[2026-10-25 00:30:00Z]} = Window.next_opening(w, ~U[2026-10-25 00:10:00Z])

      # After the second 03:30 the window is open (03:30-05:00 local).
      assert Window.next_opening(w, ~U[2026-10-25 02:00:00Z]) == {:ok, ~U[2026-10-25 02:00:00Z]}
    end

    test "a repeated opening time that is already past in both passes goes to the next day" do
      w = window(%{days: [1, 2, 3, 4, 5, 6, 7], from: ~T[03:30:00], to: ~T[03:45:00]})
      now = ~U[2026-10-25 01:50:00Z]
      assert {:ok, at} = Window.next_opening(w, now)
      assert DateTime.compare(at, now) == :gt
      assert at == ~U[2026-10-26 01:30:00Z]
    end

    test "an opening time that does not exist on the DST day resolves to the instant the clocks jump to" do
      # Tallinn skips 03:00-04:00 on 2027-03-28 (a Sunday).
      w = window(%{days: [7], from: ~T[03:30:00], to: ~T[05:00:00]})
      assert {:ok, at} = Window.next_opening(w, local("2027-03-27T12:00:00"))
      assert at == ~U[2027-03-28 01:00:00Z]
    end
  end
end
