defmodule PhoenixKitSmsTest do
  use PhoenixKitSms.DataCase, async: false

  alias PhoenixKit.Integrations.Providers
  alias PhoenixKit.ModuleRegistry
  alias PhoenixKitSms.Providers.Twilio

  describe "identity" do
    test "module callbacks" do
      assert PhoenixKitSms.module_key() == "sms"
      assert PhoenixKitSms.module_name() == "SMS"
      assert PhoenixKitSms.oban_queues() == [sms: 5]
      assert PhoenixKitSms.migration_module() == PhoenixKitSms.Migrations
      assert PhoenixKitSms.version() == Mix.Project.config()[:version]
    end

    test "permission metadata uses the module key" do
      assert %{key: "sms", label: label, icon: "hero-chat-bubble-left-ellipsis"} =
               PhoenixKitSms.permission_metadata()

      assert is_binary(label)
    end

    test "the module is discovered by PhoenixKit" do
      assert PhoenixKitSms in ModuleRegistry.all_modules()
    end
  end

  describe "enabled?/0" do
    test "is false by default" do
      assert PhoenixKitSms.enabled?() == false
    end

    test "enable_system/0 and disable_system/0 flip it" do
      assert {:ok, _} = PhoenixKitSms.enable_system()
      assert PhoenixKitSms.enabled?() == true
      assert PhoenixKit.Settings.get_boolean_setting("sms_enabled", false) == true

      assert {:ok, _} = PhoenixKitSms.disable_system()
      assert PhoenixKitSms.enabled?() == false
    end
  end

  describe "integration_providers/0" do
    @keys ~w(key name description icon auth_type oauth_config setup_fields capabilities validation instructions scopes)a

    test "describes Twilio with every key core's provider map carries" do
      assert [twilio] = PhoenixKitSms.integration_providers()
      assert Enum.sort(Map.keys(twilio)) == Enum.sort(@keys)

      assert twilio.key == "twilio"
      assert twilio.auth_type == :key_secret
      assert twilio.oauth_config == nil
      assert twilio.capabilities == [:sms_send]
      assert twilio.scopes == [:system]

      assert twilio.validation ==
               %{strategy: :module, module: PhoenixKitSms.Providers.Twilio.Validator}
    end

    test "the setup fields are the account SID, the Auth Token under secret_key, and the sender" do
      [twilio] = PhoenixKitSms.integration_providers()

      assert Enum.map(twilio.setup_fields, & &1.key) ==
               ["account_sid", "secret_key", "sender", "trial_template"]

      assert Enum.map(twilio.setup_fields, & &1.required) == [true, true, true, false]

      token = Enum.find(twilio.setup_fields, &(&1.key == "secret_key"))
      assert token.type == :password
      assert Enum.all?(twilio.setup_fields, &(is_binary(&1.label) and &1.label != ""))

      assert Enum.all?(twilio.setup_fields, fn field ->
               Enum.all?(
                 ~w(key label type required placeholder help options)a,
                 &Map.has_key?(field, &1)
               )
             end)
    end

    test "the trial template is a choice of Twilio's names, the default first" do
      [twilio] = PhoenixKitSms.integration_providers()
      field = Enum.find(twilio.setup_fields, &(&1.key == "trial_template"))

      assert field.type == :select

      assert Enum.map(field.options, & &1.value) ==
               Twilio.trial_templates()

      assert hd(field.options).value == "sms_order_confirmation"
      assert Enum.all?(field.options, &(&1.label == &1.value))
      assert field.help =~ "trial"
    end

    test "instructions have a title and steps" do
      [twilio] = PhoenixKitSms.integration_providers()
      assert [_ | _] = twilio.instructions

      for section <- twilio.instructions do
        assert is_binary(section.title)
        assert [_ | _] = section.steps
        assert Enum.all?(section.steps, fn {text, nil} -> is_binary(text) end)
      end
    end

    test "core's registry lists it once the module is registered" do
      assert %{key: "twilio"} = Providers.get("twilio")

      assert Enum.any?(
               Providers.with_capability(:sms_send),
               &(&1.key == "twilio")
             )
    end
  end
end
