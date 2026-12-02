defmodule PhoenixKitSms.AdminTabsTest do
  @moduledoc """
  What the module registers with core for its admin pages: the sidebar tab and
  the settings tab, both behind the `sms` permission, mounted by core from their
  `live_view`.
  """

  use ExUnit.Case, async: true

  test "the log is a sidebar tab (core puts it at /admin/sms) behind the sms permission" do
    assert [tab] = PhoenixKitSms.admin_tabs()

    assert tab.id == :admin_sms
    assert tab.path == "sms"
    assert tab.permission == "sms"
    assert tab.level == :admin
    assert tab.live_view == {PhoenixKitSms.Web.LogLive, :index}
    assert tab.gettext_backend == PhoenixKitSms.Gettext
  end

  test "the settings are a tab under Settings (core puts it at /admin/settings/sms)" do
    assert [tab] = PhoenixKitSms.settings_tabs()

    assert tab.id == :admin_settings_sms
    assert tab.path == "sms"
    assert tab.parent == :admin_settings
    assert tab.permission == "sms"
    assert tab.live_view == {PhoenixKitSms.Web.SettingsLive, :index}
  end
end
