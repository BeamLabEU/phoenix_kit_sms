defmodule PhoenixKitSms.Migrations do
  @moduledoc """
  Module-owned versioned migrations for `phoenix_kit_sms` — the protocol core's
  `mix phoenix_kit.update` discovers through `PhoenixKitSms`'s
  `migration_module/0` (`current_version/0`, `migrated_version_runtime/1`,
  `up/1`, `down/1`, `up_statements/2`, `down_statements/2`). Same shape as
  `PhoenixKitAgent.Migrations`: two version readers, `up/1` re-reading the
  version before it changes anything, the SQL kept as data.

  ## Tables (V1)

    * `phoenix_kit_sms_messages` — the message log: one row per SMS, its status,
      provider ids, hold time and the `dedup_key` that makes a send idempotent.
      A message's recipient (`to`) and text (`body`) are personal data: the
      module blanks them when their user is deleted, and deletes the whole row
      after the retention period.
    * `phoenix_kit_sms_events` — what happened to a message (status callbacks);
      deleted with the message.

  Unique indexes: `(provider, provider_message_id)` where the provider id is
  known and `dedup_key`. A status callback finds its row by the message uuid in
  the callback address, not by the provider id.

  ## Version marker

  `COMMENT ON TABLE phoenix_kit_sms_messages IS 'pk_sms_schema:<N>'`. No table,
  or one without a `pk_sms_schema:` comment, reads as version 0.

  ## Idempotency and rollback

  Every statement guards itself (`IF NOT EXISTS` / `IF EXISTS`), so the chain
  can be re-run. `down/1` to version 0 **drops both tables with every message
  and event in them**. Back up the database first.

  ## Ordering

  The foreign key reaches core's `phoenix_kit_users`, so this chain runs after
  core's (`mix phoenix_kit.update` generates the module migrations after core's
  own).
  """

  use Ecto.Migration

  alias PhoenixKit.Migrations.Postgres.Helpers

  @current_version 1
  @default_prefix "public"
  @marker_prefix "pk_sms_schema:"
  @version_table "phoenix_kit_sms_messages"

  @statuses ~w(queued sending sent delivered undelivered failed held merged blocked logged)

  # Children first: the order `down_statements/2` drops them in.
  @tables ~w(phoenix_kit_sms_events phoenix_kit_sms_messages)

  @doc "The version this code expects the schema to be at."
  @spec current_version() :: pos_integer()
  def current_version, do: @current_version

  @doc "The table carrying the `pk_sms_schema:<N>` marker."
  @spec version_table() :: String.t()
  def version_table, do: @version_table

  @doc """
  Applies the chain up to `opts[:version]` (default `current_version/0`).
  Migration context only. Re-reads the installed version first: a database
  already at (or past) the target is left alone.
  """
  @spec up(keyword() | map()) :: :ok
  def up(opts \\ []) do
    opts = with_defaults(opts, @current_version)

    if migrated_version(opts) < opts.version do
      Helpers.ensure_extension!("pgcrypto")
      Helpers.ensure_uuid_v7_function(opts.prefix)

      opts.prefix
      |> up_statements(opts.version)
      |> Enum.each(&execute/1)
    end

    :ok
  end

  @doc """
  Rolls back to `opts[:version]` (default `0`). Migration context only. To 0 it
  drops both tables — see the moduledoc.
  """
  @spec down(keyword() | map()) :: :ok
  def down(opts \\ []) do
    opts = with_defaults(opts, 0)

    if migrated_version(opts) > opts.version do
      opts.prefix
      |> down_statements(opts.version)
      |> Enum.each(&execute/1)
    end

    :ok
  end

  @doc """
  The installed version, read inside a migration through `Ecto.Migration`'s
  `repo()`. No rescue: a version that cannot be read aborts the migration.
  """
  @spec migrated_version(keyword() | map()) :: non_neg_integer()
  def migrated_version(opts \\ []) do
    opts = with_defaults(opts, @current_version)
    read_version(repo(), opts.prefix)
  end

  @doc """
  The installed version, read outside a migration (what `mix phoenix_kit.update`
  calls) through PhoenixKit's configured repo. An invalid prefix raises; a
  database that cannot be reached reads as `0`, which only costs a redundant
  migration file because `up/1` re-reads the version before it changes
  anything.
  """
  @spec migrated_version_runtime(keyword() | map()) :: non_neg_integer()
  def migrated_version_runtime(opts \\ []) do
    case fetch_version_runtime(opts) do
      {:ok, version} -> version
      :error -> 0
    end
  end

  @doc """
  Like `migrated_version_runtime/1`, but a version that cannot be read is
  `:error`, not `0`: for a caller that must not take "could not look" for
  "not installed" (erasing a deleted user's messages). An invalid prefix raises.
  """
  @spec fetch_version_runtime(keyword() | map()) :: {:ok, non_neg_integer()} | :error
  def fetch_version_runtime(opts \\ []) do
    opts = with_defaults(opts, @current_version)
    {:ok, read_version(PhoenixKit.RepoHelper.repo(), opts.prefix)}
  rescue
    e in ArgumentError -> reraise e, __STACKTRACE__
    _ -> :error
  catch
    # a dead or not yet started pool exits instead of raising
    :exit, _ -> :error
  end

  @doc """
  The SQL `up/1` runs, as data. `target` is how far to go (default
  `current_version/0`); `0` is nothing. Every version from V1 on is in it:
  each statement guards itself, so the versions already applied change nothing.
  """
  @spec up_statements(String.t(), non_neg_integer()) :: [String.t()]
  def up_statements(prefix \\ @default_prefix, target \\ @current_version)

  def up_statements(prefix, target) when is_integer(target) and target >= 0 do
    validate_target!(target)
    prefix = valid_prefix!(prefix)

    if target == 0 do
      []
    else
      Enum.flat_map(1..target, &version_up(&1, prefix)) ++ [marker_statement(prefix, target)]
    end
  end

  @doc """
  The SQL `down/1` runs, as data. To `0` it drops both tables; to a version
  still in the chain it undoes every later version and re-stamps the marker.
  """
  @spec down_statements(String.t(), non_neg_integer()) :: [String.t()]
  def down_statements(prefix \\ @default_prefix, target \\ 0)

  def down_statements(prefix, target) when is_integer(target) and target >= 0 do
    validate_target!(target)
    prefix = valid_prefix!(prefix)

    if target == 0 do
      Enum.map(@tables, &"DROP TABLE IF EXISTS #{Helpers.qualify_table(&1, prefix)}")
    else
      later = if target < @current_version, do: @current_version..(target + 1)//-1, else: []
      Enum.flat_map(later, &version_down(&1, prefix)) ++ [marker_statement(prefix, target)]
    end
  end

  defp version_up(1, prefix), do: v1_statements(prefix)

  # The chain has no later version yet; `down/1` to a version below the first
  # is the drop above.
  defp version_down(_version, _prefix), do: []

  # ── V1 ────────────────────────────────────────────────────────────────

  defp v1_statements(prefix) do
    uuid7 = Helpers.uuid_v7_call(prefix)
    users = Helpers.qualify_table("phoenix_kit_users", prefix)
    msgs = Helpers.qualify_table("phoenix_kit_sms_messages", prefix)
    events = Helpers.qualify_table("phoenix_kit_sms_events", prefix)

    [
      # "to" is a reserved word: quoted wherever it is named.
      """
      CREATE TABLE IF NOT EXISTS #{msgs} (
        uuid uuid DEFAULT #{uuid7} NOT NULL,
        "to" character varying(32) DEFAULT '' NOT NULL,
        sender character varying(64),
        body text DEFAULT '' NOT NULL,
        encoding character varying(8),
        segments integer,
        status character varying(16) DEFAULT 'queued' NOT NULL,
        source character varying(16) DEFAULT 'api' NOT NULL,
        mode character varying(16),
        provider character varying(32),
        integration_uuid uuid,
        provider_message_id character varying(64),
        user_uuid uuid,
        notification_uuid uuid,
        type_key character varying(128),
        tags jsonb DEFAULT '{}'::jsonb NOT NULL,
        error_code character varying(64),
        error_message text,
        hold_until timestamp without time zone,
        summary_uuid uuid,
        summary_count integer,
        attempts integer DEFAULT 0 NOT NULL,
        price numeric(12, 6),
        price_unit character varying(8),
        dedup_key character varying(255),
        queued_at timestamp without time zone,
        sent_at timestamp without time zone,
        delivered_at timestamp without time zone,
        failed_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT now() NOT NULL,
        updated_at timestamp without time zone DEFAULT now() NOT NULL,
        CONSTRAINT phoenix_kit_sms_messages_pkey PRIMARY KEY (uuid),
        CONSTRAINT phoenix_kit_sms_messages_user_uuid_fkey FOREIGN KEY (user_uuid)
          REFERENCES #{users}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_sms_messages_status_check
          CHECK (status IN (#{Enum.map_join(@statuses, ", ", &"'#{&1}'")}))
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_sms_messages_inserted_at_index ON #{msgs} (inserted_at)",
      ~s|CREATE INDEX IF NOT EXISTS phoenix_kit_sms_messages_to_inserted_at_index ON #{msgs} ("to", inserted_at)|,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_sms_messages_user_uuid_inserted_at_index ON #{msgs} (user_uuid, inserted_at)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_sms_messages_status_hold_until_index ON #{msgs} (status, hold_until)",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_sms_messages_provider_message_id_index ON #{msgs} (provider, provider_message_id) WHERE provider_message_id IS NOT NULL",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_sms_messages_provider_message_id_lookup_index ON #{msgs} (provider_message_id) WHERE provider_message_id IS NOT NULL",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_sms_messages_dedup_key_index ON #{msgs} (dedup_key)",
      # the notification caps count the last day's rows by this expression
      "CREATE INDEX IF NOT EXISTS phoenix_kit_sms_messages_counted_index ON #{msgs} ((coalesce(sent_at, queued_at, inserted_at)))",
      ~s|CREATE INDEX IF NOT EXISTS phoenix_kit_sms_messages_to_counted_index ON #{msgs} ("to", (coalesce(sent_at, queued_at, inserted_at)))|,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_sms_messages_tags_index ON #{msgs} USING gin (tags)",
      """
      CREATE TABLE IF NOT EXISTS #{events} (
        uuid uuid DEFAULT #{uuid7} NOT NULL,
        message_uuid uuid NOT NULL,
        event_type character varying(32) NOT NULL,
        provider_status character varying(32),
        error_code character varying(64),
        payload jsonb DEFAULT '{}'::jsonb NOT NULL,
        occurred_at timestamp without time zone DEFAULT now() NOT NULL,
        inserted_at timestamp without time zone DEFAULT now() NOT NULL,
        CONSTRAINT phoenix_kit_sms_events_pkey PRIMARY KEY (uuid),
        CONSTRAINT phoenix_kit_sms_events_message_uuid_fkey FOREIGN KEY (message_uuid)
          REFERENCES #{msgs}(uuid) ON DELETE CASCADE
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_sms_events_message_uuid_index ON #{events} (message_uuid, occurred_at)"
    ]
  end

  defp marker_statement(prefix, version) do
    "COMMENT ON TABLE #{Helpers.qualify_table(@version_table, prefix)} IS '#{@marker_prefix}#{version}'"
  end

  # ── internals ─────────────────────────────────────────────────────────

  # The schema follows core's rule: the option, else `config :phoenix_kit,
  # prefix:`, else public.
  defp with_defaults(opts, version) do
    opts = Enum.into(opts, %{})
    prefix = valid_prefix!(Map.get(opts, :prefix) || configured_prefix() || @default_prefix)

    opts
    |> Map.put(:prefix, prefix)
    |> Map.put_new(:version, version)
  end

  defp configured_prefix do
    case Application.get_env(:phoenix_kit, :prefix) do
      prefix when is_binary(prefix) and prefix != "" -> prefix
      _ -> nil
    end
  end

  # Core's rules: the prefix is interpolated into the SQL.
  defp valid_prefix!(prefix) do
    :ok = Helpers.validate_prefix!(prefix)
    prefix
  end

  defp read_version(repo, prefix) do
    query = """
    SELECT pg_catalog.obj_description(c.oid, 'pg_class')
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relname = $1 AND n.nspname = $2 AND c.relkind = 'r'
    """

    case repo.query(query, [@version_table, prefix], log: false) do
      {:ok, %{rows: [[comment]]}} -> parse_version(comment)
      {:ok, %{rows: []}} -> 0
      {:error, error} -> raise error
    end
  end

  defp parse_version(@marker_prefix <> n) do
    case Integer.parse(n) do
      {version, ""} when version >= 0 -> version
      _ -> 0
    end
  end

  defp parse_version(_), do: 0

  # Stamping a version the chain does not have would make every later version
  # look applied, so it is refused.
  defp validate_target!(target) when target > @current_version do
    raise ArgumentError,
          "PhoenixKitSms.Migrations has no version #{target} " <>
            "(current_version/0 is #{@current_version})"
  end

  defp validate_target!(_target), do: :ok
end
