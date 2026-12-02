defmodule PhoenixKitSms.UUIDTest do
  use ExUnit.Case, async: true

  alias PhoenixKitSms.UUID

  test "accepts the hyphenated form in either case" do
    assert UUID.valid?("0197a000-0000-7000-8000-000000000001")
    assert UUID.valid?("0197A000-0000-7000-8000-000000000001")
  end

  test "refuses everything else" do
    refute UUID.valid?("0197a00000007000800000000000001")
    refute UUID.valid?("abcdefghijklmnop")
    refute UUID.valid?(<<1::128>>)
    refute UUID.valid?("0197a000-0000-7000-8000-000000000001 ")
    refute UUID.valid?(nil)
    refute UUID.valid?(1)
  end
end
