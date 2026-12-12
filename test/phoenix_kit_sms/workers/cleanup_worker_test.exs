defmodule PhoenixKitSms.Workers.CleanupWorkerTest do
  use PhoenixKitSms.SmsCase

  alias PhoenixKitSms.Messages
  alias PhoenixKitSms.Workers.CleanupWorker

  defp cleanup, do: perform_job(CleanupWorker, %{})

  test "rows older than the retention go with their events; newer ones stay" do
    put_config!(:retention_days, 30)
    old = insert_message!(%{status: "delivered"}) |> age!(31 * 86_400)
    {:ok, _} = Messages.record_event(old, %{event_type: "callback"})
    fresh = insert_message!(%{status: "delivered"}) |> age!(29 * 86_400)

    assert :ok = cleanup()

    assert Repo.get(Message, old.uuid) == nil
    assert Repo.aggregate(Event, :count) == 0
    assert Repo.get(Message, fresh.uuid)
  end

  test "a stored retention no database date can hold does not raise" do
    for stored <- ["10000000", "1" <> String.duplicate("0", 30)] do
      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module("sms_retention_days", stored, "sms")

      old = insert_message!() |> age!(900 * 86_400)

      assert :ok = cleanup()
      assert Repo.get(Message, old.uuid)
    end
  end

  test "a message released after the retention period still counts for 24 hours" do
    put_config!(:retention_days, 1)
    msg = insert_message!(%{status: "sent", sent_at: DateTime.utc_now()}) |> age!(3 * 86_400)

    assert :ok = cleanup()
    assert Messages.count_recent(:all) == 1
    age!(msg, 25 * 3600, [:sent_at])
    assert :ok = cleanup()
    refute Repo.get(Message, msg.uuid)
  end

  test "unreadable settings fail cleanup for retry" do
    settings_unreadable!()
    assert {:error, _} = cleanup()
  end

  test "retention 0 keeps everything" do
    put_config!(:retention_days, 0)
    old = insert_message!() |> age!(900 * 86_400)

    assert :ok = cleanup()
    assert Repo.get(Message, old.uuid)
  end

  test "while the module is off nothing is deleted" do
    put_config!(:retention_days, 1)
    old = insert_message!() |> age!(5 * 86_400)
    {:ok, _} = PhoenixKitSms.disable_system()

    assert :ok = cleanup()
    assert Repo.get(Message, old.uuid)
  end

  test "works through more rows than one batch (100)" do
    import Ecto.Query
    put_config!(:retention_days, 1)
    for _ <- 1..250, do: insert_message!(%{status: "sent"})

    Repo.update_all(Message,
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -5 * 86_400, :second)]
    )

    assert :ok = cleanup()
    assert Repo.aggregate(from(m in Message), :count) == 0
  end

  test "rows still in flight are never deleted, however old" do
    put_config!(:retention_days, 1)

    kept =
      for status <- ~w(queued sending held),
          do: insert_message!(%{status: status}) |> age!(30 * 86_400)

    assert :ok = cleanup()
    for msg <- kept, do: assert(Repo.get(Message, msg.uuid))
  end

  test "the module declares its queue and both crons" do
    assert PhoenixKitSms.oban_queues() == [sms: 5]

    assert {"*/10 * * * *", PhoenixKitSms.Workers.SweepWorker} in PhoenixKitSms.oban_crons()
    assert Enum.any?(PhoenixKitSms.oban_crons(), &match?({_, CleanupWorker}, &1))
  end

  test "every worker runs on the sms queue" do
    for worker <- [
          CleanupWorker,
          PhoenixKitSms.Workers.SweepWorker,
          PhoenixKitSms.Workers.SendWorker
        ] do
      assert worker.new(%{}).changes.queue == "sms"
    end
  end
end
