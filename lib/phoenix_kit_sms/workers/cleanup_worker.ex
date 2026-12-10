defmodule PhoenixKitSms.Workers.CleanupWorker do
  @moduledoc """
  Deletes log rows older than the retention (`sms_retention_days`; `0` keeps
  everything), events with them. Run daily by cron; a no-op while the module is
  off. Rows still in flight (`queued`, `sending`, `held`) are never deleted.
  Works in batches, so a long backlog does not hold one huge transaction.
  """

  use Oban.Worker, queue: :sms, max_attempts: 3

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitSms.Config
  alias PhoenixKitSms.Schemas.Message

  @batch 100
  @max_batches 500

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    days = Config.retention_days()

    if PhoenixKitSms.enabled?() and days > 0 do
      cutoff = DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
      delete_batches(cutoff, @max_batches)
    end

    :ok
  end

  defp delete_batches(_cutoff, 0), do: :ok

  defp delete_batches(cutoff, left) do
    repo = RepoHelper.repo()

    uuids =
      repo.all(
        from(m in Message,
          where: m.inserted_at < ^cutoff and m.status not in ["queued", "sending", "held"],
          select: m.uuid,
          limit: ^@batch
        )
      )

    if uuids != [] do
      repo.delete_all(from(m in Message, where: m.uuid in ^uuids))
      delete_batches(cutoff, left - 1)
    else
      :ok
    end
  end
end
