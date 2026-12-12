defmodule PhoenixKitSms.Web.Access do
  @moduledoc """
  The permission check of the module's admin pages, made again on every event.

  A LiveView keeps the scope it got at mount, so a role taken away while the page
  is open, a switch to another role or a logout would still read as the rights of
  the mount. The check here asks for two scopes and passes only if both hold:

    * the socket's (`:phoenix_kit_current_scope`, set by core's `on_mount`);
    * the scope of the **session** as it is now
      (`PhoenixKit.Users.Auth.SessionRef.scope_for_session/2`): the session must
      still be live, its user active and confirmed, and the scope is narrowed to
      the role the session acts as.

  The page calls `assign_session/2` in `mount/3`. The session reference is read
  from the signed session in the connected mount only; the static render has none
  and is checked against the socket's scope alone, which core's `on_mount` has just
  built from this session. A connected page without a live session is refused
  everything.
  """

  import Phoenix.Component, only: [assign: 3]

  alias PhoenixKit.Users.Auth.{Scope, SessionRef}

  @permission "sms"

  @doc "Keeps the reference of the session the page runs in (see the moduledoc)."
  @spec assign_session(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def assign_session(socket, session) do
    ref =
      with true <- Phoenix.LiveView.connected?(socket),
           {:ok, ref} <- SessionRef.from_session(session) do
        ref
      else
        _none -> nil
      end

    assign(socket, :sms_session_ref, ref)
  end

  @doc "Whether the signed-in session holds the `sms` permission now."
  @spec allowed?(Phoenix.LiveView.Socket.t()) :: boolean()
  def allowed?(socket) do
    with %Scope{} = scope <- socket.assigns[:phoenix_kit_current_scope],
         %Scope{} = now <- session_scope(socket) do
      Enum.all?([scope, now], &Scope.can?(&1, @permission))
    else
      _ -> false
    end
  end

  defp session_scope(socket) do
    if Phoenix.LiveView.connected?(socket),
      do: live_session_scope(socket),
      else: socket.assigns[:phoenix_kit_current_scope]
  end

  @doc "Whether the mounted user's browser session is still valid for profile actions."
  @spec live_session?(Phoenix.LiveView.Socket.t()) :: boolean()
  def live_session?(socket), do: match?(%Scope{}, live_session_scope(socket))

  defp live_session_scope(socket) do
    with {token_uuid, _user_uuid} <- socket.assigns[:sms_session_ref],
         %Scope{user: %{uuid: user_uuid}} <- socket.assigns[:phoenix_kit_current_scope],
         {:ok, %Scope{} = scope} <- SessionRef.scope_for_session(token_uuid, user_uuid) do
      scope
    else
      _gone -> nil
    end
  rescue
    _db_error -> nil
  end
end
