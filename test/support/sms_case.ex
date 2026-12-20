defmodule PhoenixKitSms.SmsCase do
  @moduledoc """
  Test case for the send path: the module switched on, a Twilio connection
  saved and selected, a public site address, Oban in manual mode and the
  Twilio endpoint stubbed (`Req.Test`) with a recorder that answers `201`.

  Every request the stub gets reaches the test as
  `{:twilio_request, %{path, form}}` (the form decoded, Auth Token never part
  of it).
  """

  use ExUnit.CaseTemplate

  alias PhoenixKit.Integrations
  alias PhoenixKit.PubSub.Manager, as: PubSub
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.TimeZone
  alias PhoenixKitSms.Config
  alias PhoenixKitSms.Providers.Twilio
  alias PhoenixKitSms.Schemas.Message
  alias PhoenixKitSms.Test.Repo

  @sid "AC" <> String.duplicate("a", 32)
  @token "fake-token-for-tests"
  @site "https://sms.example.org"

  using do
    quote do
      use PhoenixKitSms.DataCase, async: false
      use Oban.Testing, repo: PhoenixKitSms.Test.Repo

      import PhoenixKitSms.SmsCase

      alias PhoenixKitSms.Schemas.{Event, Message}
      alias PhoenixKitSms.Test.Repo

      setup :sms_setup
    end
  end

  @doc false
  def sms_setup(_context) do
    ExUnit.Callbacks.start_supervised!(
      {Oban, name: Oban, repo: Repo, testing: :manual, queues: [], plugins: []}
    )

    {:ok, _} = PhoenixKitSms.enable_system()
    {:ok, _} = Settings.update_setting("site_url", @site)
    {:ok, %{uuid: integration}} = Integrations.add_connection("twilio", "Test line")

    {:ok, _} =
      Integrations.save_setup(integration, %{
        "account_sid" => @sid,
        "secret_key" => @token,
        "sender" => "+3725550000"
      })

    {:ok, _} = Config.put(:integration_uuid, integration)
    {:ok, _} = Config.put(:window_enabled, false)
    {:ok, _} = Config.put(:retention_days, 90)

    stub_twilio()

    {:ok, integration: integration, token: @token, account_sid: @sid, site: @site}
  end

  @doc "The site's own address (`site_url` setting)."
  def site_url!(url) do
    {:ok, _} = Settings.update_setting("site_url", url)
    :ok
  end

  @doc "The site's time zone is the legacy offset `\"0\"`: no IANA zone anywhere."
  def legacy_site_zone! do
    {:ok, _} = Settings.update_setting("time_zone", "0")
    :ok
  end

  def subscribe_status, do: PubSub.subscribe("phoenix_kit_sms:status")

  @doc "PhoenixKit's URL prefix as a path prefix (`\"\"` for the root)."
  def url_prefix do
    case PhoenixKit.Config.get_url_prefix() do
      "/" -> ""
      other -> other
    end
  end

  def put_config!(key, value) do
    {:ok, _} = Config.put(key, value)
    :ok
  end

  def live!, do: put_config!(:mode, "live")

  @doc "Stubs Twilio: every request is sent to the test, the answer is `reply.(form)`."
  def stub_twilio(reply \\ &default_reply/1) do
    test = self()

    Req.Test.stub(Twilio, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(raw)
      send(test, {:twilio_request, %{path: conn.request_path, form: form}})

      case reply.(form) do
        {:transport_error, reason} -> Req.Test.transport_error(conn, reason)
        {status, body} -> Req.Test.json(%{conn | status: status}, body)
      end
    end)
  end

  def default_reply(_form) do
    {201,
     %{
       "sid" => "SM" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
       "status" => "queued",
       "num_segments" => "1"
     }}
  end

  @doc """
  Stubs Twilio with the recorder, for a test that expects **no** request: it
  ends with `refute_received {:twilio_request, _}`. (A `flunk` inside the stub
  would be swallowed — the send step treats an exception in the provider call
  as an unknown outcome — so the stub records and the test refutes.)
  """
  def refuse_twilio, do: stub_twilio()

  @doc "A user row (just enough for the foreign key); returns its uuid."
  def user_uuid! do
    %{rows: [[uuid]]} =
      Repo.query!(
        "INSERT INTO phoenix_kit_users (email, hashed_password, inserted_at, updated_at) " <>
          "VALUES ($1, 'x', now(), now()) RETURNING uuid",
        ["sms-user-#{System.unique_integer([:positive])}@example.test"]
      )

    Ecto.UUID.load!(uuid)
  end

  @doc "A row with the given columns, written directly (no gate, no job)."
  def insert_message!(attrs \\ %{}) do
    base = %{
      to: "+37255551234",
      body: "Tere",
      status: "queued",
      source: "api",
      mode: "live",
      encoding: "gsm7",
      segments: 1,
      tags: %{},
      queued_at: DateTime.utc_now()
    }

    base |> Map.merge(attrs) |> Message.create_changeset() |> Repo.insert!()
  end

  @doc "Moves a row's timestamps back, bypassing the module."
  def age!(%Message{uuid: uuid}, seconds, fields \\ [:inserted_at, :updated_at, :queued_at]) do
    import Ecto.Query

    at = DateTime.add(DateTime.utc_now(), -seconds, :second)
    sets = Enum.map(fields, &{&1, at})
    Repo.update_all(from(m in Message, where: m.uuid == ^uuid), set: sets)
    Repo.get!(Message, uuid)
  end

  @doc "The module's own row, fresh from the database."
  def reload(%Message{uuid: uuid}), do: Repo.get!(Message, uuid)

  def closed_window! do
    zone = "Europe/Tallinn"
    today = TimeZone.shift(DateTime.utc_now(), zone) |> Date.day_of_week()
    other = Enum.reject(1..7, &(&1 == today))
    put_config!(:timezone, zone)
    put_config!(:window_days, other)
    put_config!(:window_enabled, true)
  end

  def open_window!, do: put_config!(:window_enabled, false)

  @doc "Every settings read fails from here on (rolled back with the sandbox)."
  def settings_unreadable! do
    Repo.query!("ALTER TABLE phoenix_kit_settings RENAME TO phoenix_kit_settings_unreadable")
    :ok
  end

  def settings_readable! do
    Repo.query!("ALTER TABLE phoenix_kit_settings_unreadable RENAME TO phoenix_kit_settings")
    :ok
  end

  @doc """
  The settings become unreadable right after the test's first query of `source`
  (a table name): a database failure that begins in the middle of a call.
  """
  def settings_unreadable_after!(source) do
    test = self()
    handler = "settings-unreadable-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:phoenix_kit_sms, :test, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and meta.source == source do
          :telemetry.detach(handler)
          settings_unreadable!()
        end
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
  end

  @doc """
  Stops the supervised `Oban` instance and waits for `Oban.Registry` to drop
  its entry, so the next `Oban.insert/1` or `start_supervised!(Oban)` cannot
  race the registry's asynchronous `:DOWN` cleanup.
  """
  def stop_oban! do
    ExUnit.Callbacks.stop_supervised!(Oban)
    wait_oban_unregistered(50)
  end

  defp wait_oban_unregistered(0), do: :ok

  defp wait_oban_unregistered(tries) do
    if Oban.Registry.lookup(Oban) do
      Process.sleep(2)
      wait_oban_unregistered(tries - 1)
    else
      :ok
    end
  end

  def callback_signature(url, params, token \\ @token) do
    pairs =
      params
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(fn {k, v} -> k <> v end)

    :hmac |> :crypto.mac(:sha, token, url <> pairs) |> Base.encode64()
  end
end
