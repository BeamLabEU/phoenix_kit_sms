defmodule PhoenixKitSms.UserDeletionTest do
  use PhoenixKitSms.SmsCase

  import ExUnit.CaptureLog

  alias PhoenixKitSms.{Config, Messages}

  # A repo whose transaction is rolled back: the write answers with an error
  # instead of raising.
  defmodule RollingBackRepo do
    @moduledoc false
    def transaction(_fun), do: {:error, :rollback}
  end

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

  describe "a step that fails does not stop the other" do
    setup do
      user = user_uuid!()
      {:ok, _} = Config.put_alert_watchers([user])
      %{user: user, msg: insert_message!(%{user_uuid: user, status: "sent"})}
    end

    # Rolled back with the sandbox.
    defp refuse_updates!(table, condition) do
      Repo.query!("""
      CREATE FUNCTION pk_sms_refuse() RETURNS trigger AS $$
      BEGIN
        IF #{condition} THEN RAISE EXCEPTION 'refused'; END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!(
        "CREATE TRIGGER pk_sms_refuse BEFORE UPDATE ON #{table} FOR EACH ROW EXECUTE FUNCTION pk_sms_refuse()"
      )
    end

    test "messages that cannot be erased: the user still leaves the watchers", %{
      user: user,
      msg: msg
    } do
      refuse_updates!("phoenix_kit_sms_messages", "true")

      log = capture_log(fn -> assert :ok = PhoenixKitSms.before_user_delete(user) end)

      assert log =~ "erasing a user's messages failed (Postgrex.Error)"
      assert reload(msg).to == "+37255551234"
      assert Config.alert_watchers() == []
    end

    test "a user who cannot be taken off the watchers: the messages are still erased", %{
      user: user,
      msg: msg
    } do
      refuse_updates!("phoenix_kit_settings", "NEW.key = 'sms_alert_watchers'")

      log = capture_log(fn -> assert :ok = PhoenixKitSms.before_user_delete(user) end)

      assert log =~ "taking a user off the alert watchers failed (Postgrex.Error)"
      assert reload(msg).to == ""
      assert Config.alert_watchers() == [user]
    end

    test "a removal that answers with an error says so, and the hook still succeeds", %{
      user: user
    } do
      Application.put_env(:phoenix_kit, :repo, RollingBackRepo)
      on_exit(fn -> Application.put_env(:phoenix_kit, :repo, Repo) end)

      log = capture_log(fn -> assert :ok = PhoenixKitSms.before_user_delete(user) end)

      assert log =~ "a deleted user was not taken off the alert watchers"
    end
  end

  test "a user id that is not a uuid, or a user without rows, is not an error" do
    assert :ok = PhoenixKitSms.before_user_delete("nope")
    assert :ok = PhoenixKitSms.before_user_delete(Ecto.UUID.generate())
  end
end
