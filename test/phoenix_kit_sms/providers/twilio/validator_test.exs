defmodule PhoenixKitSms.Providers.Twilio.ValidatorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PhoenixKitSms.Providers.Twilio
  alias PhoenixKitSms.Providers.Twilio.Validator

  @sid "AC" <> String.duplicate("a", 32)
  @token "fake-token-for-tests"
  @secret_body %{"sid" => @sid, "auth_token" => "body-secret-do-not-log", "status" => "active"}

  defp data, do: %{"account_sid" => @sid, "secret_key" => @token, "sender" => "+3725550000"}

  test "200 is ok and the request is a GET of the account with basic auth" do
    test = self()

    Req.Test.stub(Twilio, fn conn ->
      send(test, {:request, conn.method, conn.request_path, conn.req_headers})
      Req.Test.json(conn, @secret_body)
    end)

    assert Validator.validate_connection(data()) == :ok

    assert_received {:request, "GET", path, headers}
    assert path == "/2010-04-01/Accounts/#{@sid}.json"
    assert {"authorization", "Basic " <> encoded} = List.keyfind(headers, "authorization", 0)
    assert Base.decode64!(encoded) == "#{@sid}:#{@token}"
  end

  test "a trial account passes, and the operator is told what that means" do
    on_exit(fn -> Gettext.put_locale(PhoenixKitWeb.Gettext, "en") end)

    Req.Test.stub(Twilio, fn conn ->
      Req.Test.json(conn, Map.put(@secret_body, "type", "Trial"))
    end)

    facts =
      for locale <- ~w(en et ru) do
        Gettext.put_locale(PhoenixKitWeb.Gettext, locale)
        assert {:ok, %{fact: fact} = note} = Validator.validate_connection(data())
        assert Map.keys(note) == [:fact]
        refute fact =~ "body-secret-do-not-log"
        refute fact =~ @token
        fact
      end

    assert length(Enum.uniq(facts)) == 3
    assert hd(facts) =~ "template"
  end

  test "a full account has nothing to add, and an inactive trial one is still an error" do
    Req.Test.stub(Twilio, fn conn ->
      Req.Test.json(conn, Map.put(@secret_body, "type", "Full"))
    end)

    assert Validator.validate_connection(data()) == :ok

    Req.Test.stub(Twilio, fn conn ->
      Req.Test.json(conn, %{"status" => "suspended", "type" => "Trial"})
    end)

    assert {:error, _} = Validator.validate_connection(data())
  end

  test "a 200 without a usable account status is inconclusive, even for a trial" do
    for body <- [
          %{},
          %{"status" => nil},
          %{"status" => ""},
          %{"status" => "   "},
          %{"type" => "Trial"},
          "body-secret-do-not-log"
        ] do
      Req.Test.stub(Twilio, fn conn -> Req.Test.json(conn, body) end)
      assert {:inconclusive, message} = Validator.validate_connection(data())
      refute message =~ "body-secret-do-not-log"
    end
  end

  test "401 is an error with a readable message" do
    Req.Test.stub(Twilio, fn conn ->
      conn
      |> Plug.Conn.put_status(401)
      |> Req.Test.json(%{"code" => 20_003, "message" => "Authenticate"})
    end)

    assert {:error, message} = Validator.validate_connection(data())
    assert is_binary(message) and message != ""
  end

  test "an account that is not active is an error" do
    Req.Test.stub(Twilio, fn conn -> Req.Test.json(conn, %{"status" => "suspended"}) end)
    assert {:error, message} = Validator.validate_connection(data())
    assert is_binary(message)
  end

  test "an unreachable service or a 5xx is inconclusive, not a verdict on the credentials" do
    Req.Test.stub(Twilio, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
    assert {:inconclusive, _} = Validator.validate_connection(data())

    Req.Test.stub(Twilio, fn conn -> Plug.Conn.send_resp(conn, 503, "") end)
    assert {:inconclusive, _} = Validator.validate_connection(data())
  end

  test "an account SID that is not a SID is refused before any request" do
    Req.Test.stub(Twilio, fn _conn -> flunk("no request expected") end)
    assert {:error, _} = Validator.validate_connection(%{data() | "account_sid" => "../x"})
    assert {:error, _} = Validator.validate_connection(%{})
  end

  test "neither the token nor the response body reach the log or the returned message" do
    Req.Test.stub(Twilio, fn conn -> Req.Test.json(conn, @secret_body) end)

    log =
      capture_log([level: :debug], fn ->
        assert Validator.validate_connection(data()) == :ok
      end)

    refute log =~ @token
    refute log =~ "body-secret-do-not-log"

    Req.Test.stub(Twilio, fn conn ->
      conn
      |> Plug.Conn.put_status(401)
      |> Req.Test.json(%{"message" => "body-secret-do-not-log"})
    end)

    log =
      capture_log([level: :debug], fn ->
        assert {:error, message} = Validator.validate_connection(data())
        refute message =~ "body-secret-do-not-log"
        refute message =~ @token
      end)

    refute log =~ @token
    refute log =~ "body-secret-do-not-log"
  end

  test "a failing check is made once: Req's own retry of a GET is off" do
    test = self()

    Req.Test.stub(Twilio, fn conn ->
      send(test, :hit)
      Plug.Conn.send_resp(conn, 503, "")
    end)

    assert {:inconclusive, _} = Validator.validate_connection(data())
    assert_received :hit
    refute_received :hit
  end

  test "its timeouts stay under core's 15 s probe deadline" do
    assert Validator.receive_timeout() < 15_000
  end

  describe "messages" do
    setup do
      on_exit(fn -> Gettext.put_locale(PhoenixKitWeb.Gettext, "en") end)
    end

    defp refusal do
      Req.Test.stub(Twilio, fn conn ->
        conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"message" => "x"})
      end)

      {:error, message} = Validator.validate_connection(data())
      message
    end

    test "follow the operator's locale (the one core's probe sets on its own backend)" do
      messages =
        for locale <- ~w(en et ru uk de fr) do
          Gettext.put_locale(PhoenixKitWeb.Gettext, locale)
          refusal()
        end

      assert length(Enum.uniq(messages)) == 6
      assert hd(messages) =~ "Twilio"

      for {dialect, base} <- [{"uk-UA", "uk"}, {"de_AT", "de"}, {"fr-CA", "fr"}] do
        Gettext.put_locale(PhoenixKitWeb.Gettext, base)
        expected = refusal()

        Gettext.put_locale(PhoenixKitWeb.Gettext, dialect)
        assert refusal() == expected
      end
    end

    test "an inactive account says so in fixed words, not with the response's own text" do
      Req.Test.stub(Twilio, fn conn -> Req.Test.json(conn, %{"status" => "weird-body-text"}) end)
      assert {:error, message} = Validator.validate_connection(data())
      refute message =~ "weird-body-text"
    end
  end
end
