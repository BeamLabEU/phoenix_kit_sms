defmodule PhoenixKitSms.MessagesTest do
  use PhoenixKitSms.SmsCase

  import Ecto.Query

  alias PhoenixKit.PubSub.Manager
  alias PhoenixKitSms.Messages
  alias PhoenixKitSms.Workers.SendWorker

  defp attrs(extra \\ %{}) do
    Map.merge(
      %{
        to: "+37255551234",
        body: "Tere",
        status: "queued",
        source: "api",
        mode: "live",
        encoding: "gsm7",
        segments: 1,
        tags: %{}
      },
      extra
    )
  end

  defp jobs,
    do: Repo.all(from(j in Oban.Job, where: j.worker == ^"PhoenixKitSms.Workers.SendWorker"))

  describe "create/1" do
    test "a queued row and its job are written together; the job carries only the row's uuid" do
      assert {:ok, %Message{status: "queued", uuid: uuid}} = Messages.create(attrs())

      assert [%Oban.Job{args: args, queue: "sms"}] = jobs()
      assert args == %{"message_uuid" => uuid}
      assert_enqueued(worker: SendWorker, args: %{message_uuid: uuid})
    end

    test "held, blocked and logged rows get no job" do
      for status <- ~w(held blocked logged) do
        assert {:ok, %Message{status: ^status}} = Messages.create(attrs(%{status: status}))
      end

      assert jobs() == []
    end

    test "sync rows get no job either" do
      assert {:ok, %Message{status: "queued"}} = Messages.create(attrs(%{sync: true}))
      assert jobs() == []
    end

    test "no broadcast from inside the caller's transaction (the row is not committed yet)" do
      Manager.subscribe("phoenix_kit_sms:status")

      Repo.transaction(fn -> {:ok, _} = Messages.create(attrs()) end)
      refute_receive {:sms_status, _, _}

      {:ok, msg} = Messages.create(attrs())
      uuid = msg.uuid
      assert_receive {:sms_status, ^uuid, "queued"}
    end

    test "a row that does not validate writes nothing and enqueues nothing" do
      assert {:error, %Ecto.Changeset{}} = Messages.create(attrs(%{to: ""}))
      assert Repo.aggregate(Message, :count) == 0
      assert jobs() == []
    end

    test "a job that cannot be inserted rolls the row back (one Multi)" do
      # No Oban instance running: the job insert raises inside the transaction.
      stop_supervised!(Oban)

      assert_raise RuntimeError, fn -> Messages.create(attrs()) end
      assert Repo.aggregate(Message, :count) == 0
    end

    test "the same dedup_key returns the first row and enqueues no second job" do
      {:ok, first} = Messages.create(attrs(%{dedup_key: "n:a:b"}))
      assert {:ok, second} = Messages.create(attrs(%{dedup_key: "n:a:b", body: "other"}))

      assert second.uuid == first.uuid
      assert second.body == "Tere"
      assert Repo.aggregate(Message, :count) == 1
      assert length(jobs()) == 1
    end

    test "a dedup conflict inside an open transaction does not abort it" do
      Repo.transaction(fn ->
        {:ok, first} = Messages.create(attrs(%{dedup_key: "k1"}))
        assert {:ok, again} = Messages.create(attrs(%{dedup_key: "k1"}))
        assert again.uuid == first.uuid
        # the transaction is still usable
        assert Repo.aggregate(Message, :count) == 1
        Repo.rollback(:done)
      end)
    end

    test "rows without a dedup_key never collide" do
      {:ok, a} = Messages.create(attrs())
      {:ok, b} = Messages.create(attrs())
      assert a.uuid != b.uuid
    end
  end

  describe "transition/3" do
    test "moves forward by rank and stamps the matching time" do
      msg = insert_message!()

      assert {:ok, %Message{status: "sending"} = msg} = Messages.transition(msg, "sending", %{})

      assert {:ok, %Message{status: "sent", sent_at: %DateTime{}} = msg} =
               Messages.transition(msg, "sent", %{provider_message_id: "SM1", provider: "twilio"})

      assert {:ok, %Message{status: "delivered", delivered_at: %DateTime{}}} =
               Messages.transition(msg, "delivered", %{})
    end

    test "a late sent never overwrites delivered; a final state is never left" do
      msg = insert_message!(%{status: "delivered"})

      assert {:noop, %Message{status: "delivered"}} = Messages.transition(msg, "sent", %{})
      assert {:noop, %Message{status: "delivered"}} = Messages.transition(msg, "undelivered", %{})
      assert {:noop, %Message{status: "delivered"}} = Messages.transition(msg, "queued", %{})
      assert reload(msg).status == "delivered"
    end

    test "a stale struct does not matter: the database row decides" do
      msg = insert_message!(%{status: "sending"})
      {:ok, _} = Messages.transition(msg, "delivered", %{})

      assert {:noop, %Message{status: "delivered"}} = Messages.transition(msg, "sent", %{})
    end

    test "the same status again is a noop" do
      msg = insert_message!(%{status: "sent"})
      assert {:noop, %Message{status: "sent"}} = Messages.transition(msg, "sent", %{})
    end

    test "exactly two backward moves: sending -> queued and queued -> held" do
      sending = insert_message!(%{status: "sending"})
      assert {:ok, %Message{status: "queued"}} = Messages.transition(sending, "queued", %{})

      queued = insert_message!()

      assert {:ok, %Message{status: "held"}} =
               Messages.transition(queued, "held", %{hold_until: DateTime.utc_now()})

      sent = insert_message!(%{status: "sent"})
      assert {:noop, %Message{status: "sent"}} = Messages.transition(sent, "queued", %{})
      assert {:noop, %Message{status: "sent"}} = Messages.transition(sent, "held", %{})

      sending2 = insert_message!(%{status: "sending"})
      assert {:noop, %Message{status: "sending"}} = Messages.transition(sending2, "held", %{})
    end

    test "from: narrows the move to the status the caller read" do
      sent = insert_message!(%{status: "sent"})

      assert {:noop, %Message{status: "sent"}} =
               Messages.transition(sent, "blocked", %{}, from: "held")

      assert {:noop, %Message{status: "sent"}} =
               Messages.transition(sent, "failed", %{}, from: ["sending", "held"])

      sending = insert_message!(%{status: "sending"})

      assert {:ok, %Message{status: "failed"}} =
               Messages.transition(sending, "failed", %{}, from: "sending")
    end

    test "queued_at is replaced only by the release of a held row" do
      first = ~U[2026-01-01 10:00:00.000000Z]
      later = ~U[2026-01-05 10:00:00.000000Z]
      msg = insert_message!(%{status: "sending", queued_at: first})

      assert {:ok, %Message{queued_at: ^first} = queued} =
               Messages.transition(msg, "queued", %{queued_at: later})

      assert {:ok, %Message{queued_at: ^first} = held} =
               Messages.transition(queued, "held", %{queued_at: later})

      assert {:ok, %Message{queued_at: ^later}} =
               Messages.transition(held, "queued", %{queued_at: later}, from: "held")
    end

    test "a status timestamp is set once: a later move or write keeps the first" do
      first = ~U[2026-01-01 10:00:00.000000Z]
      msg = insert_message!(%{status: "sending", sent_at: first, provider_message_id: nil})

      Messages.update_fields(msg, %{sent_at: DateTime.utc_now()})
      assert reload(msg).sent_at == first

      assert {:ok, %Message{status: "sent", sent_at: ^first}} = Messages.transition(msg, "sent")

      fresh = insert_message!(%{status: "sending"})
      assert {:ok, %Message{sent_at: %DateTime{} = stamped}} = Messages.transition(fresh, "sent")

      assert {:ok, %Message{delivered_at: %DateTime{}, sent_at: ^stamped}} =
               Messages.transition(fresh, "delivered")
    end

    test "held -> queued is forward" do
      msg = insert_message!(%{status: "held"})
      assert {:ok, %Message{status: "queued"}} = Messages.transition(msg, "queued", %{})
    end

    test "attrs are limited to the module's own columns" do
      user = user_uuid!()
      msg = insert_message!()

      assert {:ok, moved} =
               Messages.transition(msg, "blocked", %{
                 error_code: "limit_user",
                 user_uuid: user,
                 status: "delivered",
                 uuid: Ecto.UUID.generate()
               })

      assert moved.status == "blocked"
      assert moved.error_code == "limit_user"
      assert moved.user_uuid == nil
      assert moved.uuid == msg.uuid
    end

    test "a row that is gone is a noop with the struct given" do
      msg = insert_message!()
      Repo.delete!(msg)
      assert {:noop, %Message{}} = Messages.transition(msg, "sending", %{})
    end

    test "broadcasts the new status once, only when it moved" do
      subscribe_status()
      msg = insert_message!(%{status: "sending"})

      {:ok, _} = Messages.transition(msg, "sent", %{})
      uuid = msg.uuid
      assert_receive {:sms_status, ^uuid, "sent"}

      {:noop, _} = Messages.transition(msg, "sent", %{})
      refute_receive {:sms_status, ^uuid, _}
    end
  end

  describe "record_event/2 and events" do
    test "an event is stored for a message and ordered by time" do
      msg = insert_message!()

      assert {:ok, %Event{event_type: "callback", provider_status: "sent"}} =
               Messages.record_event(msg, %{event_type: "callback", provider_status: "sent"})

      {:ok, _} =
        Messages.record_event(msg.uuid, %{event_type: "callback", provider_status: "delivered"})

      assert [%{provider_status: "sent"}, %{provider_status: "delivered"}] =
               Messages.events(msg)
    end

    test "an event for a message that does not exist is an error, not a raise" do
      assert {:error, %Ecto.Changeset{}} =
               Messages.record_event(Ecto.UUID.generate(), %{event_type: "callback"})
    end
  end

  describe "record_callback/3" do
    test "stores the event with only the whitelisted payload and moves the row" do
      msg = insert_message!(%{status: "sent", provider: "twilio", provider_message_id: "SM1"})

      parsed = %{
        provider_message_id: "SM1",
        status: "delivered",
        provider_status: "delivered",
        error_code: nil
      }

      params = %{
        "MessageSid" => "SM1",
        "MessageStatus" => "delivered",
        "AccountSid" => "AC" <> String.duplicate("a", 32),
        "ApiVersion" => "2010-04-01",
        "From" => "+3725550000",
        "To" => "+37255551234",
        "SmsSid" => "SM1"
      }

      assert {:ok, %Message{status: "delivered"}} = Messages.record_callback(msg, parsed, params)

      [event] = Messages.events(msg)
      assert event.provider_status == "delivered"

      assert event.payload == %{
               "MessageSid" => "SM1",
               "MessageStatus" => "delivered",
               "SmsSid" => "SM1"
             }
    end

    test "the provider's error text (it can hold the number) is not kept in the event" do
      msg = insert_message!(%{status: "sent", provider: "twilio", provider_message_id: "SM1"})

      parsed = %{
        provider_message_id: "SM1",
        status: "undelivered",
        provider_status: "undelivered",
        error_code: "30005"
      }

      params = %{
        "MessageSid" => "SM1",
        "ErrorCode" => "30005",
        "ErrorMessage" => "Unknown destination +37255551234"
      }

      {:ok, _} = Messages.record_callback(msg, parsed, params)

      assert [%{payload: payload}] = Messages.events(msg)
      assert payload == %{"MessageSid" => "SM1", "ErrorCode" => "30005"}
    end

    test "an identical callback is stored again only up to 20 events a message; a new kind always is" do
      msg = insert_message!(%{status: "sent", provider: "twilio", provider_message_id: "SM1"})

      parsed = %{
        provider_message_id: "SM1",
        status: "delivered",
        provider_status: "delivered",
        error_code: nil
      }

      for _ <- 1..40, do: Messages.record_callback(msg, parsed, %{"MessageSid" => "SM1"})
      assert length(Messages.events(msg)) == 20

      other = %{parsed | status: "sent", provider_status: "read"}
      Messages.record_callback(msg, other, %{"MessageSid" => "SM1"})
      assert length(Messages.events(msg)) == 21
    end

    test "a callback that does not move the status is still an event" do
      msg =
        insert_message!(%{status: "delivered", provider: "twilio", provider_message_id: "SM1"})

      parsed = %{
        provider_message_id: "SM1",
        status: "sent",
        provider_status: "sent",
        error_code: nil
      }

      assert {:noop, %Message{status: "delivered"}} =
               Messages.record_callback(msg, parsed, %{
                 "MessageSid" => "SM1",
                 "MessageStatus" => "sent"
               })

      assert length(Messages.events(msg)) == 1
    end

    test "fills the provider id of a row that does not have one yet" do
      msg = insert_message!(%{status: "sending"})

      parsed = %{
        provider_message_id: "SM9",
        status: "sent",
        provider_status: "sent",
        error_code: nil
      }

      assert {:ok, %Message{status: "sent", provider_message_id: "SM9", provider: "twilio"}} =
               Messages.record_callback(msg, parsed, %{}, provider: "twilio")
    end

    test "an error code goes to the row and to the event" do
      msg = insert_message!(%{status: "sent", provider: "twilio", provider_message_id: "SM1"})

      parsed = %{
        provider_message_id: "SM1",
        status: "undelivered",
        provider_status: "undelivered",
        error_code: "30003"
      }

      assert {:ok, %Message{status: "undelivered", error_code: "30003", failed_at: %DateTime{}}} =
               Messages.record_callback(msg, parsed, %{"ErrorCode" => "30003"})

      assert [%{error_code: "30003"}] = Messages.events(msg)
    end
  end

  describe "list/1, get/1, count_recent/2" do
    setup do
      user = user_uuid!()

      a =
        insert_message!(%{
          to: "+37255550001",
          source: "notification",
          user_uuid: user,
          status: "sent"
        })

      b = insert_message!(%{to: "+37255550002", source: "api", status: "failed"})
      c = insert_message!(%{to: "+37255550003", source: "api", status: "sent"})
      age!(c, 3 * 86_400)
      {:ok, user: user, a: a, b: b, c: c}
    end

    test "filters by status, source, user, number and period", %{user: user, a: a, b: b, c: c} do
      uuids = fn filters ->
        filters |> Messages.list() |> Map.fetch!(:entries) |> Enum.map(& &1.uuid) |> Enum.sort()
      end

      assert uuids.(%{}) == Enum.sort([a.uuid, b.uuid, c.uuid])
      assert uuids.(%{status: "failed"}) == [b.uuid]
      assert uuids.(%{source: "notification"}) == [a.uuid]
      assert uuids.(%{user_uuid: user}) == [a.uuid]
      assert uuids.(%{number: "0003"}) == [c.uuid]

      assert uuids.(%{from: DateTime.add(DateTime.utc_now(), -86_400, :second)}) ==
               Enum.sort([a.uuid, b.uuid])

      assert uuids.(%{to: DateTime.add(DateTime.utc_now(), -86_400, :second)}) == [c.uuid]
      assert uuids.(%{status: "sent", source: "api"}) == [c.uuid]
    end

    test "unknown filter values and blank ones are ignored, a bad user uuid finds nothing", %{
      a: a,
      b: b,
      c: c
    } do
      assert length(Messages.list(%{status: "", source: nil, number: " "}).entries) == 3
      assert Messages.list(%{user_uuid: "not-a-uuid"}).entries == []
      _ = {a, b, c}
    end

    test "newest first, paginated, with the totals" do
      for _ <- 1..5, do: insert_message!()

      page = Messages.list(%{page: 2, per_page: 3})
      assert %{page: 2, per_page: 3, total: 8, total_pages: 3} = page
      assert length(page.entries) == 3

      all = Messages.list(%{per_page: 100}).entries
      assert all == Enum.sort_by(all, & &1.inserted_at, {:desc, DateTime})
    end

    test "get/1 takes only a real uuid", %{a: a} do
      assert %Message{uuid: uuid} = Messages.get(a.uuid)
      assert uuid == a.uuid
      assert Messages.get("not-a-uuid") == nil
      assert Messages.get("abcdefghijklmnop") == nil
      assert Messages.get(nil) == nil
      assert Messages.get(Ecto.UUID.generate()) == nil
    end

    test "count_recent/2 counts the sending statuses of the last day, per number or for everyone" do
      for status <-
            ~w(queued sending sent delivered undelivered failed held blocked logged merged) do
        insert_message!(%{to: "+37255559999", status: status})
      end

      insert_message!(%{to: "+37255559999", status: "sent", source: "verification"})
      old = insert_message!(%{to: "+37255559999", status: "sent"})
      age!(old, 2 * 86_400)

      assert Messages.count_recent({:to, "+37255559999"}) == 5
      assert Messages.count_recent(:all) >= 5
    end

    test "count_recent/2 leaves out the row being sent and the queued rows behind it" do
      first = insert_message!(%{to: "+37255558888"})
      second = insert_message!(%{to: "+37255558888"})
      third = insert_message!(%{to: "+37255558888"})

      assert Messages.count_recent({:to, "+37255558888"}, exclude: second) == 1
      assert Messages.count_recent({:to, "+37255558888"}, exclude: first) == 0
      assert Messages.count_recent({:to, "+37255558888"}, exclude: third) == 2
    end
  end

  describe "hooks" do
    test "after_hold/1 and on_number_failure/1 exist and do not raise" do
      msg = insert_message!(%{status: "held"})
      assert Messages.after_hold(msg) == :ok
      assert Messages.on_number_failure(msg) == :ok
    end

    test "on_number_failure/1 writes one activity entry, without the number, when it switched a channel off" do
      live!()
      user = PhoenixKitSms.Fixtures.sms_user()

      msg =
        insert_message!(%{
          status: "undelivered",
          error_code: "30005",
          provider: "twilio",
          user_uuid: user.uuid
        })

      :ok = Messages.on_number_failure(msg)

      entries = Repo.all(from(e in PhoenixKit.Activity.Entry, where: e.module == "sms"))
      assert [%{action: "sms.number_failure"} = entry] = entries
      refute inspect(entry.metadata) =~ "55551234"
      assert entry.resource_uuid == msg.uuid
    end

    test "on_number_failure/1 writes nothing for a row that is nobody's confirmed number" do
      msg = insert_message!(%{status: "undelivered", error_code: "30005", provider: "twilio"})
      :ok = Messages.on_number_failure(msg)
      assert Repo.all(from(e in PhoenixKit.Activity.Entry, where: e.module == "sms")) == []
    end
  end
end
