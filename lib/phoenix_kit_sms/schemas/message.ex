defmodule PhoenixKitSms.Schemas.Message do
  @moduledoc """
  One SMS in the log (`phoenix_kit_sms_messages`).

  ## Statuses

  `held` (waiting for the working window) → `queued` → `sending` → `sent` →
  `delivered` | `undelivered`; `failed` (the provider refused it or gave up),
  `merged` (folded into a summary), `blocked` (a limit, the allowlist, a
  switched-off channel) and `logged` (`log_only` mode: nothing was sent).
  A status moves forward by `rank/1`; the final ones (`final?/1`) are never
  left. The two moves back that the send step makes are the module's
  (`queued` after a retryable failure, `held` when the window closed).

  `dedup_key` makes a send idempotent (unique when present). `user_uuid`,
  `integration_uuid`, `notification_uuid`, `summary_uuid`, the status and the
  provider fields are set by the module itself, never from a form:
  `create_changeset/1` takes a trusted map with atom keys and casts nothing.
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  import Ecto.Changeset

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @statuses ~w(queued sending sent delivered undelivered failed held merged blocked logged)
  @final ~w(delivered undelivered failed merged blocked logged)
  @encodings ~w(gsm7 ucs2)
  @sources ~w(api notification verification test)
  @modes ~w(log_only allowlist live)

  @ranks %{
    "held" => 0,
    "queued" => 1,
    "sending" => 2,
    "sent" => 3,
    "delivered" => 4,
    "undelivered" => 4,
    "failed" => 4,
    "merged" => 4,
    "blocked" => 4,
    "logged" => 4
  }

  @type t :: %__MODULE__{}

  # `inspect` of a row (a log line, an error text, a crash report) must not
  # carry the recipient's number, the text or the provider's error text. The
  # `@derive` covers the struct; `redact: true` covers a changeset, whose
  # `changes` would otherwise print them (`{:error, changeset}` from `send/3`).
  @derive {Inspect, except: [:to, :body, :error_message, :tags, :dedup_key]}
  schema "phoenix_kit_sms_messages" do
    field(:to, :string, redact: true)
    field(:sender, :string)
    field(:body, :string, redact: true)
    field(:encoding, :string)
    field(:segments, :integer)
    field(:status, :string, default: "queued")
    field(:source, :string, default: "api")
    field(:mode, :string)
    field(:provider, :string)
    field(:integration_uuid, Ecto.UUID)
    field(:provider_message_id, :string)
    field(:notification_uuid, Ecto.UUID)
    field(:type_key, :string)
    field(:tags, :map, default: %{}, redact: true)
    field(:error_code, :string)
    field(:error_message, :string, redact: true)
    field(:hold_until, :utc_datetime_usec)
    field(:summary_uuid, Ecto.UUID)
    field(:summary_count, :integer)
    field(:attempts, :integer, default: 0)
    field(:price, :decimal)
    field(:price_unit, :string)
    field(:dedup_key, :string, redact: true)
    field(:queued_at, :utc_datetime_usec)
    field(:sent_at, :utc_datetime_usec)
    field(:delivered_at, :utc_datetime_usec)
    field(:failed_at, :utc_datetime_usec)

    belongs_to(:user, PhoenixKit.Users.Auth.User, foreign_key: :user_uuid, references: :uuid)

    timestamps(type: :utc_datetime_usec)
  end

  @fields ~w(to sender body encoding segments status source mode provider integration_uuid
             provider_message_id user_uuid notification_uuid type_key tags error_code
             error_message hold_until summary_uuid summary_count attempts price price_unit
             dedup_key queued_at sent_at delivered_at failed_at)a

  @doc "All statuses."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "The values of `source`."
  @spec sources() :: [String.t()]
  def sources, do: @sources

  @doc """
  The place of a status on the way forward: `held` 0, `queued` 1, `sending` 2,
  `sent` 3, every end state 4. An unknown status is `-1`, so it never wins.
  """
  @spec rank(String.t() | t()) :: integer()
  def rank(%__MODULE__{status: status}), do: rank(status)
  def rank(status) when is_binary(status), do: Map.get(@ranks, status, -1)
  def rank(_status), do: -1

  @doc "Whether a status (or a message) is an end state."
  @spec final?(String.t() | t()) :: boolean()
  def final?(%__MODULE__{status: status}), do: final?(status)
  def final?(status), do: status in @final

  @lengths [
    to: 32,
    sender: 64,
    encoding: 8,
    status: 16,
    source: 16,
    mode: 16,
    provider: 32,
    provider_message_id: 64,
    type_key: 128,
    error_code: 64,
    price_unit: 8,
    dedup_key: 255
  ]

  @doc """
  A new row from the module's own, trusted attributes: a map with **atom**
  keys, taken as they are (`Ecto.Changeset.change/2`, no casting). String keys
  are ignored, so params from a request can never reach `status`, `user_uuid`
  or the provider fields through here.
  """
  @spec create_changeset(map()) :: Ecto.Changeset.t()
  def create_changeset(attrs) when is_map(attrs) do
    %__MODULE__{}
    |> change(Map.take(attrs, @fields))
    |> validate_required([:to, :body])
    |> validate_person()
    |> validate_change(:type_key, &valid_text/2)
    |> validate_change(:dedup_key, &valid_text/2)
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:encoding, @encodings)
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:mode, @modes)
    |> validate_lengths()
    |> unique_constraint(:provider_message_id,
      name: :phoenix_kit_sms_messages_provider_message_id_index
    )
    |> unique_constraint(:dedup_key, name: :phoenix_kit_sms_messages_dedup_key_index)
    |> foreign_key_constraint(:user_uuid, name: :phoenix_kit_sms_messages_user_uuid_fkey)
  end

  # A notification is always someone's: the send step takes one without a
  # person for one whose person was deleted, and does not send it.
  defp validate_person(changeset) do
    if get_field(changeset, :source) == "notification",
      do: validate_required(changeset, [:user_uuid]),
      else: changeset
  end

  defp valid_text(key, value) do
    if is_binary(value) and String.valid?(value) and not String.contains?(value, <<0>>),
      do: [],
      else: [{key, "is invalid"}]
  end

  defp validate_lengths(changeset) do
    Enum.reduce(@lengths, changeset, fn {field, max}, acc ->
      validate_length(acc, field, max: max)
    end)
  end
end
