defmodule PhoenixKitSms.LimitsTest do
  use PhoenixKitSms.SmsCase

  alias Ecto.Adapters.SQL
  alias PhoenixKitSms.{Limits, Messages}

  setup do
    live!()
    :ok
  end

  describe "the cap counts" do
    # On a small table the planner prefers a scan or the status index; with those
    # off the plan shows whether the expression indexes CAN serve the query (an
    # expression they do not match would still scan).
    test "are served by the indexes on the last day's rows, not a table scan" do
      row = insert_message!()

      for scope <- [{:to, row.to}, :all] do
        {sql, params} =
          SQL.to_sql(:all, Repo, Messages.recent_query(scope, exclude: row))

        Repo.query!("SET LOCAL enable_seqscan = off")
        Repo.query!("SET LOCAL enable_bitmapscan = off")
        %{rows: rows} = Repo.query!("EXPLAIN " <> sql, params)
        plan = rows |> List.flatten() |> Enum.join("\n")

        assert plan =~ "counted_index", plan
        refute plan =~ "Seq Scan", plan
      end
    end
  end

  describe "check_and_mark_sending/1" do
    test "under the cap the row becomes sending, with one more attempt" do
      msg = insert_message!()

      assert {:ok, %Message{status: "sending", attempts: 1}} = Limits.check_and_mark_sending(msg)
      assert reload(msg).status == "sending"
    end

    test "the third message to a number is blocked when the user cap is 2" do
      put_config!(:limit_user_day, 2)
      insert_message!(%{status: "sent"})
      insert_message!(%{status: "delivered"})
      msg = insert_message!()

      assert {:blocked, "limit_user"} = Limits.check_and_mark_sending(msg)
      assert %Message{status: "blocked", error_code: "limit_user"} = reload(msg)
    end

    test "other numbers are not affected by a number's cap" do
      put_config!(:limit_user_day, 1)
      insert_message!(%{to: "+37255550001", status: "sent"})
      msg = insert_message!(%{to: "+37255550002"})

      assert {:ok, _} = Limits.check_and_mark_sending(msg)
    end

    test "the global cap counts everyone" do
      put_config!(:limit_global_day, 2)
      insert_message!(%{to: "+37255550001", status: "sent"})
      insert_message!(%{to: "+37255550002", status: "sent"})
      msg = insert_message!(%{to: "+37255550003"})

      assert {:blocked, "limit_global"} = Limits.check_and_mark_sending(msg)
      assert reload(msg).error_code == "limit_global"
    end

    test "failed, held, blocked, logged and merged rows and old rows do not count" do
      put_config!(:limit_user_day, 1)
      for status <- ~w(failed held blocked logged merged), do: insert_message!(%{status: status})
      old = insert_message!(%{status: "sent"})
      age!(old, 2 * 86_400)

      assert {:ok, _} = Limits.check_and_mark_sending(insert_message!())
    end

    # The sweeper's verdict: the provider may well have taken and billed it.
    test "a failed row with an unknown outcome counts against the cap of its number" do
      put_config!(:limit_user_day, 1)
      insert_message!(%{status: "failed", error_code: "unknown_outcome"})

      assert Messages.count_recent({:to, "+37255551234"}) == 1
      assert {:blocked, "limit_user"} = Limits.check_and_mark_sending(insert_message!())
    end

    test "a failed row with an unknown outcome counts against the site cap" do
      put_config!(:limit_global_day, 1)
      insert_message!(%{to: "+37255550001", status: "failed", error_code: "unknown_outcome"})

      assert Messages.count_recent(:all) == 1
      msg = insert_message!(%{to: "+37255550002"})
      assert {:blocked, "limit_global"} = Limits.check_and_mark_sending(msg)
    end

    test "a delayed send still counts a day after queueing, including an unknown outcome" do
      now = DateTime.utc_now()
      msg = insert_message!() |> age!(23 * 3600)
      assert {:ok, sending} = Limits.check_and_mark_sending(msg)
      later = DateTime.add(now, 2 * 3600, :second)
      assert Messages.count_recent(:all, now: later) == 1

      assert {:ok, _} = Messages.transition(sending, "failed", %{error_code: "unknown_outcome"})
      assert Messages.count_recent(:all, now: later) == 1
      assert Messages.count_recent(:all, now: DateTime.add(now, 25 * 3600, :second)) == 0
    end

    test "a failed row the provider refused counts against neither" do
      put_config!(:limit_user_day, 1)
      put_config!(:limit_global_day, 1)
      insert_message!(%{status: "failed", error_code: "21211"})

      assert {:ok, _} = Limits.check_and_mark_sending(insert_message!())
    end

    test "a verification row is outside the cap of its number, and does not use it up" do
      put_config!(:limit_user_day, 1)
      insert_message!(%{status: "sent"})

      code = insert_message!(%{source: "verification"})
      assert {:ok, %Message{status: "sending"}} = Limits.check_and_mark_sending(code)

      put_config!(:limit_user_day, 2)
      assert {:ok, _} = Limits.check_and_mark_sending(insert_message!())
    end

    test "confirmation codes count against the site cap and are stopped by it" do
      put_config!(:limit_global_day, 2)
      insert_message!(%{to: "+37255550001", status: "sent", source: "verification"})

      under = insert_message!(%{to: "+37255550002", source: "verification"})
      assert {:ok, %Message{status: "sending"}} = Limits.check_and_mark_sending(under)

      over = insert_message!(%{to: "+37255550003", source: "verification"})
      assert {:blocked, "limit_global"} = Limits.check_and_mark_sending(over)
      assert %Message{status: "blocked", error_code: "limit_global"} = reload(over)

      other = insert_message!(%{to: "+37255550004"})
      assert {:blocked, "limit_global"} = Limits.check_and_mark_sending(other)
    end

    test "queued rows ahead of this one count, rows behind it do not (a burst does not block itself)" do
      put_config!(:limit_user_day, 2)
      first = insert_message!()
      second = insert_message!()
      third = insert_message!()

      # run the last one first: it sees two queued rows ahead of it
      assert {:blocked, "limit_user"} = Limits.check_and_mark_sending(third)
      assert {:ok, _} = Limits.check_and_mark_sending(first)
      assert {:ok, _} = Limits.check_and_mark_sending(second)
    end

    test "a row that is not queued any more is left alone" do
      msg = insert_message!(%{status: "sent"})
      assert {:error, :not_queued} = Limits.check_and_mark_sending(msg)
      assert reload(msg).status == "sent"
    end

    test "takes a per-number and a global advisory lock in the transaction" do
      msg = insert_message!()

      Repo.transaction(fn ->
        {:ok, _} = Limits.check_and_mark_sending(msg)

        %{rows: [[locks]]} =
          Repo.query!(
            "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()"
          )

        assert locks >= 2
        Repo.rollback(:done)
      end)
    end
  end
end
