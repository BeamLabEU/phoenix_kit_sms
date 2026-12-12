defmodule PhoenixKitSms.Workers.CleanupWorker do
  @moduledoc """
  Deletes log rows older than the retention (`sms_retention_days`; `0` keeps
  everything), events with them. Run daily by cron; a no-op while the module is
  off. Rows still in flight (`queued`, `sending`, `held`) and rows sent
  within the rolling 24-hour limit are kept even after a long hold.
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
    with true <- Config.readable?(),
         {:ok, days} <- Config.fetch_retention_days() do
      if PhoenixKitSms.enabled?() and days > 0 do
        now = DateTime.utc_now()
        cutoff = DateTime.add(now, -days * 86_400, :second)
        delete_batches(cutoff, DateTime.add(now, -86_400, :second), @max_batches)
      end

      :ok
    else
      _ -> {:error, "settings unreadable"}
    end
  end

  defp delete_batches(_cutoff, _day_ago, 0), do: :ok

  defp delete_batches(cutoff, day_ago, left) do
    repo = RepoHelper.repo()

    uuids =
      repo.all(
        from(m in Message,
          where: m.inserted_at < ^cutoff and m.status not in ["queued", "sending", "held"],
          where: is_nil(m.sent_at) or m.sent_at < ^day_ago,
          where:
            m.error_code != "unknown_outcome" or is_nil(m.error_code) or m.failed_at < ^day_ago,
          select: m.uuid,
          limit: ^@batch
        )
      )

    if uuids != [] do
      repo.delete_all(from(m in Message, where: m.uuid in ^uuids))
      delete_batches(cutoff, day_ago, left - 1)
    else
      :ok
    end
  end
end
