defmodule PhoenixKitSms.Workers.SweepWorker do
  @moduledoc """
  The safety net (R8), run every ten minutes by cron. A no-op while the module
  is off.

    * `sending` for more than an hour: with the provider's message id the
      provider took it, so the row is `sent` (it keeps counting against the caps
      and callbacks may still advance it); without one → `failed`,
      `error_code: "unknown_outcome"` (R5: the request may have been taken, and
      no answer or callback came to say so);
    * `queued` for more than ten minutes → a send job is inserted again (unique
      per message, so a row that still has its job gets no second one) — this is
      what resumes rows after the module was switched on again and what resolves
      a row whose job was discarded. An interrupted verification fails here
      because only the original caller had the code;
    * `held` and due → `PhoenixKitSms.Held.due/1`.

    Each step runs on its own: one failing does not stop the others, and only
    the class of an exception is logged.
  """

  use Oban.Worker, queue: :sms, max_attempts: 3

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitSms.{Config, Held, Messages}
  alias PhoenixKitSms.Schemas.Message
  alias PhoenixKitSms.Workers.SendWorker

  require Logger

  @sending_timeout 3600
  @queued_after 600
  @batch 500

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if Config.readable?(), do: sweep(), else: {:error, "settings unreadable"}
  end

  defp sweep do
    if PhoenixKitSms.enabled?() do
      now = DateTime.utc_now()

      step(:stuck_sending, fn -> fail_stuck(now) end)
      step(:orphans, fn -> requeue_orphans(now) end)
      step(:held, fn -> Held.due(now) end)
    end

    :ok
  end

  defp step(name, fun) do
    fun.()
  rescue
    exception ->
      Logger.error("[PhoenixKitSms] sweep step #{name} failed (#{inspect(exception.__struct__)})")
  catch
    kind, _reason -> Logger.error("[PhoenixKitSms] sweep step #{name} failed (#{inspect(kind)})")
  end

  defp fail_stuck(now) do
    cutoff = DateTime.add(now, -@sending_timeout, :second)

    from(m in Message, where: m.status == "sending" and m.updated_at < ^cutoff, limit: ^@batch)
    |> RepoHelper.repo().all()
    |> Enum.each(&settle_stuck/1)
  end

  defp settle_stuck(%Message{provider_message_id: id} = row) when is_binary(id) and id != "",
    do: Messages.transition(row, "sent", %{}, from: "sending")

  defp settle_stuck(row),
    do: Messages.transition(row, "failed", %{error_code: "unknown_outcome"}, from: "sending")

  defp requeue_orphans(now) do
    cutoff = DateTime.add(now, -@queued_after, :second)

    from(m in Message,
      where:
        m.status == "queued" and
          fragment("coalesce(?, ?)", m.queued_at, m.inserted_at) < ^cutoff,
      select: struct(m, [:uuid, :source]),
      limit: ^@batch
    )
    |> RepoHelper.repo().all()
    |> Enum.each(&recover/1)
  end

  defp recover(%Message{source: "verification"} = row) do
    Messages.transition(row, "failed", %{error_code: "verification_not_sync"}, from: "queued")
  end

  defp recover(%Message{uuid: uuid}) do
    %{"message_uuid" => uuid} |> SendWorker.new() |> Oban.insert()
  end
end
