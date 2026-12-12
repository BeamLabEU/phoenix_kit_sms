defmodule PhoenixKitSms.Limits do
  @moduledoc """
  The caps (R2): SMS per recipient number and for the whole site over a
  rolling 24 hours (`sms_limit_user_day`, `sms_limit_global_day`).

  The count and the move to `sending` happen in one transaction, under two
  advisory locks taken in a fixed order — the number's, then the site's — so
  two workers can never both slip under a cap. Counting rules are in
  `PhoenixKitSms.Messages.count_recent/2`: the row being sent is never counted,
  and of the queued rows only those ahead of it, so a burst of messages to one
  number is cut at the cap and does not block itself.

  A verification message has its own budget per person and number (R10) and is
  outside the per-number cap, but it is a paid message like any other: it counts
  against the site's cap and is stopped by it.
  """

  import Ecto.Query

  alias PhoenixKitSms.{Config, Messages}
  alias PhoenixKitSms.Schemas.Message

  @test_per_minute 5
  @test_per_day 20

  @doc "Daily test sends allowed per administrator."
  def test_per_day, do: @test_per_day

  @doc "A message creation guard. Serialises the settings page's test sends per actor."
  @spec check_test_send(String.t()) :: :ok | {:error, :test_minute | :test_day}
  def check_test_send(actor) do
    lock("pk_sms_test:" <> actor)

    cond do
      Messages.count_test_sends(actor, 60) >= @test_per_minute -> {:error, :test_minute}
      Messages.count_test_sends(actor, 86_400) >= @test_per_day -> {:error, :test_day}
      true -> :ok
    end
  end

  @doc """
  Moves a `queued` row to `sending` (one attempt more) when no cap is reached.
  `attrs` are set on the same update (the connection the send uses).

    * `{:ok, row}` — the row is `sending`;
    * `{:blocked, "limit_user" | "limit_global"}` — the row is now `blocked`
      with that `error_code`;
    * `{:error, :not_queued}` — the row is not (or no longer) `queued`; nothing
      changed.

  Does not broadcast and does not write activity: the caller does both once its
  transaction has committed.
  """
  @spec check_and_mark_sending(Message.t(), map()) ::
          {:ok, Message.t()} | {:blocked, String.t()} | {:error, :not_queued}
  def check_and_mark_sending(%Message{uuid: uuid}, attrs \\ %{}) do
    repo = PhoenixKit.RepoHelper.repo()

    {:ok, result} =
      repo.transaction(fn ->
        case repo.one(from(m in Message, where: m.uuid == ^uuid, lock: "FOR UPDATE")) do
          %Message{status: "queued"} = row -> decide(row, attrs)
          _ -> {:error, :not_queued}
        end
      end)

    result
  end

  defp decide(%Message{source: "verification"} = row, attrs) do
    lock("pk_sms:global")
    check_site(row, attrs)
  end

  defp decide(row, attrs) do
    lock("pk_sms:to:" <> row.to)
    lock("pk_sms:global")

    if Messages.count_recent({:to, row.to}, exclude: row) >= Config.limit_user_day(),
      do: block(row, "limit_user"),
      else: check_site(row, attrs)
  end

  defp check_site(row, attrs) do
    if Messages.count_recent(:all, exclude: row) >= Config.limit_global_day(),
      do: block(row, "limit_global"),
      else: mark(row, attrs)
  end

  defp mark(row, attrs) do
    case Messages.transition(row, "sending", Map.put(attrs, :attempts, row.attempts + 1),
           broadcast: false
         ) do
      {:ok, sending} -> {:ok, sending}
      {:noop, _current} -> {:error, :not_queued}
    end
  end

  defp block(row, code) do
    Messages.transition(row, "blocked", %{error_code: code}, broadcast: false)
    {:blocked, code}
  end

  # A transaction-level advisory lock on a hash of the name: released with the
  # transaction. Two names that hash alike only wait for each other.
  defp lock(name) do
    PhoenixKit.RepoHelper.repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [name])
  end
end
