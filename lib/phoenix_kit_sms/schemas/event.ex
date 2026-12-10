defmodule PhoenixKitSms.Schemas.Event do
  @moduledoc """
  One thing that happened to a message (`phoenix_kit_sms_events`): a status
  callback (`event_type` `"callback"`), or the send step's note that a Twilio
  trial template went instead of the row's text (`"trial_template"`). Every
  callback is stored, also one that does not move the status. `message_uuid` is
  set by the caller; a callback's `payload` holds its parameters without account
  identifiers beyond the message id, the trial note's holds the `"template"`
  name.
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  import Ecto.Changeset

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @type t :: %__MODULE__{}

  schema "phoenix_kit_sms_events" do
    field(:message_uuid, UUIDv7)
    field(:event_type, :string)
    field(:provider_status, :string)
    field(:error_code, :string)
    field(:payload, :map, default: %{})
    field(:occurred_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Builds an event; `occurred_at` defaults to now."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(event, attrs) do
    event
    |> cast(attrs, [:event_type, :provider_status, :error_code, :payload, :occurred_at])
    |> validate_required([:event_type, :message_uuid])
    |> validate_length(:event_type, max: 32)
    |> validate_length(:provider_status, max: 32)
    |> validate_length(:error_code, max: 64)
    |> then(fn changeset ->
      if get_field(changeset, :occurred_at),
        do: changeset,
        else: put_change(changeset, :occurred_at, DateTime.utc_now())
    end)
    |> foreign_key_constraint(:message_uuid, name: :phoenix_kit_sms_events_message_uuid_fkey)
  end
end
