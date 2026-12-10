defmodule PhoenixKitSms.Alerts do
  @moduledoc """
  Activity entries for things that hit the whole site and could repeat for
  every message: a cap was reached, there is no usable connection, the
  provider's account refused a message. One entry per day per kind, however
  many messages meet it — the check is a cheap look at the activity table, not
  a table of its own (two workers racing may write two; that is accepted).

  An entry carries only the kind. Never a number, a text or a provider's
  message.
  """

  import Ecto.Query

  alias PhoenixKit.Activity
  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.RepoHelper

  @kinds %{
    "limit_user" => "sms.limit_reached",
    "limit_global" => "sms.limit_reached",
    "no_connection" => "sms.no_connection",
    "account_failure" => "sms.account_failure"
  }

  @doc """
  Writes the activity entry of `kind` (`"limit_user"`, `"limit_global"`,
  `"no_connection"`, `"account_failure"`) unless one was written today (UTC).
  Never raises.
  """
  @spec notice(String.t()) :: :ok
  def notice(kind) when is_map_key(@kinds, kind) do
    action = Map.fetch!(@kinds, kind)

    unless seen_today?(action, kind) do
      Activity.log("sms", action, metadata: %{"kind" => kind})
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  def notice(_kind), do: :ok

  defp seen_today?(action, kind) do
    start = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")

    RepoHelper.repo().exists?(
      from(e in Entry,
        where: e.module == "sms" and e.action == ^action and e.inserted_at >= ^start,
        where: fragment("?->>'kind' = ?", e.metadata, ^kind)
      )
    )
  end
end
