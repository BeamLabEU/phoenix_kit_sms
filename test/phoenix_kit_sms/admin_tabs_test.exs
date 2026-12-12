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

  describe "the Settings overview (core reads the settings tab's metadata)" do
    alias PhoenixKit.Dashboard.Tab
    alias PhoenixKitWeb.Live.Settings.Sections

    defp section do
      # As core's registry hands the tab on (`ModuleRegistry.all_settings_tabs/0`).
      # The registry itself is not asked: the tab says enough about its page.
      tabs = Enum.map(PhoenixKitSms.settings_tabs(), &Tab.resolve_path(&1, :settings))

      assert [section] =
               Sections.from_tabs(tabs,
                 module_tab_ids: [:admin_settings_sms],
                 module_descriptions: %{}
               )

      section
    end

    test "lists the section with its own sentence and the page's blocks" do
      section = section()

      assert section.module?
      assert section.path == "/admin/settings/sms"
      assert section.description =~ "working hours"

      assert Enum.map(section.groups, & &1.msgid) == [
               "Connection",
               "Mode",
               "Working hours",
               "Limits and the log",
               "Who is told when SMS stop going out",
               "Send a test SMS"
             ]

      # the page has no tabs of its own: every group opens the page
      assert Enum.all?(section.groups, &(&1.path == section.path))
    end

    test "is in the reader's language" do
      Gettext.with_locale(PhoenixKitSms.Gettext, "et", fn ->
        section = section()

        assert section.description == "SMS-ide ühendus, režiim, tööaeg ja päevalimiidid"
        assert "Tööaeg" in Enum.map(section.groups, & &1.label)
      end)
    end

    test "the search finds a setting by its name, in translation and in English" do
      assert [%{label: "Time zone", context: ["SMS", "Working hours"]} | _] =
               Sections.search([section()], "time zone")

      assert [%{path: "/admin/settings/sms"} | _] = Sections.search([section()], "twilio")

      Gettext.with_locale(PhoenixKitSms.Gettext, "ru", fn ->
        assert [%{label: "Лимит на номер в сутки"} | _] =
                 Sections.search([section()], "лимит на номер")

        assert [%{label: "Рабочее время"} | _] = Sections.search([section()], "working hours")
      end)
    end
  end
end
