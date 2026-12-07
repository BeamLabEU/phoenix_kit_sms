defmodule PhoenixKitSms.UserDeletionTest do
  use PhoenixKitSms.SmsCase

  import ExUnit.CaptureLog

  alias PhoenixKitSms.Messages

  test "the user's rows lose number, text and error text; their held rows are gone" do
    user = user_uuid!()
    other = user_uuid!()

    sent =
      insert_message!(%{
        user_uuid: user,
        status: "sent",
        error_message: "bad number +37255551234"
      })

    held = insert_message!(%{user_uuid: user, status: "held"})
    {:ok, _} = Messages.record_event(held, %{event_type: "callback"})
    theirs = insert_message!(%{user_uuid: other, status: "sent"})

    assert :ok = PhoenixKitSms.before_user_delete(user)

    assert %Message{to: "", body: "", error_message: nil, status: "sent", user_uuid: ^user} =
             reload(sent)

    assert Repo.get(Message, held.uuid) == nil
    assert Repo.aggregate(Event, :count) == 0
    assert %Message{to: "+37255551234", body: "Tere"} = reload(theirs)
  end

  test "the host's tags and the dedup key, which can name the user, go too" do
    user = user_uuid!()

    msg =
      insert_message!(%{
        user_uuid: user,
        status: "sent",
        tags: %{"order" => "7", "customer" => "Mari"},
        dedup_key: "n:source:" <> user
      })

    assert :ok = PhoenixKitSms.before_user_delete(user)

    assert %Message{tags: tags, dedup_key: nil} = reload(msg)
    assert tags == %{}
  end

  test "it runs while the module is off (core calls the hook for every module)" do
    user = user_uuid!()
    msg = insert_message!(%{user_uuid: user, status: "sent"})
    {:ok, _} = PhoenixKitSms.disable_system()

    assert :ok = PhoenixKitSms.before_user_delete(user)
    assert reload(msg).to == ""
  end

  test "a queued row of that user is not sent after the erase" do
    live!()
    user = user_uuid!()
    {:ok, msg} = PhoenixKitSms.send("+37255551234", "Tere", user_uuid: user)
    refuse_twilio()

    :ok = PhoenixKitSms.before_user_delete(user)

    assert :ok =
             Oban.Testing.perform_job(
               PhoenixKitSms.Workers.SendWorker,
               %{"message_uuid" => msg.uuid},
               repo: Repo
             )

    assert %Message{status: "blocked", error_code: "erased"} = reload(msg)
    refute_received {:twilio_request, _}
  end

  # Only the look for the tables: a schema's own queries carry a prefix fixed at
  # compile time, so a prefixed install cannot be built inside this suite.
  test "the tables are looked for in the schema core is configured with" do
    user = user_uuid!()
    msg = insert_message!(%{user_uuid: user, status: "sent"})
    Application.put_env(:phoenix_kit, :prefix, "pk_sms_elsewhere")
    on_exit(fn -> Application.delete_env(:phoenix_kit, :prefix) end)

    assert :ok = PhoenixKitSms.before_user_delete(user)

    assert reload(msg).to == "+37255551234"
  end

  # A repo that is not there: the look for the tables fails, as on a database
  # failure at exactly that moment.
  test "an erasure that cannot check the tables says so in the log" do
    user = user_uuid!()
    Application.put_env(:phoenix_kit, :repo, PhoenixKitSms.Test.NoSuchRepo)
    on_exit(fn -> Application.put_env(:phoenix_kit, :repo, Repo) end)

    log = capture_log(fn -> assert :ok = PhoenixKitSms.before_user_delete(user) end)

    assert log =~ "were not erased"
  end

  test "a user id that is not a uuid, or a user without rows, is not an error" do
    assert :ok = PhoenixKitSms.before_user_delete("nope")
    assert :ok = PhoenixKitSms.before_user_delete(Ecto.UUID.generate())
  end
end
