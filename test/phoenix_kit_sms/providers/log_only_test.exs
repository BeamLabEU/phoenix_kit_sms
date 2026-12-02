defmodule PhoenixKitSms.Providers.LogOnlyTest do
  use ExUnit.Case, async: true

  alias PhoenixKitSms.Providers.LogOnly

  test "send never leaves: it answers a local id and the status sent" do
    assert {:ok, %{provider_message_id: id, status: "sent", segments: 1}} =
             LogOnly.send(%{to: "+37255551234", body: "Tere"}, %{}, [])

    assert is_binary(id) and id != ""

    assert {:ok, %{provider_message_id: id2}} =
             LogOnly.send(%{to: "+37255551234", body: "Tere"}, %{}, [])

    assert id != id2
  end

  test "segments follow the body" do
    assert {:ok, %{segments: 2}} =
             LogOnly.send(%{to: "+37255551234", body: String.duplicate("я", 71)}, %{}, [])
  end

  test "it has no callbacks" do
    assert LogOnly.verify_callback("https://x/", %{}, [], %{}) == :error
    assert LogOnly.parse_callback(%{"MessageSid" => "x", "MessageStatus" => "sent"}) == :ignore
    assert LogOnly.provider_key() == "log_only"
    assert LogOnly.capability() == :sms_send
  end
end
