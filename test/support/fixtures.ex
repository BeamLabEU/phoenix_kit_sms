defmodule PhoenixKitSms.Fixtures do
  @moduledoc """
  Users with exactly the permissions a test names, and a live browser session
  for them.
  """

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Notifications.ChannelConfig
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.{Permissions, Roles}
  alias PhoenixKitSms.Test.Repo

  @doc "A registered user (the first user of a database is made its Owner by core)."
  def user_fixture(tag \\ "user") do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "sms-#{tag}-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    Repo.get!(Auth.User, user.uuid)
  end

  @doc "The Owner of the sandbox: an existing one, or a new user made Owner."
  def owner_fixture do
    case Roles.users_with_role("Owner") do
      [owner | _] ->
        Repo.get!(Auth.User, owner.uuid)

      [] ->
        # Core makes the first user of a database its Owner.
        user = user_fixture("owner")

        unless "Owner" in Roles.get_user_roles(user),
          do: {:ok, _} = Roles.assign_role(user, "Owner")

        user
    end
  end

  @doc "A user holding one new custom role that grants exactly `permissions`."
  def user_with(permissions, tag \\ "member") do
    # Not the first user of the sandbox: that one would be the Owner.
    _ = owner_fixture()
    {:ok, role} = Roles.create_role(%{name: "SmsTest#{System.unique_integer([:positive])}"})
    for key <- permissions, do: {:ok, _} = Permissions.grant_permission(role.uuid, key)
    user = user_fixture(tag)
    {:ok, _} = Roles.assign_role(user, role.name)
    user
  end

  @doc """
  A live browser session of `user`: its raw token. The user's email is confirmed
  first (core refuses the session of an unconfirmed account).
  """
  def session_token(user) do
    Repo.update_all(from(u in Auth.User, where: u.uuid == ^user.uuid),
      set: [confirmed_at: DateTime.utc_now()]
    )

    Auth.generate_user_session_token(Repo.get!(Auth.User, user.uuid))
  end

  @doc """
  A user whose SMS channel is set up: the number confirmed (by `:via`, default
  `"sms"`), the channel on, and the given notification types switched on
  (`:types`, default `["test.type"]`). Options: `:number`, `:via`, `:types`,
  `:enabled`, `:locale`, `:extra` (more keys for the channel config).
  """
  def sms_user(opts \\ []) do
    user = user_fixture("sms")

    config =
      %{
        "phone" => opts[:number] || "+37255551234",
        "phone_verified_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "phone_verified_via" => opts[:via] || "sms",
        "enabled" => Keyword.get(opts, :enabled, true),
        "types" => Map.new(Keyword.get(opts, :types, ["test.type"]), &{&1, true})
      }
      |> Map.merge(opts[:extra] || %{})

    {:ok, _} = ChannelConfig.put(user, "sms", config)

    if locale = opts[:locale] do
      {:ok, _} =
        Auth.merge_user_custom_fields(
          Repo.get!(Auth.User, user.uuid),
          %{"preferred_locale" => locale},
          ensure_definitions: false
        )
    end

    Repo.get!(Auth.User, user.uuid)
  end

  @doc "The user's SMS channel config, fresh from the database."
  def sms_config(%{uuid: uuid}) do
    ChannelConfig.for_channel(Repo.get!(Auth.User, uuid), "sms")
  end

  @doc "Writes keys into the user's SMS channel config and returns the fresh user."
  def put_sms_config(%{uuid: uuid} = user, changes) do
    {:ok, _} =
      ChannelConfig.update(user, "sms", &Map.merge(&1, changes))

    Repo.get!(Auth.User, uuid)
  end

  @doc "A channel envelope as core's delivery worker builds it."
  def envelope(user, overrides \\ %{}) do
    Map.merge(
      %{
        recipient_uuid: user.uuid,
        type_key: "test.type",
        notification_uuid: nil,
        source_uuid: Ecto.UUID.generate(),
        locale: "en",
        content_locale: "en",
        icon: "hero-bell",
        title: "Order 7",
        text: "Moved to production",
        url: "https://sms.example.org/orders/7",
        visible: true
      },
      overrides
    )
  end
end
