defmodule PhoenixKitSms.SchemasTest do
  use PhoenixKitSms.DataCase, async: false

  alias PhoenixKitSms.Schemas.{Event, Message}

  @valid_msg %{to: "+37255551234", body: "Tere"}

  test "statuses" do
    assert Enum.sort(Message.statuses()) ==
             Enum.sort(
               ~w(queued sending sent delivered undelivered failed held merged blocked logged)
             )
  end

  test "rank moves forward: held < queued < sending < sent < delivered or undelivered" do
    assert Message.rank("held") < Message.rank("queued")
    assert Message.rank("queued") < Message.rank("sending")
    assert Message.rank("sending") < Message.rank("sent")
    assert Message.rank("sent") < Message.rank("delivered")
    assert Message.rank("delivered") == Message.rank("undelivered")
  end

  test "every status has a rank, an unknown one has none that could win" do
    for status <- Message.statuses(), do: assert(is_integer(Message.rank(status)), status)
    assert Message.rank("bogus") == -1
  end

  test "final states" do
    for status <- ~w(delivered undelivered failed merged blocked logged) do
      assert Message.final?(status), status
    end

    for status <- ~w(queued sending sent held) do
      refute Message.final?(status), status
    end

    assert Message.final?(%Message{status: "delivered"})
    refute Message.final?(%Message{status: "sent"})
  end

  describe "create_changeset/1" do
    @valid %{to: "+37255551234", body: "Tere"}

    test "builds a row with defaults and writes it" do
      assert {:ok, message} = Message.create_changeset(@valid) |> Repo.insert()
      assert message.status == "queued"
      assert message.source == "api"
      assert message.attempts == 0
      assert message.tags == %{}
      assert {:ok, _} = Ecto.UUID.cast(message.uuid)
    end

    test "requires to and body, validates status, encoding and lengths" do
      assert %{to: ["can't be blank"], body: ["can't be blank"]} =
               errors_on(Message.create_changeset(%{}))

      assert %{status: [_]} =
               errors_on(Message.create_changeset(Map.put(@valid, :status, "bogus")))

      assert %{encoding: [_]} =
               errors_on(Message.create_changeset(Map.put(@valid, :encoding, "latin1")))
    end

    test "a second row with the same dedup_key is a changeset error, not a crash" do
      attrs = Map.put(@valid, :dedup_key, "n:a:b")
      assert {:ok, _} = Message.create_changeset(attrs) |> Repo.insert()
      assert {:error, changeset} = Message.create_changeset(attrs) |> Repo.insert()
      assert %{dedup_key: [_]} = errors_on(changeset)
    end

    test "the same provider id twice is a changeset error" do
      attrs = Map.merge(@valid, %{provider: "twilio", provider_message_id: "SM1"})
      assert {:ok, _} = Message.create_changeset(attrs) |> Repo.insert()
      assert {:error, changeset} = Message.create_changeset(attrs) |> Repo.insert()
      assert %{provider_message_id: [_]} = errors_on(changeset)
    end
  end

  describe "foreign keys" do
    defp insert_user do
      %{rows: [[uuid]]} =
        Repo.query!(
          "INSERT INTO phoenix_kit_users (email, hashed_password, inserted_at, updated_at) " <>
            "VALUES ($1, 'x', now(), now()) RETURNING uuid",
          ["sms-fk-#{System.unique_integer([:positive])}@example.test"]
        )

      Ecto.UUID.load!(uuid)
    end

    test "deleting a user keeps the message and clears its user" do
      user_uuid = insert_user()

      {:ok, message} =
        Message.create_changeset(Map.put(@valid_msg, :user_uuid, user_uuid)) |> Repo.insert()

      Repo.query!("DELETE FROM phoenix_kit_users WHERE uuid = $1", [Ecto.UUID.dump!(user_uuid)])

      assert %Message{user_uuid: nil, to: "+37255551234"} = Repo.get!(Message, message.uuid)
    end

    test "deleting a message deletes its events" do
      {:ok, message} = Message.create_changeset(@valid_msg) |> Repo.insert()

      {:ok, _} =
        Repo.insert(
          Event.changeset(%Event{message_uuid: message.uuid}, %{event_type: "callback"})
        )

      Repo.delete!(message)
      assert Repo.aggregate(Event, :count) == 0
    end
  end

  describe "create_changeset/1 takes internal attributes only" do
    test "source, mode and status only take their known values" do
      for {field, value} <- [source: "sms", mode: "prod", status: "done", encoding: "x"] do
        assert %{^field => ["is invalid"]} =
                 errors_on(Message.create_changeset(Map.put(@valid_msg, field, value)))
      end

      for {field, value} <- [source: "verification", mode: "allowlist"] do
        assert errors_on(Message.create_changeset(Map.put(@valid_msg, field, value))) == %{}
      end
    end

    test "string-keyed params are not read" do
      changeset =
        Message.create_changeset(%{
          "to" => "+37255551234",
          "body" => "x",
          "status" => "delivered"
        })

      assert %{to: ["can't be blank"]} = errors_on(changeset)
    end

    test "a value longer than its column is a changeset error, not a Postgres raise" do
      for {field, size} <- [
            provider_message_id: 65,
            error_code: 65,
            type_key: 129,
            to: 33,
            dedup_key: 256
          ] do
        attrs = Map.put(@valid_msg, field, String.duplicate("x", size))
        assert %{^field => [_]} = errors_on(Message.create_changeset(attrs)), inspect(field)
      end
    end
  end

  describe "Event.changeset/2" do
    test "belongs to a message and takes a payload" do
      {:ok, message} = Message.create_changeset(@valid_msg) |> Repo.insert()

      assert {:ok, event} =
               %Event{message_uuid: message.uuid}
               |> Event.changeset(%{
                 event_type: "callback",
                 provider_status: "delivered",
                 payload: %{"MessageStatus" => "delivered"},
                 occurred_at: ~U[2026-12-02 10:00:00.000000Z]
               })
               |> Repo.insert()

      assert event.payload == %{"MessageStatus" => "delivered"}
    end

    test "requires an event type and a message" do
      assert %{event_type: ["can't be blank"], message_uuid: ["can't be blank"]} =
               errors_on(Event.changeset(%Event{}, %{}))
    end

    test "a callback value longer than its column is a changeset error" do
      {:ok, message} = Message.create_changeset(@valid_msg) |> Repo.insert()

      changeset =
        Event.changeset(%Event{message_uuid: message.uuid}, %{
          event_type: "callback",
          error_code: String.duplicate("9", 65)
        })

      assert %{error_code: [_]} = errors_on(changeset)
    end
  end
end
