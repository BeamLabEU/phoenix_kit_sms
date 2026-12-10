defmodule PhoenixKitSms.Web.WebhookTest do
  use PhoenixKitSms.SmsCase

  import ExUnit.CaptureLog
  import Ecto.Query

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Integrations
  alias PhoenixKitSms.{CallbackUrl, Messages}
  alias PhoenixKitSms.Test.Router

  @moduletag :webhook

  setup %{integration: integration} do
    live!()

    msg =
      insert_message!(%{
        status: "sent",
        provider: "twilio",
        provider_message_id: "SM" <> String.duplicate("1", 32),
        integration_uuid: integration
      })

    {:ok, msg: msg, sid: msg.provider_message_id}
  end

  # A callback exactly as Twilio makes it: the URL we gave it, signed with the token.
  defp callback(msg, integration, params, opts \\ []) do
    {:ok, url} = CallbackUrl.for(opts[:message_uuid] || msg.uuid, integration)
    uri = URI.parse(url)

    signature =
      opts[:signature] || callback_signature(url, params, opts[:token] || "fake-token-for-tests")

    path = uri.path <> if(uri.query, do: "?" <> uri.query, else: "")

    :post
    |> Plug.Test.conn(path, params)
    |> Plug.Conn.put_req_header("x-twilio-signature", signature)
    |> Router.call(Router.init([]))
  end

  defp status(sid, status, extra \\ %{}),
    do: Map.merge(%{"MessageSid" => sid, "MessageStatus" => status}, extra)

  defp events, do: Repo.all(from(e in Event, order_by: e.inserted_at))

  test "the route is mounted at <prefix>/webhooks/sms/twilio/:integration_uuid" do
    prefix = url_prefix()

    assert Enum.any?(Router.__routes__(), fn r ->
             r.verb == :post and r.path == prefix <> "/webhooks/sms/twilio/:integration_uuid"
           end)
  end

  test "a signed delivered callback moves the row, stores an event, answers 200", ctx do
    subscribe_status()

    conn = callback(ctx.msg, ctx.integration, status(ctx.sid, "delivered"))

    assert conn.status == 200
    assert %Message{status: "delivered", delivered_at: %DateTime{}} = reload(ctx.msg)
    assert [%Event{event_type: "callback", provider_status: "delivered"}] = events()
    uuid = ctx.msg.uuid
    assert_received {:sms_status, ^uuid, "delivered"}
  end

  test "delivered before sent: the status stays delivered and both callbacks are events", ctx do
    insert =
      insert_message!(%{
        status: "sending",
        provider: "twilio",
        provider_message_id: "SM" <> String.duplicate("2", 32),
        integration_uuid: ctx.integration
      })

    sid = insert.provider_message_id

    assert callback(insert, ctx.integration, status(sid, "delivered")).status == 200
    assert callback(insert, ctx.integration, status(sid, "sent")).status == 200

    assert reload(insert).status == "delivered"
    assert Enum.map(Messages.events(insert), & &1.provider_status) == ["delivered", "sent"]
  end

  test "a duplicate callback is one status change and two events", ctx do
    subscribe_status()
    params = status(ctx.sid, "delivered")

    assert callback(ctx.msg, ctx.integration, params).status == 200
    assert callback(ctx.msg, ctx.integration, params).status == 200

    assert reload(ctx.msg).status == "delivered"
    assert length(events()) == 2
    uuid = ctx.msg.uuid
    assert_received {:sms_status, ^uuid, "delivered"}
    refute_received {:sms_status, ^uuid, _}
  end

  test "a bad signature is 403 and writes nothing", ctx do
    conn = callback(ctx.msg, ctx.integration, status(ctx.sid, "delivered"), signature: "AAAA")
    assert conn.status == 403
    assert events() == []
    assert reload(ctx.msg).status == "sent"
  end

  test "a signature made with another token is 403", ctx do
    conn =
      callback(ctx.msg, ctx.integration, status(ctx.sid, "delivered"), token: "some-other-token")

    assert conn.status == 403
    assert events() == []
  end

  test "a request without a signature is 403", ctx do
    {:ok, url} = CallbackUrl.for(ctx.msg, ctx.integration)
    uri = URI.parse(url)

    conn =
      :post
      |> Plug.Test.conn(uri.path <> "?" <> uri.query, status(ctx.sid, "delivered"))
      |> Router.call(Router.init([]))

    assert conn.status == 403
  end

  test "an unknown integration is 403 and writes nothing", ctx do
    other = Ecto.UUID.generate()
    conn = callback(ctx.msg, other, status(ctx.sid, "delivered"))
    assert conn.status == 403
    assert events() == []
  end

  test "an integration id that is not a uuid is 403", ctx do
    conn =
      :post
      |> Plug.Test.conn(
        "#{prefix()}/webhooks/sms/twilio/not-a-uuid?message=#{ctx.msg.uuid}",
        status(ctx.sid, "delivered")
      )
      |> Router.call(Router.init([]))

    assert conn.status == 403
  end

  test "a message id that is not a uuid (or none at all) is 403", ctx do
    params = status(ctx.sid, "delivered")
    {:ok, url} = CallbackUrl.for(ctx.msg, ctx.integration)
    path = URI.parse(url).path

    for query <- ["?message=x", "?message=", ""] do
      conn =
        :post
        |> Plug.Test.conn(path <> query, params)
        |> Plug.Conn.put_req_header("x-twilio-signature", callback_signature(url, params))
        |> Router.call(Router.init([]))

      assert conn.status == 403
    end

    assert events() == []
  end

  test "an unknown message is 200 and writes nothing", ctx do
    conn =
      callback(ctx.msg, ctx.integration, status(ctx.sid, "delivered"),
        message_uuid: Ecto.UUID.generate()
      )

    assert conn.status == 200
    assert events() == []
  end

  test "a callback before the provider id is stored finds its row by the uuid in the address",
       ctx do
    early = insert_message!(%{status: "sending", integration_uuid: ctx.integration})

    conn = callback(early, ctx.integration, status("SM" <> String.duplicate("3", 32), "sent"))

    assert conn.status == 200

    assert %Message{status: "sent", provider_message_id: "SM" <> _, provider: "twilio"} =
             reload(early)

    assert [_] = Messages.events(early)
  end

  test "a callback for another message's provider id is ignored", ctx do
    conn =
      callback(ctx.msg, ctx.integration, status("SM" <> String.duplicate("9", 32), "delivered"))

    assert conn.status == 200
    assert events() == []
    assert reload(ctx.msg).status == "sent"
  end

  test "a callback under another integration than the row's is ignored", ctx do
    {:ok, %{uuid: second}} = Integrations.add_connection("twilio", "Second")

    {:ok, _} =
      Integrations.save_setup(second, %{
        "account_sid" => "AC" <> String.duplicate("b", 32),
        "secret_key" => "fake-token-for-tests",
        "sender" => "+3725550001"
      })

    conn = callback(ctx.msg, second, status(ctx.sid, "delivered"))
    assert conn.status == 200
    assert events() == []
  end

  test "the stored payload keeps the status words and drops the account and the numbers", ctx do
    params =
      status(ctx.sid, "undelivered", %{
        "ErrorCode" => "30003",
        "AccountSid" => ctx.account_sid,
        "ApiVersion" => "2010-04-01",
        "From" => "+3725550000",
        "To" => "+37255551234",
        "MessagingServiceSid" => "MG" <> String.duplicate("c", 32),
        "SmsSid" => ctx.sid
      })

    assert callback(ctx.msg, ctx.integration, params).status == 200

    assert [%Event{payload: payload, error_code: "30003"}] = events()

    assert payload == %{
             "MessageSid" => ctx.sid,
             "MessageStatus" => "undelivered",
             "ErrorCode" => "30003",
             "SmsSid" => ctx.sid
           }

    refute inspect(payload) =~ "+372"
  end

  test "a number-level failure callback calls the hook (activity entry without the number)",
       ctx do
    user = PhoenixKitSms.Fixtures.sms_user()

    Repo.update_all(from(m in Message, where: m.uuid == ^ctx.msg.uuid),
      set: [user_uuid: user.uuid]
    )

    params = status(ctx.sid, "undelivered", %{"ErrorCode" => "30005"})
    assert callback(ctx.msg, ctx.integration, params).status == 200

    assert %Message{status: "undelivered", error_code: "30005"} = reload(ctx.msg)

    assert [%{metadata: meta}] =
             Repo.all(from(e in Entry, where: e.action == "sms.number_failure"))

    refute inspect(meta) =~ "55551234"
  end

  test "an account failure reported after acceptance alerts the watcher once", ctx do
    owner = PhoenixKitSms.Fixtures.owner_fixture()
    params = status(ctx.sid, "undelivered", %{"ErrorCode" => "30002"})
    for _ <- 1..2, do: assert(callback(ctx.msg, ctx.integration, params).status == 200)

    assert [_] = Repo.all(from(e in Entry, where: e.action == "sms.account_failure"))

    assert [_] =
             Repo.all(
               from(n in PhoenixKit.Notifications.Notification,
                 where: n.recipient_uuid == ^owner.uuid and n.metadata["type"] == "sms_alerts"
               )
             )
  end

  test "an unknown error code does not call it", ctx do
    params = status(ctx.sid, "undelivered", %{"ErrorCode" => "99999"})
    assert callback(ctx.msg, ctx.integration, params).status == 200
    assert Repo.all(from(e in Entry, where: e.action == "sms.number_failure")) == []
  end

  test "a connection in an error state still verifies and records its callbacks", ctx do
    :ok =
      Integrations.record_validation(ctx.integration, {:error, "Twilio refused the credentials"})

    assert callback(ctx.msg, ctx.integration, status(ctx.sid, "delivered")).status == 200
    assert reload(ctx.msg).status == "delivered"

    # the signature still decides
    other =
      insert_message!(%{
        status: "sent",
        provider: "twilio",
        provider_message_id: "SM" <> String.duplicate("4", 32),
        integration_uuid: ctx.integration
      })

    conn =
      callback(other, ctx.integration, status(other.provider_message_id, "delivered"),
        signature: "AAAA"
      )

    assert conn.status == 403
  end

  test "replaying a valid callback does not grow the events without bound", ctx do
    params = status(ctx.sid, "delivered")
    for _ <- 1..30, do: callback(ctx.msg, ctx.integration, params)

    assert reload(ctx.msg).status == "delivered"
    assert length(events()) == 20
  end

  test "the route does not log the request's parameters (numbers, account) at debug level", ctx do
    previous = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log(fn ->
        params =
          status(ctx.sid, "delivered", %{"To" => "+37255551234", "AccountSid" => ctx.account_sid})

        assert callback(ctx.msg, ctx.integration, params).status == 200
      end)

    refute log =~ "+37255551234"
    refute log =~ ctx.account_sid
    refute log =~ "Parameters"
  end

  test "the module off: 200 and nothing is written", ctx do
    {:ok, _} = PhoenixKitSms.disable_system()
    conn = callback(ctx.msg, ctx.integration, status(ctx.sid, "delivered"))
    assert conn.status == 200
    assert events() == []
    assert reload(ctx.msg).status == "sent"
  end

  test "a callback without a status is 200 and writes nothing", ctx do
    conn = callback(ctx.msg, ctx.integration, %{"MessageSid" => ctx.sid})
    assert conn.status == 200
    assert events() == []
  end

  test "the signed address is the one the module built, not the one the request came to", ctx do
    {:ok, url} = CallbackUrl.for(ctx.msg, ctx.integration)
    uri = URI.parse(url)
    params = status(ctx.sid, "delivered")

    conn =
      :post
      |> Plug.Test.conn(uri.path <> "?" <> uri.query, params)
      |> Map.put(:host, "attacker.example.net")
      |> Map.put(:scheme, :http)
      |> Plug.Conn.put_req_header("x-twilio-signature", callback_signature(url, params))
      |> Router.call(Router.init([]))

    assert conn.status == 200
    assert reload(ctx.msg).status == "delivered"
  end

  test "the site without a public address cannot verify a callback: 403", ctx do
    params = status(ctx.sid, "delivered")
    {:ok, url} = CallbackUrl.for(ctx.msg, ctx.integration)
    sig = callback_signature(url, params)
    uri = URI.parse(url)
    site_url!("http://localhost:4000")

    conn =
      :post
      |> Plug.Test.conn(uri.path <> "?" <> uri.query, params)
      |> Plug.Conn.put_req_header("x-twilio-signature", sig)
      |> Router.call(Router.init([]))

    assert conn.status == 403
  end

  test "nothing of the request body or the signature reaches the log", ctx do
    log =
      capture_log(fn ->
        callback(
          ctx.msg,
          ctx.integration,
          status(ctx.sid, "delivered", %{"To" => "+37255551234"})
        )

        callback(ctx.msg, ctx.integration, status(ctx.sid, "delivered"), signature: "AAAA")
        callback(ctx.msg, Ecto.UUID.generate(), status(ctx.sid, "delivered"))
      end)

    refute log =~ "+37255551234"
    refute log =~ ctx.sid
    refute log =~ "fake-token-for-tests"
    refute log =~ "AAAA"
  end

  defp prefix, do: url_prefix()
end
