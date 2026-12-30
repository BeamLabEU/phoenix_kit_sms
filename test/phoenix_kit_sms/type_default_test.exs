defmodule PhoenixKitSms.TypeDefaultTest do
  @moduledoc """
  A notification type can be on by SMS until the person says otherwise
  (`channel_defaults`, core after 3.14.1). An older core has no such defaults,
  and then only the stored choice counts.
  """

  use ExUnit.Case, async: false

  alias PhoenixKit.ModuleRegistry
  alias PhoenixKit.Notifications.ChannelConfig
  alias PhoenixKitSms.Account

  defmodule Orders do
    def module_key, do: "sms_test_orders"
    def module_name, do: "Orders"
    def enabled?, do: true

    def notification_types,
      do: [%{key: "sms_orders", label: "Orders", channel_defaults: %{"sms" => true}}]
  end

  setup do
    ModuleRegistry.register(Orders)
    on_exit(fn -> ModuleRegistry.unregister(Orders) end)
  end

  test "the type's default applies only while nothing is stored" do
    defaults? =
      Code.ensure_loaded?(ChannelConfig) and function_exported?(ChannelConfig, :type_enabled?, 3)

    assert Account.routed?(%{}, "sms_orders") == defaults?
    refute Account.routed?(%{"types" => %{"sms_orders" => false}}, "sms_orders")
    refute Account.routed?(%{"enabled" => false}, "sms_orders")
    assert Account.routed?(%{"types" => %{"sms_orders" => true}}, "sms_orders")
    refute Account.routed?(%{}, "another")
  end
end
