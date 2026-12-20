defmodule PhoenixKitSms.Workers.SendWorkerTest do
  use PhoenixKitSms.SmsCase

  import ExUnit.CaptureLog
  import Ecto.Query

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Integrations
  alias PhoenixKitSms.Providers.Twilio
  alias PhoenixKitSms.Workers.SendWorker

  setup do
    live!()
    :ok
  end

  defp queued!(attrs \\ []) do
    {:ok, msg} = PhoenixKitSms.send("+37255551234", "Tere", attrs)
    assert msg.status == "queued"
    msg
  end

  defp capture_log_result(fun) do
    test = self()
    capture_log(fn -> send(test, {:result, fun.()}) end)
    assert_received {:result, result}
    result
  end

  defp run(%Message{uuid: uuid}), do: perform_job(SendWorker, %{"message_uuid" => uuid})

  defp activity(action \\ nil) do
    query = from(e in Entry, where: e.module == "sms")
    query = if action, do: from(e in query, where: e.action == ^action), else: query
    Repo.all(query)
  end

  describe "the happy path" do
    test "the provider is called once, with the callback address; the row ends sent with the provider's ids" do
      msg = queued!()

      assert :ok = run(msg)

      assert_received {:twilio_request, %{path: path, form: form}}
      assert path =~ "/Messages.json"
      assert form["To"] == "+37255551234"
      assert form["Body"] == "Tere"
      assert form["From"] == "+3725550000"
      assert form["StatusCallback"] =~ msg.uuid
      assert form["StatusCallback"] =~ PhoenixKitSms.Config.integration_uuid()
      assert String.starts_with?(form["StatusCallback"], "https://sms.example.org")
      refute_received {:twilio_request, _}

      assert %Message{
               status: "sent",
               attempts: 1,
               provider: "twilio",
               sender: "+3725550000",
               provider_message_id: "SM" <> _,
               sent_at: %DateTime{},
               segments: 1
             } = reload(msg)
    end

    test "the request is made after the commit, with the row already sending (R23)" do
      test = self()
      msg = queued!()

      stub_twilio(fn _form ->
        send(test, {:during_call, reload(msg).status, Repo.in_transaction?()})
        default_reply(%{})
      end)

      assert :ok = run(msg)

      assert_received {:during_call, "sending", false}
      assert reload(msg).status == "sent"
    end

    test "no public address: no StatusCallback is sent, the row is still sent" do
      site_url!("http://localhost:4000")
      msg = queued!()

      assert :ok = run(msg)
      assert_received {:twilio_request, %{form: form}}
      refute Map.has_key?(form, "StatusCallback")
      assert reload(msg).status == "sent"
    end

    test "a status change is broadcast after the commit" do
      subscribe_status()
      msg = queued!()
      uuid = msg.uuid

      :ok = run(msg)

      assert_received {:sms_status, ^uuid, "sending"}
      assert_received {:sms_status, ^uuid, "sent"}
    end

    test "a final failure in the create response records the code and alerts once" do
      stub_twilio(fn _ ->
        {201, %{"sid" => "SM1", "status" => "failed", "error_code" => 30_002}}
      end)

      msg = queued!()
      assert :ok = run(msg)

      assert %Message{status: "failed", error_code: "30002", provider_message_id: "SM1"} =
               reload(msg)

      assert [_] = activity("sms.account_failure")
    end

    test "a pending or invalid segment count preserves the estimate and the accepted SID" do
      for count <- [0, "0", -1, 2_147_483_648, "2147483648"] do
        msg = queued!()
        sid = "SM" <> String.replace(msg.uuid, "-", "")
        stub_twilio(fn _ -> {201, %{"sid" => sid, "num_segments" => count}} end)

        assert :ok = run(msg)
        assert %Message{status: "sent", segments: 1, provider_message_id: ^sid} = reload(msg)
      end
    end

    test "Twilio's own words are mapped to the module's (queued -> sent, delivered stays delivered)" do
      stub_twilio(fn _ ->
        {201, %{"sid" => "SM1", "status" => "delivered", "num_segments" => "2"}}
      end)

      msg = queued!()
      :ok = run(msg)
      assert %Message{status: "delivered", segments: 2, provider_message_id: "SM1"} = reload(msg)
    end
  end

  describe "the gate is run again" do
    test "unreadable settings leave a queued message available for an Oban retry" do
      msg = queued!()
      settings_unreadable!()
      assert {:error, _} = run(msg)
      assert reload(msg).status == "queued"
      refute_received {:twilio_request, _}

      settings_readable!()
      assert :ok = run(msg)
      assert reload(msg).status == "sent"
    end

    for change <- [%{"enabled" => false}, %{"types" => %{}}, %{"phone" => "+37255559999"}] do
      test "a queued notification respects a later change to #{inspect(change)}" do
        user = PhoenixKitSms.Fixtures.sms_user()
        msg = queued!(source: "notification", user_uuid: user.uuid, type_key: "test.type")
        PhoenixKitSms.Fixtures.put_sms_config(user, unquote(Macro.escape(change)))

        assert :ok = run(msg)
        assert %Message{status: "blocked", error_code: "turned_off", attempts: 0} = reload(msg)
        refute_received {:twilio_request, _}
      end
    end

    test "mode switched to log_only after queueing: logged, no provider call" do
      msg = queued!()
      put_config!(:mode, "log_only")
      refuse_twilio()

      assert :ok = run(msg)
      assert reload(msg).status == "logged"
      refute_received {:twilio_request, _}
    end

    test "mode switched to allowlist and the number is not on it: blocked" do
      msg = queued!()
      put_config!(:mode, "allowlist")
      refuse_twilio()

      assert :ok = run(msg)
      assert %Message{status: "blocked", error_code: "not_allowed"} = reload(msg)
      refute_received {:twilio_request, _}
    end

    test "a row queued inside the window and run after it closed is held, not sent" do
      msg = queued!(respect_window: true)
      closed_window!()
      refuse_twilio()

      assert :ok = run(msg)
      assert %Message{status: "held", hold_until: %DateTime{}} = reload(msg)
      assert PhoenixKitSms.Messages.respect_window?(reload(msg))
      refute_received {:twilio_request, _}
    end

    test "the held cap also applies when the window closes after queueing" do
      user = user_uuid!()
      msg = queued!(respect_window: true, user_uuid: user)
      for _ <- 1..50, do: insert_message!(%{status: "held", user_uuid: user})
      closed_window!()

      assert :ok = run(msg)
      assert %Message{status: "blocked", error_code: "held_overflow"} = reload(msg)
      refute_received {:twilio_request, _}
    end

    test "a window that cannot be evaluated holds without a release time" do
      msg = queued!(respect_window: true)
      put_config!(:window_enabled, true)
      put_config!(:timezone, "")
      legacy_site_zone!()
      refuse_twilio()

      assert :ok = run(msg)
      assert %Message{status: "held", hold_until: nil} = reload(msg)
      refute_received {:twilio_request, _}
    end

    test "a row without respect_window is sent when the window is closed" do
      msg = queued!()
      closed_window!()
      assert :ok = run(msg)
      assert reload(msg).status == "sent"
    end
  end

  describe "what is on entry" do
    test "a caller transaction cannot roll back the send marker after HTTP" do
      msg = queued!()

      assert {:error, :undo} =
               Repo.transaction(fn ->
                 SendWorker.run(msg.uuid)
                 Repo.rollback(:undo)
               end)

      refute_received {:twilio_request, _}
      assert reload(msg).status == "queued"
      assert :ok = run(msg)
      assert_received {:twilio_request, _}
    end

    test "a row that is already sending is not sent again (R23)" do
      msg = insert_message!(%{status: "sending", attempts: 1})
      refuse_twilio()

      assert :ok = run(msg)
      assert %Message{status: "sending", attempts: 1} = reload(msg)
      refute_received {:twilio_request, _}
    end

    test "rows that are not queued (held, final) are left alone" do
      refuse_twilio()

      for status <- ~w(held sent delivered failed blocked logged merged) do
        msg = insert_message!(%{status: status})
        assert :ok = run(msg)
        assert reload(msg).status == status
      end

      refute_received {:twilio_request, _}
    end

    test "a row that is gone is not an error" do
      assert :ok = perform_job(SendWorker, %{"message_uuid" => Ecto.UUID.generate()})
      assert :ok = perform_job(SendWorker, %{"message_uuid" => "nope"})
    end

    test "module off: the job does nothing, the row stays queued" do
      msg = queued!()
      {:ok, _} = PhoenixKitSms.disable_system()
      refuse_twilio()

      assert :ok = run(msg)
      assert %Message{status: "queued", attempts: 0} = reload(msg)
      refute_received {:twilio_request, _}
    end

    test "older than 24 hours: blocked as stale, nothing is sent" do
      msg = queued!() |> age!(25 * 3600)
      refuse_twilio()

      assert :ok = run(msg)
      assert %Message{status: "blocked", error_code: "stale"} = reload(msg)
      refute_received {:twilio_request, _}
    end

    test "a verification row is never sent by a job (its text is masked)" do
      msg = insert_message!(%{source: "verification", body: "Code ••••••"})
      refuse_twilio()

      assert :ok = run(msg)
      assert %Message{status: "failed", error_code: "verification_not_sync"} = reload(msg)
      refute_received {:twilio_request, _}
    end

    test "a row erased with its user is not sent" do
      msg = insert_message!()
      Repo.update_all(from(m in Message, where: m.uuid == ^msg.uuid), set: [to: "", body: ""])
      refuse_twilio()

      assert :ok = run(msg)
      assert %Message{status: "blocked", error_code: "erased"} = reload(msg)
      refute_received {:twilio_request, _}
    end

    # A delivery that raced the delete: the row was written after
    # `before_user_delete/1` ran, then the delete cleared its user link.
    test "a notification whose person was deleted meanwhile is not sent, and is erased" do
      user = user_uuid!()
      msg = insert_message!(%{source: "notification", user_uuid: user, tags: %{"k" => "v"}})
      Repo.update_all(from(m in Message, where: m.uuid == ^msg.uuid), set: [user_uuid: nil])
      refuse_twilio()

      assert :ok = run(msg)

      assert %Message{status: "blocked", error_code: "erased", to: "", body: "", tags: %{}} =
               reload(msg)

      refute_received {:twilio_request, _}
    end
  end

  describe "an exception before the call" do
    # A row whose `tags` column holds text instead of a map cannot be loaded:
    # the step raises while it reads the row.
    test "is an error naming only its class; the row stays queued and the sweeper picks it up" do
      msg = queued!()
      Repo.query!("UPDATE phoenix_kit_sms_messages SET tags = '\"boom\"'::jsonb")
      refuse_twilio()

      log =
        capture_log(fn ->
          assert {:error, reason} = run(msg)
          assert reason =~ "send step failed"
          refute reason =~ "+37255551234"
        end)

      refute log =~ "+37255551234"
      assert log =~ "the send step failed"

      Repo.query!(
        "UPDATE phoenix_kit_sms_messages SET status = 'queued', queued_at = now() - interval '20 minutes'"
      )

      assert :ok = perform_job(PhoenixKitSms.Workers.SweepWorker, %{})
      assert_enqueued(worker: SendWorker, args: %{message_uuid: msg.uuid})
      refute_received {:twilio_request, _}
    end
  end

  describe "the provider answers" do
    test "a blank SID leaves the outcome unknown and a second job cannot send again" do
      stub_twilio(fn _ -> {201, %{"sid" => "  ", "status" => "queued"}} end)
      msg = queued!()
      assert :ok = capture_log_result(fn -> run(msg) end)
      assert :ok = run(msg)
      assert %Message{status: "sending", provider_message_id: nil} = reload(msg)
      assert_received {:twilio_request, _}
      refute_received {:twilio_request, _}
    end

    test "unknown outcome (timeout): the row stays sending, no retry" do
      stub_twilio(fn _ -> {:transport_error, :timeout} end)
      msg = queued!()

      assert :ok = capture_log_result(fn -> run(msg) end)
      assert %Message{status: "sending", attempts: 1} = reload(msg)
      assert_received {:twilio_request, _}
      refute_received {:twilio_request, _}
    end

    test "an exception inside the provider call is an unknown outcome too, and nothing leaks into the log" do
      Req.Test.stub(Twilio, fn _conn -> raise "boom +37255551234 Tere" end)
      msg = queued!()

      log = capture_log(fn -> assert :ok = run(msg) end)

      assert %Message{status: "sending"} = reload(msg)
      refute log =~ "+37255551234"
      refute log =~ "Tere"
      refute log =~ "fake-token-for-tests"
    end

    test "transient (5xx with an error body): back to queued and the job is snoozed" do
      stub_twilio(fn _ -> {503, %{"code" => 20_500, "message" => "down", "status" => 503}} end)
      msg = queued!()

      assert {:snooze, seconds} = run(msg)
      assert seconds > 0
      assert %Message{status: "queued", attempts: 1} = reload(msg)
    end

    test "429 with Retry-After: snoozed for that long" do
      Req.Test.stub(Twilio, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "7")
        |> Map.put(:status, 429)
        |> Req.Test.json(%{"code" => 20_429, "message" => "slow down"})
      end)

      msg = queued!()
      assert {:snooze, 7} = run(msg)
      assert reload(msg).status == "queued"
    end

    test "host request options cannot enable HTTP retries or redirects" do
      previous = Application.fetch_env!(:phoenix_kit_sms, :req_options)
      on_exit(fn -> Application.put_env(:phoenix_kit_sms, :req_options, previous) end)

      Application.put_env(
        :phoenix_kit_sms,
        :req_options,
        Keyword.merge(previous, retry: :transient, retry_delay: fn _ -> 0 end, redirect: true)
      )

      test = self()

      for status <- [500, 307] do
        Req.Test.stub(Twilio, fn conn ->
          send(test, :hit)

          conn
          |> Plug.Conn.put_resp_header("location", "/redirect")
          |> Plug.Conn.send_resp(status, "")
        end)

        assert :ok = capture_log_result(fn -> run(queued!()) end)
        assert_received :hit
        refute_received :hit
      end
    end

    test "a host base_url override cannot send the credentials to another host" do
      previous = Application.fetch_env!(:phoenix_kit_sms, :req_options)
      on_exit(fn -> Application.put_env(:phoenix_kit_sms, :req_options, previous) end)

      Application.put_env(
        :phoenix_kit_sms,
        :req_options,
        Keyword.merge(previous, base_url: "https://elsewhere.test")
      )

      test = self()

      Req.Test.stub(Twilio, fn conn ->
        send(test, {:host, conn.host})
        Req.Test.json(%{conn | status: 201}, %{"sid" => "SM1", "status" => "queued"})
      end)

      assert :ok = capture_log_result(fn -> run(queued!()) end)
      assert_received {:host, "api.twilio.com"}
    end

    test "connection refused is transient" do
      stub_twilio(fn _ -> {:transport_error, :econnrefused} end)
      msg = queued!()
      assert {:snooze, _} = run(msg)
      assert reload(msg).status == "queued"
    end

    test "transient failures that keep coming end as failed after five sends" do
      stub_twilio(fn _ -> {503, %{"code" => 20_500, "message" => "down", "status" => 503}} end)
      msg = queued!()

      results = for _ <- 1..5, do: run(msg)

      assert {:snooze, _} = hd(results)
      assert :ok = List.last(results)
      assert %Message{status: "failed", attempts: 5, error_code: "20500"} = reload(msg)
    end

    test "permanent: failed with the provider's code; the provider's words are not stored" do
      stub_twilio(fn _ ->
        {400, %{"code" => 21_211, "message" => "Invalid 'To' +37255551234"}}
      end)

      user = PhoenixKitSms.Fixtures.sms_user()
      msg = queued!(user_uuid: user.uuid)

      log =
        capture_log(fn ->
          assert :ok = run(msg)
        end)

      # the provider's text can name the number
      assert %Message{
               status: "failed",
               error_code: "21211",
               error_message: nil,
               failed_at: %DateTime{}
             } =
               reload(msg)

      refute log =~ "+37255551234"

      # number-level: the hook ran (activity, no number)
      assert [%{metadata: meta}] = activity("sms.number_failure")
      refute inspect(meta) =~ "55551234"
      refute inspect(Enum.map(activity(), & &1.metadata)) =~ "55551234"
    end

    test "a permanent answer does not overwrite a row a callback has already moved to sent" do
      msg = queued!()

      stub_twilio(fn _ ->
        # the callback outruns the HTTP answer
        Repo.update_all(
          from(m in Message, where: m.uuid == ^msg.uuid),
          set: [status: "sent", provider_message_id: "SM" <> String.duplicate("7", 32)]
        )

        {400, %{"code" => 21_211, "message" => "Invalid number"}}
      end)

      assert :ok = run(msg)
      assert %Message{status: "sent", error_code: nil} = reload(msg)
    end

    test "a permanent failure that is not the number's does not call the number hook" do
      stub_twilio(fn _ -> {400, %{"code" => 99_999, "message" => "something"}} end)
      msg = queued!()
      assert :ok = run(msg)
      assert %Message{status: "failed", error_code: "99999"} = reload(msg)
      assert activity("sms.number_failure") == []
    end

    test "an account-level failure: failed, one activity entry a day however many fail" do
      stub_twilio(fn _ -> {401, %{"code" => 20_003, "message" => "Authenticate"}} end)

      a = queued!()
      b = queued!()
      :ok = run(a)
      :ok = run(b)

      assert %Message{status: "failed", error_code: "20003"} = reload(a)
      assert reload(b).status == "failed"
      assert [%{action: "sms.account_failure"}] = activity()
    end

    test "the callback that lands while the request is in flight is not undone by the answer" do
      msg = queued!()

      stub_twilio(fn _form ->
        # Twilio's callback outruns the HTTP answer
        {:ok, _} = PhoenixKitSms.Messages.transition(reload(msg), "delivered", %{})
        default_reply(%{})
      end)

      assert :ok = run(msg)

      assert %Message{
               status: "delivered",
               provider_message_id: "SM" <> _,
               provider: "twilio",
               sent_at: %DateTime{}
             } =
               reload(msg)
    end
  end

  describe "the limits" do
    test "the third message to a number is blocked when the cap is 2; the provider is not called for it" do
      put_config!(:limit_user_day, 2)
      msgs = for _ <- 1..3, do: queued!()

      assert [:ok, :ok, :ok] = Enum.map(msgs, &run/1)

      assert ~w(sent sent blocked) == Enum.map(msgs, &reload(&1).status)
      assert %Message{error_code: "limit_user"} = reload(List.last(msgs))
      assert_received {:twilio_request, _}
      assert_received {:twilio_request, _}
      refute_received {:twilio_request, _}
    end

    test "reaching a cap writes one activity entry a day, whatever number of messages meets it" do
      put_config!(:limit_user_day, 1)
      msgs = for _ <- 1..3, do: queued!()
      Enum.each(msgs, &run/1)

      assert ~w(sent blocked blocked) == Enum.map(msgs, &reload(&1).status)
      assert [%{action: "sms.limit_reached", metadata: meta}] = activity()
      assert meta["kind"] == "limit_user"
      refute inspect(meta) =~ "5555"
    end

    test "the global cap" do
      put_config!(:limit_global_day, 1)
      {:ok, a} = PhoenixKitSms.send("+37255550001", "Tere", [])
      {:ok, b} = PhoenixKitSms.send("+37255550002", "Tere", [])

      :ok = run(a)
      :ok = run(b)
      assert reload(a).status == "sent"
      assert %Message{status: "blocked", error_code: "limit_global"} = reload(b)
    end
  end

  describe "no connection" do
    setup %{integration: integration} do
      _ = Integrations.remove_connection(integration)
      :ok
    end

    test "is retried with a backoff, the row stays queued" do
      msg = queued!()
      refuse_twilio()

      assert {:snooze, seconds} = run(msg)
      assert seconds in 1..600
      assert %Message{status: "queued", attempts: 0} = reload(msg)
      refute_received {:twilio_request, _}
    end

    test "after an hour it fails as no_connection, with one activity entry a day" do
      a = queued!() |> age!(3700)
      b = queued!() |> age!(3700)
      refuse_twilio()

      assert :ok = run(a)
      assert :ok = run(b)

      assert %Message{status: "failed", error_code: "no_connection"} = reload(a)
      assert reload(b).status == "failed"
      assert [%{action: "sms.no_connection"}] = activity()
      refute_received {:twilio_request, _}
    end
  end

  describe "the connection is in an error state" do
    test "treated as no connection: retried" do
      :ok =
        Integrations.record_validation(
          PhoenixKitSms.Config.integration_uuid(),
          {:error, "refused"}
        )

      msg = queued!()
      refuse_twilio()

      assert {:snooze, _} = run(msg)
      assert reload(msg).status == "queued"
      refute_received {:twilio_request, _}
    end
  end
end
