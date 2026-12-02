defmodule PhoenixKitSms.Fixtures do
  @moduledoc """
  Users with exactly the permissions a test names, and a live browser session
  for them.
  """

  import Ecto.Query, only: [from: 2]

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
end
