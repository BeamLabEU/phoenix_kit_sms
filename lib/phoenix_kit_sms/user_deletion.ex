defmodule PhoenixKitSms.UserDeletion do
  @moduledoc """
  What the module does before core deletes a user (`before_user_delete/1`, R19).
  Core calls it outside the delete's transaction and for every module, whether
  or not it is switched on; a failure here never stops the delete.

    * the user's `held` rows are deleted (their events with them) — nothing
      should be sent to someone who is gone — and so is their waiting release
      job (`PhoenixKitSms.Workers.ReleaseWorker`);
    * the user's other rows lose the recipient's number, the text, the error
      text, the host's tags and the dedup key, which can name the user (`to`,
      `body`, `error_message`, `tags`, `dedup_key`), and stay as a count in the
      log (the user link itself is cleared by the database when the user goes);
    * a row of the user that is still `queued` is then not sent: the send step
      sees the blank number and ends it as `blocked`/`erased`;
    * the user is taken out of the `sms_alert_watchers` setting.

  No message is touched when the module's tables are not there; when they cannot
  even be looked for, that is logged as an error, not taken for "not installed".
  The setting is core's, so it is cleared either way. Failures are logged as
  their class only.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitSms.{Config, Migrations, UUID}
  alias PhoenixKitSms.Schemas.Message

  require Logger

  @spec run(term()) :: :ok
  def run(user_uuid) do
    with {:ok, uuid} <- UUID.normalize(user_uuid) do
      erase_messages(uuid)
      drop_watcher(uuid)
    end

    :ok
  end

  defp erase_messages(uuid) do
    case Migrations.fetch_version_runtime() do
      {:ok, version} when version > 0 ->
        erase(uuid)

      {:ok, _not_installed} ->
        :ok

      # Core calls this hook once, outside the delete: a silent skip would
      # leave the person's numbers and texts behind with no trace.
      :error ->
        Logger.error(
          "[PhoenixKitSms] a deleted user's messages were not erased: the module's tables could not be checked"
        )
    end
  rescue
    exception ->
      Logger.error(
        "[PhoenixKitSms] erasing a user's messages failed (#{inspect(exception.__struct__)})"
      )

      :ok
  catch
    kind, _reason ->
      Logger.error("[PhoenixKitSms] erasing a user's messages failed (#{inspect(kind)})")
      :ok
  end

  # A step of its own: neither it nor the erasing stops the other.
  defp drop_watcher(uuid) do
    case Config.remove_alert_watcher(uuid) do
      {:ok, _} ->
        :ok

      {:error, _reason} ->
        Logger.error("[PhoenixKitSms] a deleted user was not taken off the alert watchers")
    end
  rescue
    exception ->
      Logger.error(
        "[PhoenixKitSms] taking a user off the alert watchers failed (#{inspect(exception.__struct__)})"
      )
  catch
    kind, _reason ->
      Logger.error(
        "[PhoenixKitSms] taking a user off the alert watchers failed (#{inspect(kind)})"
      )
  end

  defp erase(uuid) do
    repo = RepoHelper.repo()
    drop_release_job(uuid)

    {:ok, _} =
      repo.transaction(fn ->
        repo.delete_all(from(m in Message, where: m.user_uuid == ^uuid and m.status == "held"))

        repo.update_all(from(m in Message, where: m.user_uuid == ^uuid),
          set: [to: "", body: "", error_message: nil, tags: %{}, dedup_key: nil]
        )
      end)
  end

  # The job is only a trigger: with the held rows gone it would find nothing,
  # but a job for someone who is gone should not wait either. A job that cannot
  # be cancelled (Oban is not running here) is not a reason to stop the erasing.
  defp drop_release_job(uuid) do
    Oban.cancel_all_jobs(
      from(j in Oban.Job,
        where: j.worker == "PhoenixKitSms.Workers.ReleaseWorker",
        where: fragment("?->>'user_uuid' = ?", j.args, ^uuid)
      )
    )
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
