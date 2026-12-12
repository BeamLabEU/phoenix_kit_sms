defmodule PhoenixKitSms.SendTest do
  use PhoenixKitSms.SmsCase

  import ExUnit.CaptureLog
  import Ecto.Query

  alias PhoenixKitSms.Workers.SendWorker

  defp jobs,
    do: Repo.all(from(j in Oban.Job, where: j.worker == ^"PhoenixKitSms.Workers.SendWorker"))

  describe "modes" do
    test "log_only (the default): the row is logged, no provider call, no job" do
      refute_receive {:twilio_request, _}

      assert {:ok, %Message{status: "logged", mode: "log_only", to: "+37255551234"}} =
               PhoenixKitSms.send("+372 5555 1234", "Tere", [])

      assert jobs() == []
      refute_received {:twilio_request, _}
    end

    test "a mode that cannot be read is not log_only: an error, and no row" do
      live!()
      # the first setting read succeeds, the ones after it fail
      settings_unreadable_after!("phoenix_kit_settings")

      assert {:error, :settings_unreadable} = PhoenixKitSms.send("+37255551234", "Tere", [])

      assert Repo.aggregate(Message, :count) == 0
      assert jobs() == []
    end

    test "allowlist: a number off the list is blocked, one on the list is queued" do
      put_config!(:mode, "allowlist")
      put_config!(:allowlist, ["+37255551234"])

      assert {:ok, %Message{status: "blocked", error_code: "not_allowed"}} =
               PhoenixKitSms.send("+37255559999", "Tere", [])

      assert {:ok, %Message{status: "queued"}} = PhoenixKitSms.send("+37255551234", "Tere", [])
      assert length(jobs()) == 1
    end

    test "live: a queued row and exactly one job on the sms queue" do
      live!()

      assert {:ok, %Message{status: "queued", uuid: uuid, mode: "live", queued_at: %DateTime{}}} =
               PhoenixKitSms.send("+37255551234", "Tere", [])

      assert_enqueued(worker: SendWorker, queue: "sms", args: %{message_uuid: uuid})
      assert length(jobs()) == 1
    end

    test "the module off: an error, no row" do
      {:ok, _} = PhoenixKitSms.disable_system()

      assert {:error, :disabled} = PhoenixKitSms.send("+37255551234", "Tere", [])
      assert Repo.aggregate(Message, :count) == 0
      assert jobs() == []
    end
  end

  describe "input" do
    test "a number without a country code or a garbage number is refused" do
      assert {:error, :invalid_number} = PhoenixKitSms.send("5555 1234", "Tere", [])
      assert {:error, :invalid_number} = PhoenixKitSms.send("+abc", "Tere", [])
      assert {:error, :invalid_number} = PhoenixKitSms.send(nil, "Tere", [])
      assert Repo.aggregate(Message, :count) == 0
    end

    test "an empty or non-text body is refused" do
      assert {:error, :empty_body} = PhoenixKitSms.send("+37255551234", "", [])
      assert {:error, :empty_body} = PhoenixKitSms.send("+37255551234", "  \n ", [])
      assert {:error, :empty_body} = PhoenixKitSms.send("+37255551234", nil, [])
    end

    test "control characters are replaced, a text of nothing else is empty, invalid UTF-8 is refused" do
      assert {:ok, %Message{body: "a b"}} = PhoenixKitSms.send("+37255551234", "a\u0000b", [])
      assert {:ok, %Message{body: "a b c"}} = PhoenixKitSms.send("+37255551234", "a\tb\rc", [])
      assert {:ok, %Message{body: "a\nb"}} = PhoenixKitSms.send("+37255551234", "a\nb", [])
      assert {:ok, %Message{body: "ab"}} = PhoenixKitSms.send("+37255551234", "a\u200Bb", [])
      assert {:error, :empty_body} = PhoenixKitSms.send("+37255551234", "\u0000\u0001", [])
      assert {:error, :invalid_body} = PhoenixKitSms.send("+37255551234", <<0xFF, 0xFE>>, [])
      assert {:error, :invalid_body} = PhoenixKitSms.send("+37255551234", "ok" <> <<0xC3>>, [])
    end

    test "Postgres-incompatible text in metadata is rejected before insert" do
      assert {:error, :invalid_tags} =
               PhoenixKitSms.send("+37255551234", "OK", tags: %{nested: ["a\0b"]})

      for key <- [:type_key, :dedup_key], value <- ["a\0b", <<255>>] do
        assert {:error, %Ecto.Changeset{} = changeset} =
                 PhoenixKitSms.send("+37255551234", "OK", [{key, value}])

        assert changeset.errors[key]
      end

      assert Repo.aggregate(Message, :count) == 0
    end

    test "tags must be a small JSON map" do
      send = &PhoenixKitSms.send("+37255551234", "Tere", tags: &1)

      assert {:ok, %Message{tags: %{"a" => [1, "x", nil, true]}}} =
               send.(%{a: [1, "x", nil, true]})

      assert {:ok, %Message{tags: %{}}} = send.(nil)
      assert {:error, :invalid_tags} = send.(%{a: self()})
      assert {:error, :invalid_tags} = send.(%{a: {1, 2}})
      assert {:error, :invalid_tags} = send.(%{a: make_ref()})
      assert {:error, :invalid_tags} = send.([:not, :a, :map])
      assert {:error, :invalid_tags} = send.("tags")
      assert {:error, :invalid_tags} = send.(Map.new(1..21, &{"k#{&1}", 1}))
      assert {:error, :invalid_tags} = send.(%{"big" => String.duplicate("x", 5000)})
      assert {:ok, _} = send.(Map.new(1..20, &{"k#{&1}", 1}))
    end

    test "a notification needs its person" do
      assert {:error, %Ecto.Changeset{errors: errors}} =
               PhoenixKitSms.send("+37255551234", "Tere", source: "notification")

      assert Keyword.has_key?(errors, :user_uuid)
    end

    test "the row records encoding, segments, source, tags, user and type" do
      user = user_uuid!()

      assert {:ok, msg} =
               PhoenixKitSms.send("+37255551234", "Привет",
                 user_uuid: user,
                 source: "notification",
                 tags: %{order: "A-1"},
                 type_key: "orders.new",
                 notification_uuid: Ecto.UUID.generate()
               )

      assert %Message{
               encoding: "ucs2",
               segments: 1,
               source: "notification",
               user_uuid: ^user,
               type_key: "orders.new",
               tags: %{"order" => "A-1"}
             } = msg
    end

    test "an unknown source is refused through the changeset" do
      assert {:error, %Ecto.Changeset{}} =
               PhoenixKitSms.send("+37255551234", "Tere", source: "spam")
    end

    test "the text is cut to the module's limit (480 characters)" do
      {:ok, msg} = PhoenixKitSms.send("+37255551234", String.duplicate("a", 700), [])
      assert String.length(msg.body) <= 480
    end

    test "the sending connection comes from the setting unless given" do
      {:ok, %Message{integration_uuid: integration}} =
        PhoenixKitSms.send("+37255551234", "Tere", [])

      assert integration == PhoenixKitSms.Config.integration_uuid()

      other = Ecto.UUID.generate()

      assert {:ok, %Message{integration_uuid: ^other}} =
               PhoenixKitSms.send("+37255551234", "Tere", integration_uuid: other)
    end

    test "host tags cannot set the module's own reserved flag" do
      live!()
      {:ok, msg} = PhoenixKitSms.send("+37255551234", "Tere", tags: %{"_respect_window" => true})
      refute PhoenixKitSms.Messages.respect_window?(msg)
    end
  end

  describe "window" do
    setup do
      live!()
      :ok
    end

    test "respect_window outside the window: held with hold_until, no job" do
      closed_window!()

      assert {:ok, %Message{status: "held", hold_until: %DateTime{} = until} = msg} =
               PhoenixKitSms.send("+37255551234", "Tere", respect_window: true)

      assert DateTime.compare(until, DateTime.utc_now()) == :gt
      assert PhoenixKitSms.Messages.respect_window?(msg)
      assert jobs() == []
    end

    test "respect_window without a usable timezone: held without a release time (fails closed)" do
      put_config!(:window_enabled, true)
      put_config!(:timezone, "")
      legacy_site_zone!()

      assert {:ok, %Message{status: "held", hold_until: nil}} =
               PhoenixKitSms.send("+37255551234", "Tere", respect_window: true)

      assert jobs() == []
    end

    test "inside the window, or without respect_window, the row is queued" do
      assert {:ok, %Message{status: "queued"}} =
               PhoenixKitSms.send("+37255551234", "Tere", respect_window: true)

      closed_window!()
      assert {:ok, %Message{status: "queued"}} = PhoenixKitSms.send("+37255551234", "Tere", [])
    end
  end

  describe "dedup_key" do
    test "two sends with the same key make one row and one job" do
      live!()

      assert {:ok, first} = PhoenixKitSms.send("+37255551234", "Tere", dedup_key: "n:a:b")
      assert {:ok, second} = PhoenixKitSms.send("+37255551234", "Teine", dedup_key: "n:a:b")

      assert first.uuid == second.uuid
      assert Repo.aggregate(Message, :count) == 1
      assert length(jobs()) == 1
    end

    test "a blank key is no key" do
      live!()
      {:ok, a} = PhoenixKitSms.send("+37255551234", "Tere", dedup_key: "")
      {:ok, b} = PhoenixKitSms.send("+37255551234", "Tere", dedup_key: "")
      assert a.uuid != b.uuid
      assert a.dedup_key == nil
    end
  end

  describe "verification (sync, masked)" do
    setup do
      live!()
      :ok
    end

    test "verification requires a commit before the provider call" do
      assert {:ok, {:error, :in_transaction}} =
               Repo.transaction(fn ->
                 PhoenixKitSms.send("+37255551234", "Code 123456",
                   source: "verification",
                   mask: "123456"
                 )
               end)

      refute_received {:twilio_request, _}
      assert Repo.aggregate(Message, :count) == 0
    end

    test "is sent inside the caller: no job, the provider got the real text, the log has the mask" do
      assert {:ok, %Message{status: "sent", source: "verification"} = msg} =
               PhoenixKitSms.send("+37255551234", "Your code: 123456",
                 source: "verification",
                 sync: true,
                 mask: "123456"
               )

      assert_received {:twilio_request, %{form: %{"Body" => "Your code: 123456"}}}
      assert msg.body == "Your code: ••••••"
      assert reload(msg).body == "Your code: ••••••"
      assert msg.attempts == 1
      assert msg.provider_message_id
      assert jobs() == []
      refute inspect(Repo.all(from(m in Message, select: m.body))) =~ "123456"
    end

    test "without sync: true it is still synchronous (the real text exists only in the caller)" do
      assert {:ok, %Message{status: "sent"}} =
               PhoenixKitSms.send("+37255551234", "Code 654321",
                 source: "verification",
                 mask: "654321"
               )

      assert jobs() == []
      assert_received {:twilio_request, %{form: %{"Body" => "Code 654321"}}}
    end

    test "log_only honours the mode: logged, nothing sent, text masked" do
      put_config!(:mode, "log_only")

      assert {:ok, %Message{status: "logged", body: "Code ••••••"}} =
               PhoenixKitSms.send("+37255551234", "Code 123456",
                 source: "verification",
                 mask: "123456"
               )

      refute_received {:twilio_request, _}
    end

    test "allowlist: a number off the list is blocked and never sent" do
      put_config!(:mode, "allowlist")

      assert {:ok, %Message{status: "blocked", error_code: "not_allowed"}} =
               PhoenixKitSms.send("+37255559999", "Code 123456",
                 source: "verification",
                 mask: "123456"
               )

      refute_received {:twilio_request, _}
    end

    test "ignores the working window" do
      closed_window!()

      assert {:ok, %Message{status: "sent"}} =
               PhoenixKitSms.send("+37255551234", "Code 123456",
                 source: "verification",
                 respect_window: true,
                 mask: "123456"
               )
    end

    test "is outside the cap per number, and stopped by the site's cap like any message" do
      put_config!(:limit_user_day, 1)
      put_config!(:limit_global_day, 3)
      insert_message!(%{status: "sent"})

      for code <- ["123456", "222222"] do
        assert {:ok, %Message{status: "sent"}} =
                 PhoenixKitSms.send("+37255551234", "Code #{code}",
                   source: "verification",
                   mask: code
                 )

        assert_received {:twilio_request, _}
      end

      assert {:ok, %Message{status: "blocked", error_code: "limit_global"}} =
               PhoenixKitSms.send("+37255551234", "Code 333333",
                 source: "verification",
                 mask: "333333"
               )

      refute_received {:twilio_request, _}
    end

    test "a mask that is not in the text is refused (it would store the code in clear)" do
      assert {:error, :invalid_mask} =
               PhoenixKitSms.send("+37255551234", "Code 123456",
                 source: "verification",
                 mask: "999999"
               )

      assert Repo.aggregate(Message, :count) == 0
      refute_received {:twilio_request, _}
    end

    test "a verification text without a mask is refused" do
      assert {:error, :invalid_mask} =
               PhoenixKitSms.send("+37255551234", "Code 123456", source: "verification")
    end

    test "an exception before the call: an error, and the row is failed, not left queued" do
      Repo.query!("""
      CREATE FUNCTION pk_sms_boom() RETURNS trigger AS $$
      BEGIN
        IF NEW.status = 'sending' THEN RAISE EXCEPTION 'boom'; END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!(
        "CREATE TRIGGER pk_sms_boom BEFORE UPDATE ON phoenix_kit_sms_messages FOR EACH ROW EXECUTE FUNCTION pk_sms_boom()"
      )

      refuse_twilio()

      capture_log(fn ->
        assert {:error, :send_failed} =
                 PhoenixKitSms.send("+37255551234", "Code 123456",
                   source: "verification",
                   mask: "123456"
                 )
      end)

      assert [%Message{status: "failed", error_code: "send_failed", body: "Code ••••••"}] =
               Repo.all(Message)

      refute_received {:twilio_request, _}
    end

    test "a provider failure comes back as a failed row (no retry without a job)" do
      stub_twilio(fn _ -> {503, %{"code" => 20_500, "message" => "down", "status" => 503}} end)

      assert {:ok, %Message{status: "failed"}} =
               PhoenixKitSms.send("+37255551234", "Code 123456",
                 source: "verification",
                 mask: "123456"
               )

      assert jobs() == []
    end

    test "the segment count comes from the real text" do
      assert {:ok, %Message{segments: 1, encoding: "gsm7"}} =
               PhoenixKitSms.send("+37255551234", "Code 123456",
                 source: "verification",
                 mask: "123456"
               )
    end
  end
end
