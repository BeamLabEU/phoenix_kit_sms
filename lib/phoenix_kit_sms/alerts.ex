defmodule PhoenixKitSms.Alerts do
  @moduledoc """
  What is told about things that hit the whole site and could repeat for every
  message: a cap was reached, there is no usable connection, the provider's
  account refused a message. One activity entry per day per kind, however many
  messages meet it — the check is a cheap look at the activity table, not a
  table of its own, made again under an advisory lock before the write, so that
  workers racing write one.

  Whoever writes the entry also sends an in-app notification (type
  `"sms_alerts"`, which a person can switch off) to each of the watchers: the
  active users of `sms_alert_watchers`, or every active Owner when there is
  none. Each reads it in their own language.

  An entry and a notification carry only the kind. Never a number, a text or a
  provider's message.

  Known edges:

    * inside a caller's own transaction the lock and the notifications join it
      (a database error among them aborts it);
    * core announces the activity entry just before the commit;
    * telling is at most once per kind per UTC day: if it fails after the day's
      entry is written, that kind stays silent until the next day;
    * watchers who switched the type off do not fall back to the Owners.
  """

  use Gettext, backend: PhoenixKitSms.Gettext

  import Ecto.Query

  alias PhoenixKit.Activity
  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Notifications
  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Users.{Auth, Permissions, Roles}
  alias PhoenixKit.Utils.{RecipientLocale, Routes}
  alias PhoenixKitSms.Config

  require Logger

  @kinds %{
    "limit_user" => "sms.limit_reached",
    "limit_global" => "sms.limit_reached",
    "no_connection" => "sms.no_connection",
    "account_failure" => "sms.account_failure"
  }

  @doc """
  Writes the activity entry of `kind` (`"limit_user"`, `"limit_global"`,
  `"no_connection"`, `"account_failure"`) and tells the watchers, unless an entry
  was written today (UTC). Never raises, exits or throws.
  """
  @spec notice(String.t()) :: :ok
  def notice(kind) when is_map_key(@kinds, kind) do
    action = Map.fetch!(@kinds, kind)

    if first_today?(action, kind), do: tell_watchers(kind)

    :ok
  rescue
    error ->
      Logger.warning("[PhoenixKitSms] an alert was not given (#{inspect(error.__struct__)})")
      :ok
  catch
    class, _reason ->
      Logger.warning("[PhoenixKitSms] an alert was not given (#{class})")
      :ok
  end

  def notice(_kind), do: :ok

  @doc """
  The users told by `notice/1`: the active ones of `sms_alert_watchers`, else
  every active Owner.
  """
  @spec watchers() :: [Auth.User.t()]
  def watchers do
    case Config.alert_watchers() |> Auth.get_users_by_uuids() |> active() do
      [] -> "Owner" |> Roles.users_with_role() |> active()
      users -> users
    end
  end

  @doc """
  The users who may be chosen as watchers: the active ones who hold the `sms`
  permission through a role or are Owners, and whoever is a watcher now, by
  e-mail.
  """
  @spec watcher_candidates() :: [Auth.User.t()]
  def watcher_candidates do
    owners = "Owner" |> Roles.users_with_role() |> Enum.map(& &1.uuid)
    holders = Enum.uniq(Permissions.users_with_permission("sms") ++ owners)
    watchers = Config.alert_watchers()

    from(u in Auth.User,
      where: (u.uuid in ^holders and u.is_active == true) or u.uuid in ^watchers,
      order_by: [asc: u.email, asc: u.uuid]
    )
    |> RepoHelper.repo().all()
  end

  defp active(users), do: Enum.filter(users, & &1.is_active)

  # Writes today's entry unless there is one; true for whoever wrote it. A look
  # without a lock answers every message after the first. Workers that all find
  # none look again and write in turns, under an advisory lock of the kind held
  # until the commit. Only a written entry is told about: without one the next
  # message would find none either, and tell again.
  defp first_today?(action, kind),
    do: not seen_today?(action, kind) and write_first(action, kind)

  defp write_first(action, kind) do
    repo = RepoHelper.repo()

    written =
      repo.transaction(fn ->
        repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["pk_sms_alert:" <> kind])

        not seen_today?(action, kind) and
          match?({:ok, _}, Activity.log("sms", action, metadata: %{"kind" => kind}))
      end)

    written == {:ok, true}
  end

  defp seen_today?(action, kind) do
    start = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")

    RepoHelper.repo().exists?(
      from(e in Entry,
        where: e.module == "sms" and e.action == ^action and e.inserted_at >= ^start,
        where: fragment("?->>'kind' = ?", e.metadata, ^kind)
      )
    )
  end

  defp tell_watchers(kind), do: Enum.each(watchers(), &tell(&1, kind))

  # One notification each: the text and the link are in the watcher's language,
  # not in that of the process (a worker, or the page of whoever sent). A failure
  # for one does not keep the others from being told; only its class is logged,
  # as the error itself may carry the person's data.
  defp tell(user, kind) do
    locale = RecipientLocale.for_rendering(user)

    Notifications.create(%{
      recipient_uuid: user.uuid,
      type: "sms_alerts",
      # Kept on the row: core names the switch that sent it from this.
      metadata: %{"type" => "sms_alerts"},
      text: text_in(locale, kind),
      icon: "hero-device-phone-mobile",
      link: Routes.path("/admin/settings/sms", locale: locale)
    })
  rescue
    error ->
      Logger.warning("[PhoenixKitSms] a watcher was not told (#{inspect(error.__struct__)})")
  catch
    class, _reason ->
      Logger.warning("[PhoenixKitSms] a watcher was not told (#{class})")
  end

  defp text_in(locale, kind) do
    RecipientLocale.in_locale(locale, fn ->
      # A locale set on this backend itself would win over `in_locale/2`.
      Gettext.with_locale(PhoenixKitSms.Gettext, RecipientLocale.global_locale(locale), fn ->
        text(kind)
      end)
    end)
  end

  defp text("limit_user"),
    do: gettext("SMS to one number are not being sent: its daily limit was reached")

  defp text("limit_global"),
    do: gettext("SMS are not being sent: the site's daily SMS limit was reached")

  defp text("no_connection"),
    do: gettext("SMS are not being sent: there is no working SMS connection")

  defp text("account_failure"),
    do: gettext("SMS are not being sent: the SMS provider refused a message (check the account)")
end
