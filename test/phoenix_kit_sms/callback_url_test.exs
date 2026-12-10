defmodule PhoenixKitSms.CallbackUrlTest do
  use PhoenixKitSms.SmsCase

  alias PhoenixKit.Settings
  alias PhoenixKitSms.CallbackUrl

  @integration "0197a000-0000-7000-8000-000000000001"
  @message "0197a000-0000-7000-8000-000000000002"

  defp site!(url), do: {:ok, _} = Settings.update_setting("site_url", url)

  test "a public https site: the url carries the integration and the message uuid" do
    site!("https://sms.example.org")

    assert {:ok, url} = CallbackUrl.for(@message, @integration)
    uri = URI.parse(url)

    assert uri.scheme == "https"
    assert uri.host == "sms.example.org"
    assert uri.path =~ "/webhooks/sms/twilio/#{@integration}"
    assert URI.decode_query(uri.query) == %{"message" => @message}
  end

  test "a message row is accepted as well as its uuid" do
    site!("https://sms.example.org")
    msg = insert_message!()
    assert {:ok, url} = CallbackUrl.for(msg, @integration)
    assert url =~ msg.uuid
  end

  test "the path has no locale segment" do
    site!("https://sms.example.org")
    {:ok, url} = CallbackUrl.for(@message, @integration)
    refute URI.parse(url).path =~ ~r{/(en|et|ru)/}
  end

  test "http is not public" do
    site!("http://sms.example.org")
    assert CallbackUrl.for(@message, @integration) == :not_public
  end

  for host <- [
        "localhost",
        "app.localhost",
        "127.0.0.1",
        "127.1.2.3",
        "10.0.0.5",
        "172.16.0.1",
        "172.31.255.255",
        "192.168.1.10",
        "169.254.10.10",
        "0.0.0.0",
        "[::1]",
        "[fc00::1]",
        "[fd12:3456::1]",
        "[fe80::1]",
        "[::ffff:10.0.0.1]",
        "stand.local",
        "stand.test",
        "intranet"
      ] do
    test "https on #{host} is not public" do
      site!("https://#{unquote(host)}")
      assert CallbackUrl.for(@message, @integration) == :not_public
    end
  end

  for host <- [
        "sms.example.org",
        "172.32.0.1",
        "8.8.8.8",
        "app.testing.example.com",
        "[2001:db8::1]"
      ] do
    test "https on #{host} is public" do
      site!("https://#{unquote(host)}")
      assert {:ok, _} = CallbackUrl.for(@message, @integration)
    end
  end

  test "a port is allowed on a public host" do
    site!("https://sms.example.org:8443")
    assert {:ok, url} = CallbackUrl.for(@message, @integration)
    assert URI.parse(url).port == 8443
  end

  test "a uuid that is not one is refused, the url is never built from text" do
    site!("https://sms.example.org")
    assert CallbackUrl.for("x?y", @integration) == :not_public
    assert CallbackUrl.for(@message, "../etc") == :not_public
  end
end
