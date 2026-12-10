defmodule PhoenixKitSms.NumberFailureTest do
  @moduledoc """
  A number-level permanent failure switches the person's SMS channel off (R14),
  and only while the failed row's number is still the person's current
  confirmed one (R28). Account-level and unknown codes never do.
  """

  use PhoenixKitSms.SmsCase

  alias PhoenixKitSms.Messages

  import Ecto.Query
  import PhoenixKitSms.Fixtures

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Notifications.ChannelConfig
  alias PhoenixKitSms.Workers.SendWorker

  setup do
    live!()
    {:ok, user: sms_user(number: "+37255551234")}
  end

  defp failed!(user, attrs \\ %{}) do
    insert_message!(
      Map.merge(
        %{
          status: "undelivered",
          provider: "twilio",
          error_code: "30005",
          user_uuid: user.uuid,
          to: "+37255551234",
          source: "notification"
        },
        attrs
      )
    )
  end

  defp entries, do: Repo.all(from(e in Entry, where: e.action == "sms.number_failure"))

  test "a number-level code for the current number switches the channel off with a reason", %{
    user: user
  } do
    assert :ok = Messages.on_number_failure(failed!(user))

    config = sms_config(user)
    assert config["enabled"] == false
    assert config["status"] == "disabled"
    assert config["disabled_reason"] == PhoenixKitSms.Account.number_failure_reason()
    refute inspect(config["disabled_reason"]) =~ "37255551234"

    refute PhoenixKitSms.NotificationChannel.configured?(user.uuid, config) and
             ChannelConfig.enabled?(config)

    # the person's own choices are not touched
    assert config["types"] == %{"test.type" => true}
    assert config["phone"] == "+37255551234"
  end

  test "one activity entry, without the number", %{user: user} do
    row = failed!(user)
    assert :ok = Messages.on_number_failure(row)

    assert :ok = Messages.on_number_failure(failed!(user))
    assert [entry] = entries()
    assert entry.resource_uuid == row.uuid
    assert entry.metadata["error_code"] == "30005"
    refute inspect(entry) =~ "55551234"
  end

  test "an old number: the channel is left as it is (R28)", %{user: user} do
    row = failed!(user, %{to: "+37255550000"})
    assert :ok = Messages.on_number_failure(row)

    config = sms_config(user)
    assert config["enabled"] == true
    refute Map.has_key?(config, "disabled_reason")
  end

  test "an unknown code never switches it off (R14)", %{user: user} do
    assert :ok = Messages.on_number_failure(failed!(user, %{error_code: "99999"}))
    assert sms_config(user)["enabled"] == true
  end

  test "the activity entry is written only when the channel was switched off", %{user: user} do
    # a number that is not the person's: no change, no entry
    assert :ok = Messages.on_number_failure(failed!(user, %{to: "+37255559999"}))
    assert entries() |> Enum.filter(&(&1.metadata["channel_off"] == false)) == []
    assert sms_config(user)["enabled"] == true

    # an account-level code: no entry either
    assert :ok = Messages.on_number_failure(failed!(user, %{error_code: "20003"}))
    assert entries() == [] or Enum.all?(entries(), & &1.metadata["channel_off"])

    # the current number: switched off and recorded, once
    assert :ok = Messages.on_number_failure(failed!(user))
    assert [entry] = entries()
    assert entry.metadata["channel_off"] == true
    refute inspect(entry.metadata) =~ "5555"
  end

  test "an account-level code never switches it off", %{user: user} do
    for code <- ["20003", "20429", "30003"] do
      assert :ok = Messages.on_number_failure(failed!(user, %{error_code: code}))
    end

    assert sms_config(user)["enabled"] == true
  end

  test "a row without a person, or of a person who is gone, changes nothing", %{user: user} do
    assert :ok = Messages.on_number_failure(failed!(user, %{user_uuid: nil, source: "api"}))
    assert :ok = Messages.on_number_failure(%{failed!(user) | user_uuid: Ecto.UUID.generate()})
    assert sms_config(user)["enabled"] == true
  end

  test "a row of a verification message to a number not yet confirmed changes nothing", %{
    user: user
  } do
    row = failed!(user, %{source: "verification", to: "+37255559999"})
    assert :ok = Messages.on_number_failure(row)
    assert sms_config(user)["enabled"] == true
  end

  test "after the person confirms again the channel is on (see Verification)", %{user: user} do
    Messages.on_number_failure(failed!(user))
    assert sms_config(user)["enabled"] == false

    {:ok, :sent} =
      PhoenixKitSms.Verification.request_code(
        user,
        "+37255551234",
        %{"user_token" => "t", "pk_session_accounts" => ["t"]}
      )

    assert_received {:twilio_request, %{form: %{"Body" => body}}}
    [code] = Regex.run(~r/\d{6}/, body)

    assert :ok =
             PhoenixKitSms.Verification.confirm(user, code, %{
               "user_token" => "t",
               "pk_session_accounts" => ["t"]
             })

    config = sms_config(user)
    assert config["enabled"] == true
    refute Map.has_key?(config, "disabled_reason")
  end

  describe "from the send step" do
    test "the provider refuses the person's current number: the channel goes off", %{user: user} do
      stub_twilio(fn _ -> {400, %{"code" => 21_211, "message" => "invalid number"}} end)

      {:ok, row} =
        PhoenixKitSms.send("+37255551234", "Tere", user_uuid: user.uuid, source: "notification")

      assert :ok = perform_job(SendWorker, %{"message_uuid" => row.uuid})

      assert %Message{status: "failed", error_code: "21211"} = reload(row)
      assert sms_config(user)["enabled"] == false
      assert [_one] = entries()
    end

    test "the provider refuses an old number: the channel stays", %{user: user} do
      stub_twilio(fn _ -> {400, %{"code" => 21_211, "message" => "invalid number"}} end)

      {:ok, row} =
        PhoenixKitSms.send("+37255550000", "Tere", user_uuid: user.uuid)

      assert :ok = perform_job(SendWorker, %{"message_uuid" => row.uuid})

      assert %Message{status: "failed", error_code: "21211"} = reload(row)
      assert sms_config(user)["enabled"] == true
    end

    test "a provider that refuses with an unknown code: the row fails, the channel stays", %{
      user: user
    } do
      stub_twilio(fn _ -> {400, %{"code" => 99_999, "message" => "something"}} end)

      {:ok, row} =
        PhoenixKitSms.send("+37255551234", "Tere", user_uuid: user.uuid, source: "notification")

      assert :ok = perform_job(SendWorker, %{"message_uuid" => row.uuid})

      assert %Message{status: "failed"} = reload(row)
      assert sms_config(user)["enabled"] == true
    end
  end
end
