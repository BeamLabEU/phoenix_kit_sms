# Test helper for PhoenixKitSms.
#
# Unit tests (pure functions) always run. Integration tests (tagged
# `:integration` through PhoenixKitSms.DataCase) need the PostgreSQL database
# named in config/test.exs. If it is unusable the run ABORTS — it must not
# downgrade to "excluding :integration" and report green.
#
# The schema is built from core's versioned migrations through
# `PhoenixKit.Migration.ensure_current/2`, the call a host app makes, and then
# from this module's own chain through `Ecto.Migrator`.
#
# The only sanctioned way to run without a database is the explicit opt-in
#
#   PK_SMS_SKIP_DB=1
#
# which excludes `:integration` and says so loudly.

support_dir = Path.expand("support", __DIR__)

[
  {PhoenixKitSms.Test.Repo, "test_repo.ex"},
  {PhoenixKitSms.Test.SchemaMigration, "schema_migration.ex"},
  {PhoenixKitSms.DataCase, "data_case.ex"}
]
|> Enum.each(fn {mod, file} ->
  Code.ensure_loaded?(mod) || Code.require_file(file, support_dir)
end)

alias PhoenixKitSms.Test.Repo, as: TestRepo

db_config = Application.get_env(:phoenix_kit_sms, TestRepo, [])
db_name = db_config[:database] || "phoenix_kit_sms_test"
skip_db? = System.get_env("PK_SMS_SKIP_DB") in ["1", "true"]

if skip_db? do
  IO.puts("""

  PK_SMS_SKIP_DB=1 — skipping database "#{db_name}", excluding :integration tests.
  This is a manual opt-out for a machine with no Postgres; do NOT set it in CI.
  """)
else
  case PhoenixKit.TestSupport.PostgresPreflight.check(db_config) do
    :ok ->
      :ok

    {:error, _reason, message} ->
      IO.puts(:stderr, "\n" <> message)

      raise """
      Cannot reach test database "#{db_name}" — see the preflight diagnostic above.
      Create it (createdb #{db_name}) or set PK_SMS_SKIP_DB=1 to run unit tests only.
      """
  end

  {:ok, _} = TestRepo.start_link()
  PhoenixKit.Migration.ensure_current(TestRepo, log: false)

  Ecto.Migrator.run(
    TestRepo,
    [{PhoenixKitSms.Migrations.current_version(), PhoenixKitSms.Test.SchemaMigration}],
    :up,
    all: true,
    log: false
  )

  # An index added to V1 after a test database was built at V1 would be missing
  # from it: every statement of the chain guards itself, so it is replayed.
  for statement <- PhoenixKitSms.Migrations.up_statements("public") do
    Ecto.Adapters.SQL.query!(TestRepo, statement, [], log: false)
  end

  Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual)
end

# Minimal PhoenixKit services needed by the Settings API. No settings cache
# runs: a cache would outlive a test's rolled-back writes, so cached reads fall
# through to the database; core's warning about that is not wanted here.
Logger.put_module_level(PhoenixKit.Cache, :error)
{:ok, _pid} = PhoenixKit.PubSub.Manager.start_link([])
{:ok, _pid} = PhoenixKit.ModuleRegistry.start_link([])

# `PhoenixKit.Users.Auth.register_user/2` goes through the Hammer-backed rate
# limiter, which needs its ETS table.
{:ok, _pid} = PhoenixKit.Users.RateLimiter.Backend.start_link([])

if not skip_db? do
  {:ok, _} = Phoenix.PubSub.Supervisor.start_link(name: PhoenixKitSms.Test.PubSub)
  {:ok, _} = PhoenixKitSms.Test.Endpoint.start_link()
end

exclude = if skip_db?, do: [:integration], else: []

ExUnit.start(exclude: exclude)
