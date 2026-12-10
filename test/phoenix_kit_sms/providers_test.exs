defmodule PhoenixKitSms.ProvidersTest do
  use PhoenixKitSms.DataCase, async: false

  alias PhoenixKit.Integrations
  alias PhoenixKitSms.Providers
  alias PhoenixKitSms.Providers.{LogOnly, Twilio}

  @creds %{
    "account_sid" => "AC" <> String.duplicate("a", 32),
    "secret_key" => "fake-token-for-tests",
    "sender" => "+3725550000"
  }

  defp connection(attrs \\ @creds, status \\ nil) do
    {:ok, %{uuid: uuid}} = Integrations.add_connection("twilio", "Test line")
    {:ok, _} = Integrations.save_setup(uuid, attrs)
    if status, do: :ok = Integrations.record_validation(uuid, status)
    uuid
  end

  describe "module/1" do
    test "maps a provider key to its module" do
      assert Providers.module("twilio") == Twilio
      assert Providers.module("nope") == nil
      assert Providers.module(nil) == nil
    end

    test "the do-nothing provider is not a provider a stored connection can use" do
      assert Providers.module("log_only") == nil
    end

    test "a test can add one through the application environment" do
      previous = Application.get_env(:phoenix_kit_sms, :providers)
      Application.put_env(:phoenix_kit_sms, :providers, %{"log_only" => LogOnly})

      on_exit(fn ->
        if previous,
          do: Application.put_env(:phoenix_kit_sms, :providers, previous),
          else: Application.delete_env(:phoenix_kit_sms, :providers)
      end)

      assert Providers.module("log_only") == LogOnly
      assert Providers.module("twilio") == Twilio
    end
  end

  describe "fetch/1" do
    test "a saved connection that was not tested yet is usable" do
      uuid = connection()

      assert {:ok,
              %{module: Twilio, provider: "twilio", credentials: creds, sender: "+3725550000"}} =
               Providers.fetch(uuid)

      assert creds["account_sid"] == @creds["account_sid"]
      assert creds["secret_key"] == @creds["secret_key"]
    end

    test "a connection that passed the check is usable" do
      uuid = connection(@creds, :ok)
      assert {:ok, %{module: Twilio}} = Providers.fetch(uuid)
    end

    test "a connection in an error state is no connection (core still reports it as having credentials)" do
      uuid = connection(@creds, {:error, "Twilio refused the credentials"})
      assert Integrations.connected?(uuid) == true
      assert Providers.fetch(uuid) == {:error, :no_connection}
    end

    test "any_status: the credentials of a connection in an error state are read (callbacks)" do
      uuid = connection(@creds, {:error, "Twilio refused the credentials"})

      assert Providers.fetch(uuid) == {:error, :no_connection}

      assert {:ok, %{module: Twilio, credentials: creds}} =
               Providers.fetch(uuid, any_status: true)

      assert creds["secret_key"] == @creds["secret_key"]
    end

    test "any_status: an unknown, deleted or foreign connection is still no connection" do
      uuid = connection()
      Integrations.remove_connection(uuid)
      assert Providers.fetch(uuid, any_status: true) == {:error, :no_connection}
      assert Providers.fetch("nope", any_status: true) == {:error, :no_connection}

      {:ok, %{uuid: other}} = Integrations.add_connection("openai", "Other")
      {:ok, _} = Integrations.save_setup(other, %{"api_key" => "fake"})
      assert Providers.fetch(other, any_status: true) == {:error, :no_connection}
    end

    test "a connection with missing fields is no connection" do
      uuid = connection(Map.delete(@creds, "sender"))
      assert Providers.fetch(uuid) == {:error, :no_connection}
    end

    test "the connection never shows its credentials through inspect" do
      uuid = connection()
      {:ok, conn} = Providers.fetch(uuid)

      assert %Providers.Connection{module: Twilio, integration_uuid: ^uuid} = conn
      refute inspect(conn) =~ @creds["secret_key"]
      refute inspect({:ok, conn}) =~ @creds["secret_key"]
      refute inspect(conn) =~ @creds["account_sid"]
    end

    test "a disconnected connection is no connection" do
      {:ok, %{uuid: uuid}} = Integrations.add_connection("twilio", "Empty")
      assert Providers.fetch(uuid) == {:error, :no_connection}
    end

    test "text of sixteen bytes is not a uuid, whatever Ecto.UUID.cast/1 makes of it" do
      assert {:ok, _} = Ecto.UUID.cast("twilio:Test line")
      refute PhoenixKitSms.UUID.valid?("twilio:Test line")
      assert Providers.fetch("twilio:Test line") == {:error, :no_connection}
      assert Providers.fetch("abcdefghijklmnop") == {:error, :no_connection}
      assert Providers.fetch(<<1::128>>) == {:error, :no_connection}
    end

    test "a deleted connection, nil and a name instead of a uuid are no connection" do
      uuid = connection()
      Integrations.remove_connection(uuid)

      assert Providers.fetch(uuid) == {:error, :no_connection}
      assert Providers.fetch(nil) == {:error, :no_connection}
      assert Providers.fetch("") == {:error, :no_connection}
      assert Providers.fetch("twilio") == {:error, :no_connection}
      assert Providers.fetch("twilio:Test line") == {:error, :no_connection}
    end

    test "a connection of a provider this module has no code for is no connection" do
      {:ok, %{uuid: uuid}} = Integrations.add_connection("openai", "Other")
      {:ok, _} = Integrations.save_setup(uuid, %{"api_key" => "fake"})
      assert Providers.fetch(uuid) == {:error, :no_connection}
    end
  end
end
