import Config

config :bcrypt_elixir, log_rounds: 4

# Integration tests need a real PostgreSQL database. Create it with:
#   createdb phoenix_kit_sms_test
config :phoenix_kit_sms, ecto_repos: [PhoenixKitSms.Test.Repo]

# `PGDATABASE` points the suite at a database the test role may not CREATE
# (a shared instance); same mechanism as core's config/test.exs.
pg_test_db =
  case System.get_env("PGDATABASE") do
    value when is_binary(value) and value != "" -> String.trim(value)
    _ -> "phoenix_kit_sms_test#{System.get_env("MIX_TEST_PARTITION")}"
  end

pg_test_pool =
  case System.get_env("PGPOOL") do
    value when is_binary(value) and value != "" ->
      case Integer.parse(String.trim(value)) do
        {size, ""} when size > 0 -> size
        _ -> raise "PGPOOL must be a positive integer, got: #{inspect(value)}"
      end

    _ ->
      System.schedulers_online() * 2
  end

config :phoenix_kit_sms, PhoenixKitSms.Test.Repo,
  username: System.get_env("PGUSER", "postgres"),
  password: System.get_env("PGPASSWORD", "postgres"),
  hostname: System.get_env("PGHOST", "localhost"),
  database: pg_test_db,
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: pg_test_pool

# Wire repo for PhoenixKit.RepoHelper — without this, all DB calls crash.
config :phoenix_kit, repo: PhoenixKitSms.Test.Repo

config :phoenix, :json_library, Jason

config :phoenix_kit, secret_key_base: String.duplicate("t", 64)

config :logger, level: :warning

# The provider HTTP calls go through Req.Test stubs, never the network.
config :phoenix_kit_sms, :req_options, plug: {Req.Test, PhoenixKitSms.Providers.Twilio}
