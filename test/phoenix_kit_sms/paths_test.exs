defmodule PhoenixKitSms.PathsTest do
  use ExUnit.Case, async: true

  alias PhoenixKitSms.Paths

  test "every path goes through core's Routes (the test host mounts PhoenixKit at the root)" do
    assert Paths.log() == PhoenixKit.Utils.Routes.path("/admin/sms")
    assert Paths.settings() == PhoenixKit.Utils.Routes.path("/admin/settings/sms")
    assert Paths.profile() == PhoenixKit.Utils.Routes.path("/profile/settings/sms")
    assert Paths.admin_home() == PhoenixKit.Utils.Routes.path("/admin")
  end

  test "the admin pages' paths match the tabs core mounts them from" do
    [log_tab] = PhoenixKitSms.admin_tabs()
    [settings_tab] = PhoenixKitSms.settings_tabs()

    assert String.ends_with?(Paths.log(), "/admin/" <> log_tab.path)
    assert String.ends_with?(Paths.settings(), "/admin/settings/" <> settings_tab.path)
  end

  # Paths.ex is the one place that names a path; everything else asks it.
  test "no other file in lib/ builds a page path by hand" do
    offenders =
      for path <- Path.wildcard("lib/**/*.ex"),
          path != "lib/phoenix_kit_sms/paths.ex",
          {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          line =~ ~r/Routes\.path\(\s*"/,
          do: "#{path}:#{number}"

    assert offenders == [], "use PhoenixKitSms.Paths:\n" <> Enum.join(offenders, "\n")
  end
end
