defmodule PhoenixKitSms.Providers.TwilioTest do
  use ExUnit.Case, async: true

  alias PhoenixKitSms.Providers.Twilio

  @sid "AC" <> String.duplicate("a", 32)
  @token "fake-token-for-tests"
  @callback_url "https://example.test/webhooks/sms/twilio/0197a000-0000-7000-8000-000000000001?m=1"

  defp creds(sender \\ "+3725550000") do
    %{"account_sid" => @sid, "secret_key" => @token, "sender" => sender}
  end

  defp message(attrs \\ %{}), do: Map.merge(%{to: "+37255551234", body: "Tere õhtust"}, attrs)

  # Stubs the endpoint, sends the request body and headers of the call to the test.
  defp stub_reply(status, body, headers \\ []) do
    test = self()

    Req.Test.stub(Twilio, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)

      send(
        test,
        {:request, conn.method, conn.request_path, conn.req_headers, URI.decode_query(raw)}
      )

      conn =
        Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_resp_header(c, k, v) end)

      Req.Test.json(%{conn | status: status}, body)
    end)
  end

  describe "send/3 request" do
    test "posts a form to the account's Messages.json with basic auth" do
      stub_reply(201, %{"sid" => "SM1", "status" => "queued", "num_segments" => "2"})

      assert {:ok, _} = Twilio.send(message(), creds(), [])

      assert_received {:request, "POST", path, headers, form}
      assert path == "/2010-04-01/Accounts/#{@sid}/Messages.json"
      assert {"authorization", "Basic " <> encoded} = List.keyfind(headers, "authorization", 0)
      assert Base.decode64!(encoded) == "#{@sid}:#{@token}"
      assert form["To"] == "+37255551234"
      assert form["Body"] == "Tere õhtust"
      assert form["From"] == "+3725550000"
      refute Map.has_key?(form, "MessagingServiceSid")
      refute Map.has_key?(form, "StatusCallback")
    end

    test "an alphanumeric sender goes as From" do
      stub_reply(201, %{"sid" => "SM1", "status" => "queued", "num_segments" => "1"})
      assert {:ok, _} = Twilio.send(message(), creds("MyShop"), [])
      assert_received {:request, _, _, _, form}
      assert form["From"] == "MyShop"
      refute Map.has_key?(form, "MessagingServiceSid")
    end

    test "a Messaging Service SID goes as MessagingServiceSid, not From" do
      stub_reply(201, %{"sid" => "SM1", "status" => "queued", "num_segments" => "1"})
      sender = "MG" <> String.duplicate("b", 32)
      assert {:ok, _} = Twilio.send(message(), creds(sender), [])
      assert_received {:request, _, _, _, form}
      assert form["MessagingServiceSid"] == sender
      refute Map.has_key?(form, "From")
    end

    test "StatusCallback is sent only when given" do
      stub_reply(201, %{"sid" => "SM1", "status" => "queued", "num_segments" => "1"})
      assert {:ok, _} = Twilio.send(message(), creds(), status_callback: @callback_url)
      assert_received {:request, _, _, _, form}
      assert form["StatusCallback"] == @callback_url
    end

    test "a message without a recipient or text is refused without a crash" do
      Req.Test.stub(Twilio, fn _conn -> flunk("no request expected") end)

      assert {:error, {:permanent, %{kind: :unknown}}} =
               Twilio.send(%{to: "+37255551234"}, creds(), [])

      assert {:error, {:permanent, _}} = Twilio.send(nil, creds(), [])
    end

    test "an account SID that is not a SID never reaches the URL" do
      Req.Test.stub(Twilio, fn _conn -> flunk("no request expected") end)
      bad = %{creds() | "account_sid" => "AC/../x"}

      assert {:error, {:permanent, %{kind: :account}}} = Twilio.send(message(), bad, [])
    end
  end

  describe "send/3 result" do
    test "201 gives the provider id, the provider's own status and the parsed segment count" do
      stub_reply(201, %{"sid" => "SM123", "status" => "queued", "num_segments" => "2"})

      assert Twilio.send(message(), creds(), []) ==
               {:ok, %{provider_message_id: "SM123", status: "queued", segments: 2}}
    end

    test "a missing segment count is nil" do
      stub_reply(201, %{"sid" => "SM123", "status" => "queued"})
      assert {:ok, %{segments: nil}} = Twilio.send(message(), creds(), [])
    end

    test "400 with a number-level code is permanent" do
      stub_reply(400, %{
        "code" => 21_211,
        "message" => "Invalid 'To' Phone Number",
        "status" => 400
      })

      assert {:error, {:permanent, %{code: "21211", kind: :number}}} =
               Twilio.send(message(), creds(), [])
    end

    test "400 with an account-level code is permanent and says so" do
      stub_reply(400, %{"code" => 21_608, "message" => "unverified"})

      assert {:error, {:permanent, %{code: "21608", kind: :account}}} =
               Twilio.send(message(), creds(), [])
    end

    test "400 with a code we do not know is permanent and unknown" do
      stub_reply(400, %{"code" => 99_999, "message" => "something"})

      assert {:error, {:permanent, %{code: "99999", kind: :unknown}}} =
               Twilio.send(message(), creds(), [])
    end

    test "401 is an account-level permanent failure" do
      stub_reply(401, %{"code" => 20_003, "message" => "Authenticate"})
      assert {:error, {:permanent, %{kind: :account}}} = Twilio.send(message(), creds(), [])
    end

    test "other 4xx responses never retry just because of a delivery error code" do
      for code <- [20_429, 30_003, 30_008] do
        stub_reply(400, %{"code" => code})
        assert {:error, {:permanent, _}} = Twilio.send(message(), creds(), [])
      end
    end

    test "429 is transient and carries a retry time" do
      stub_reply(429, %{"code" => 20_429, "message" => "Too many requests"})
      assert {:error, {:transient, _}, ms} = Twilio.send(message(), creds(), [])
      assert is_integer(ms) and ms > 0
    end

    test "429 honours Retry-After" do
      stub_reply(429, %{"code" => 20_429}, [{"retry-after", "7"}])
      assert {:error, {:transient, _}, 7_000} = Twilio.send(message(), creds(), [])
    end

    test "503 with Twilio's own error shape is transient" do
      stub_reply(503, %{
        "code" => 20_503,
        "message" => "Service Unavailable",
        "more_info" => "https://www.twilio.com/docs/errors/20503",
        "status" => 503
      })

      assert {:error, {:transient, _}} = Twilio.send(message(), creds(), [])
    end

    # The message may have been created before the error: sending again could
    # send it twice.
    test "500 or 504, even in Twilio's own error shape, is an unknown outcome" do
      for status <- [500, 504] do
        stub_reply(status, %{
          "code" => 20_000 + status,
          "message" => "Internal",
          "more_info" => "https://www.twilio.com/docs/errors/#{20_000 + status}",
          "status" => status
        })

        assert {:error, {:unknown_outcome, %{http_status: ^status}}} =
                 Twilio.send(message(), creds(), [])
      end
    end

    test "a gateway's JSON error says nothing about Twilio: unknown outcome" do
      for body <- [
            %{"message" => "Service Unavailable"},
            %{"code" => 502},
            %{"code" => "502", "message" => "Bad Gateway"},
            %{"code" => 502, "message" => "Bad Gateway"},
            %{"error" => "upstream"}
          ] do
        stub_reply(502, body)

        assert {:error, {:unknown_outcome, _}} = Twilio.send(message(), creds(), []),
               inspect(body)
      end
    end

    test "a redirect is never followed" do
      test = self()

      Req.Test.stub(Twilio, fn conn ->
        send(test, :hit)

        conn
        |> Plug.Conn.put_resp_header("location", "https://elsewhere.test/")
        |> Plug.Conn.send_resp(302, "")
      end)

      assert {:error, {:unknown_outcome, _}} = Twilio.send(message(), creds(), [])
      assert_received :hit
      refute_received :hit
    end

    test "500 without an error body may have been accepted: unknown outcome" do
      Req.Test.stub(Twilio, fn conn -> Plug.Conn.send_resp(conn, 502, "Bad Gateway") end)
      assert {:error, {:unknown_outcome, _}} = Twilio.send(message(), creds(), [])
    end

    test "a 2xx without a SID is an unknown outcome" do
      stub_reply(200, %{"status" => "queued"})
      assert {:error, {:unknown_outcome, _}} = Twilio.send(message(), creds(), [])
    end

    test "a transport timeout is an unknown outcome" do
      Req.Test.stub(Twilio, fn conn -> Req.Test.transport_error(conn, :timeout) end)
      assert {:error, {:unknown_outcome, _}} = Twilio.send(message(), creds(), [])
    end

    test "a dropped connection is an unknown outcome" do
      Req.Test.stub(Twilio, fn conn -> Req.Test.transport_error(conn, :closed) end)
      assert {:error, {:unknown_outcome, _}} = Twilio.send(message(), creds(), [])
    end

    test "connection refused is transient" do
      Req.Test.stub(Twilio, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
      assert {:error, {:transient, _}} = Twilio.send(message(), creds(), [])
    end

    test "a request is made once: Req does not retry on its own" do
      test = self()

      Req.Test.stub(Twilio, fn conn ->
        send(test, :hit)
        Plug.Conn.send_resp(conn, 503, "")
      end)

      Twilio.send(message(), creds(), [])
      assert_received :hit
      refute_received :hit
    end

    test "the token never appears in a returned reason" do
      stub_reply(400, %{"code" => 21_211, "message" => "bad"})
      {:error, {:permanent, reason}} = Twilio.send(message(), creds(), [])
      refute inspect(reason) =~ @token

      Req.Test.stub(Twilio, fn conn -> Req.Test.transport_error(conn, :timeout) end)
      {:error, {:unknown_outcome, reason}} = Twilio.send(message(), creds(), [])
      refute inspect(reason) =~ @token
    end
  end

  describe "send/3 on a trial account (572006)" do
    @refusal %{
      "code" => 572_006,
      "message" => "Invalid template name. Trial accounts can only use predefined SMS templates",
      "status" => 400
    }
    @accepted %{"sid" => "SM9", "status" => "queued", "num_segments" => "1"}

    # Refuses free text the way a trial account does; a template name gets `reply`.
    defp stub_trial(reply \\ &Req.Test.json(%{&1 | status: 201}, @accepted)) do
      test = self()

      Req.Test.stub(Twilio, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        form = URI.decode_query(raw)
        send(test, {:form, form})

        if String.starts_with?(form["Body"], "sms_"),
          do: reply.(conn),
          else: Req.Test.json(%{conn | status: 400}, @refusal)
      end)
    end

    defp requests do
      receive do
        {:form, form} -> [form | requests()]
      after
        0 -> []
      end
    end

    test "sends once more with the template name as Body, everything else the same" do
      stub_trial()

      assert Twilio.send(message(), creds(), status_callback: @callback_url) ==
               {:ok,
                %{
                  provider_message_id: "SM9",
                  status: "queued",
                  segments: 1,
                  trial_template: "sms_order_confirmation"
                }}

      assert [first, second] = requests()
      assert first["Body"] == "Tere õhtust"
      assert second["Body"] == "sms_order_confirmation"
      assert second["StatusCallback"] == @callback_url
      assert Map.delete(second, "Body") == Map.delete(first, "Body")
    end

    test "uses the template the connection names" do
      stub_trial()
      credentials = Map.put(creds(), "trial_template", "sms_appointment_reminders")

      assert {:ok, %{trial_template: "sms_appointment_reminders"}} =
               Twilio.send(message(), credentials, [])

      assert [_, %{"Body" => "sms_appointment_reminders"}] = requests()
    end

    test "a name that is not one of Twilio's templates means the default" do
      for value <- ["", "my_own_template", " sms_2fa ", nil, 7] do
        stub_trial()
        credentials = Map.put(creds(), "trial_template", value)

        assert {:ok, %{trial_template: "sms_order_confirmation"}} =
                 Twilio.send(message(), credentials, []),
               inspect(value)

        assert [_, %{"Body" => "sms_order_confirmation"}] = requests()
      end
    end

    test "a refused template is returned as that refusal, with no third request" do
      stub_trial(fn conn ->
        Req.Test.json(%{conn | status: 400}, %{"code" => 572_005, "message" => "pending"})
      end)

      assert {:error, {:permanent, %{code: "572005", kind: :account}}} =
               Twilio.send(message(), creds(), [])

      assert [_, _] = requests()
    end

    test "a template refused with 572006 again is not tried a third time" do
      stub_trial(fn conn -> Req.Test.json(%{conn | status: 400}, @refusal) end)

      assert {:error, {:permanent, %{code: "572006"}}} = Twilio.send(message(), creds(), [])
      assert [_, _] = requests()
    end

    test "a transient failure of the template request is returned as usual" do
      stub_trial(fn conn -> Req.Test.json(%{conn | status: 429}, %{"code" => 20_429}) end)

      assert {:error, {:transient, %{code: "20429"}}, _ms} = Twilio.send(message(), creds(), [])
      assert [_, _] = requests()
    end

    test "an unknown outcome of the template request says which template left" do
      stub_trial(&Req.Test.transport_error(&1, :timeout))

      assert {:error, {:unknown_outcome, %{trial_template: "sms_order_confirmation"}}} =
               Twilio.send(message(), creds(), [])

      assert [_, _] = requests()
    end

    test "a message whose exact text matters (verbatim) is never replaced" do
      stub_trial()

      assert {:error, {:permanent, %{code: "572006", kind: :account}}} =
               Twilio.send(message(), creds(), verbatim: true)

      assert [%{"Body" => "Tere õhtust"}] = requests()
    end

    test "no other answer makes a second request" do
      for {status, code} <- [{400, 21_608}, {400, 572_005}, {429, 572_006}, {500, 572_006}] do
        stub_reply(status, %{"code" => code, "message" => "x", "status" => status})
        Twilio.send(message(), creds(), [])

        assert_received {:request, _, _, _, _}
        refute_received {:request, _, _, _, _}, "#{status} #{code}"
      end
    end

    test "the template names, the default first (core's select falls to the first)" do
      assert Twilio.trial_templates() == [
               "sms_order_confirmation",
               "sms_2fa",
               "sms_appointment_reminders",
               "sms_delivery_updates",
               "sms_customer_support",
               "sms_marketing_promotions",
               "sms_event_notifications",
               "sms_account_alerts",
               "sms_feedback_surveys",
               "sms_internal_alerts"
             ]
    end
  end

  describe "normalize_status/1" do
    test "maps Twilio's statuses to the module's" do
      for status <- ~w(accepted scheduled queued sending sent) do
        assert Twilio.normalize_status(status) == "sent", status
      end

      assert Twilio.normalize_status("delivered") == "delivered"
      assert Twilio.normalize_status("read") == "delivered"
      assert Twilio.normalize_status("undelivered") == "undelivered"
      assert Twilio.normalize_status("failed") == "failed"
      assert Twilio.normalize_status("canceled") == "failed"
    end

    test "never returns the module's own queued or sending, and treats the unknown as sent" do
      for status <- ~w(accepted scheduled queued sending partially_delivered whatever) do
        refute Twilio.normalize_status(status) in ["queued", "sending"]
      end

      assert Twilio.normalize_status("whatever") == "sent"
    end
  end

  describe "failure_kind/1" do
    test "number-level codes" do
      for code <- [21_211, 21_610, 21_614, 30_005, 30_006] do
        assert Twilio.failure_kind(code) == :number
        assert Twilio.failure_kind(Integer.to_string(code)) == :number
      end
    end

    test "account-level codes" do
      for code <- [21_608, 21_606, 20_003, 30_002] do
        assert Twilio.failure_kind(code) == :account
        assert Twilio.failure_kind(Integer.to_string(code)) == :account
      end
    end

    test "the trial account's refusals blame the account, never the number" do
      for code <- [572_006, 572_005] do
        assert Twilio.failure_kind(code) == :account
        assert Twilio.failure_kind(Integer.to_string(code)) == :account
      end
    end

    test "retryable codes" do
      for code <- [20_429, 30_003, 30_008] do
        assert Twilio.failure_kind(code) == :retry
        assert Twilio.failure_kind(Integer.to_string(code)) == :retry
      end
    end

    test "anything else is unknown" do
      assert Twilio.failure_kind(99_999) == :unknown
      assert Twilio.failure_kind("99999") == :unknown
      assert Twilio.failure_kind("abc") == :unknown
      assert Twilio.failure_kind(nil) == :unknown
      assert Twilio.failure_kind("") == :unknown
    end
  end

  # The vector is Twilio's own (twilio-python tests/unit/test_request_validator.py):
  # token "12345", the URL below, these parameters, signature RSOYDt4T1cUTdK1PDd93/VVr8B8=.
  # It was recomputed independently with `openssl dgst -sha1 -hmac 12345 -binary | base64`
  # over the URL followed by the parameters sorted by name, each as name+value.
  describe "verify_callback/4" do
    @vector_url "https://mycompany.com/myapp.php?foo=1&bar=2"
    @vector_params %{
      "CallSid" => "CA1234567890ABCDE",
      "Digits" => "1234",
      "From" => "+14158675309",
      "To" => "+18005551212",
      "Caller" => "+14158675309"
    }
    @vector_signature "RSOYDt4T1cUTdK1PDd93/VVr8B8="
    @vector_creds %{"secret_key" => "12345"}

    defp sig_headers(signature), do: [{"x-twilio-signature", signature}]

    test "accepts Twilio's documented vector" do
      assert Twilio.verify_callback(
               @vector_url,
               @vector_params,
               sig_headers(@vector_signature),
               @vector_creds
             ) == :ok
    end

    test "accepts a signature computed with the default port added or removed" do
      with_port = "https://mycompany.com:443/myapp.php?foo=1&bar=2"
      signature = sign(with_port, @vector_params, "12345")

      assert Twilio.verify_callback(
               @vector_url,
               @vector_params,
               sig_headers(signature),
               @vector_creds
             ) ==
               :ok

      assert Twilio.verify_callback(
               with_port,
               @vector_params,
               sig_headers(@vector_signature),
               @vector_creds
             ) ==
               :ok
    end

    test "accepts the header name in any case and as a map" do
      assert Twilio.verify_callback(
               @vector_url,
               @vector_params,
               [{"X-Twilio-Signature", @vector_signature}],
               @vector_creds
             ) == :ok

      assert Twilio.verify_callback(
               @vector_url,
               @vector_params,
               %{"x-twilio-signature" => @vector_signature},
               @vector_creds
             ) == :ok
    end

    test "a repeated value is signed once and sorted (twilio-python's duplicate vector)" do
      params = %{"Sid" => "CA123", "SidAccount" => "AC123", "Digits" => ["5678", "1234", "1234"]}

      assert Twilio.verify_callback(
               @vector_url,
               params,
               sig_headers("IK+Dwps556ElfBT0I3Rgjkr1wJU="),
               @vector_creds
             ) == :ok
    end

    test "refuses a wrong signature, a changed parameter, a changed url and a wrong token" do
      refute_ok(@vector_url, @vector_params, "AAAAAAAAAAAAAAAAAAAAAAAAAAA=", @vector_creds)

      refute_ok(
        @vector_url,
        Map.put(@vector_params, "Digits", "9999"),
        @vector_signature,
        @vector_creds
      )

      refute_ok(
        "https://mycompany.com/myapp.php?foo=1&bar=3",
        @vector_params,
        @vector_signature,
        @vector_creds
      )

      refute_ok(@vector_url, @vector_params, @vector_signature, %{"secret_key" => "54321"})
    end

    test "never raises on missing or odd input" do
      assert Twilio.verify_callback(@vector_url, @vector_params, [], @vector_creds) == :error

      assert Twilio.verify_callback(@vector_url, @vector_params, sig_headers(""), @vector_creds) ==
               :error

      assert Twilio.verify_callback(@vector_url, @vector_params, sig_headers("x"), %{}) == :error

      assert Twilio.verify_callback(@vector_url, @vector_params, sig_headers("x"), %{
               "secret_key" => nil
             }) ==
               :error

      assert Twilio.verify_callback(@vector_url, %{"A" => 1}, sig_headers("x"), @vector_creds) ==
               :error

      assert Twilio.verify_callback(nil, @vector_params, sig_headers("x"), @vector_creds) ==
               :error

      assert Twilio.verify_callback(@vector_url, nil, sig_headers("x"), @vector_creds) == :error
      assert Twilio.verify_callback(@vector_url, @vector_params, nil, @vector_creds) == :error
    end

    test "a request signed with a shared key (another algorithm) is refused" do
      headers = [
        {"x-twilio-signature", @vector_signature},
        {"x-twilio-webhooks-signature-settings", "key=webhooks_sharedkey_x,algorithm=HMAC_SHA256"}
      ]

      assert Twilio.verify_callback(@vector_url, @vector_params, headers, @vector_creds) == :error
    end

    defp refute_ok(url, params, signature, creds) do
      assert Twilio.verify_callback(url, params, sig_headers(signature), creds) == :error
    end

    defp sign(url, params, token) do
      data =
        url <>
          (params |> Enum.sort() |> Enum.map_join(fn {k, v} -> k <> v end))

      :hmac |> :crypto.mac(:sha, token, data) |> Base.encode64()
    end
  end

  describe "parse_callback/1" do
    test "reads the provider id, the module status and the error code" do
      assert Twilio.parse_callback(%{
               "MessageSid" => "SM1",
               "MessageStatus" => "undelivered",
               "ErrorCode" => "30005",
               "AccountSid" => @sid
             }) ==
               {:ok,
                %{
                  provider_message_id: "SM1",
                  status: "undelivered",
                  provider_status: "undelivered",
                  error_code: "30005"
                }}
    end

    test "a status without an error code has a nil one, and the module status is normalised" do
      assert {:ok, %{status: "sent", provider_status: "queued", error_code: nil}} =
               Twilio.parse_callback(%{"MessageSid" => "SM1", "MessageStatus" => "queued"})
    end

    test "falls back to SmsStatus" do
      assert {:ok, %{status: "delivered"}} =
               Twilio.parse_callback(%{"SmsSid" => "SM1", "SmsStatus" => "delivered"})
    end

    test "anything else is ignored" do
      assert Twilio.parse_callback(%{}) == :ignore
      assert Twilio.parse_callback(%{"MessageSid" => "SM1"}) == :ignore
      assert Twilio.parse_callback(%{"MessageSid" => " ", "MessageStatus" => "sent"}) == :ignore
      assert Twilio.parse_callback(%{"MessageSid" => "SM1", "MessageStatus" => " "}) == :ignore
      assert Twilio.parse_callback(%{"MessageStatus" => "sent"}) == :ignore
      assert Twilio.parse_callback(nil) == :ignore
    end

    test "provider_key and capability" do
      assert Twilio.provider_key() == "twilio"
      assert Twilio.capability() == :sms_send
    end
  end
end
