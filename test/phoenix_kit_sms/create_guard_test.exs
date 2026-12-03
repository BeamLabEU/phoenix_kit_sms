defmodule PhoenixKitSms.CreateGuardTest do
  @moduledoc """
  Two things `Messages.create/1` decides inside its own transaction: a caller's
  `guard` (the verification budget is counted there, under locks, so two
  requests cannot both pass), and the cap on held rows per person (R7).
  """

  use PhoenixKitSms.SmsCase

  alias PhoenixKitSms.Messages

  import Ecto.Query

  defp attrs(extra) do
    Map.merge(
      %{
        to: "+37255551234",
        body: "Tere",
        status: "queued",
        source: "api",
        mode: "live",
        encoding: "gsm7",
        segments: 1,
        tags: %{},
        queued_at: DateTime.utc_now()
      },
      extra
    )
  end

  describe "guard" do
    test "a guard that says no writes nothing and returns its reason" do
      assert {:error, :budget} = Messages.create(attrs(%{guard: fn -> {:error, :budget} end}))
      assert Repo.aggregate(Message, :count) == 0
      assert all_enqueued() == []
    end

    test "a guard that says yes lets the row through" do
      assert {:ok, %Message{}} = Messages.create(attrs(%{guard: fn -> :ok end}))
      assert Repo.aggregate(Message, :count) == 1
    end

    test "the guard runs inside the transaction that writes the row" do
      test = self()

      guard = fn ->
        send(test, {:in_transaction, Repo.in_transaction?()})
        :ok
      end

      assert {:ok, _} = Messages.create(attrs(%{guard: guard}))
      assert_received {:in_transaction, true}
    end

    test "send/3 passes it on and reports its reason" do
      assert {:error, :budget} =
               PhoenixKitSms.send("+37255551234", "Tere", guard: fn -> {:error, :budget} end)

      assert Repo.aggregate(Message, :count) == 0
    end

    test "a guard that raises is an error, not a half-written row" do
      assert_raise RuntimeError, fn ->
        Messages.create(attrs(%{guard: fn -> raise "boom" end}))
      end

      assert Repo.aggregate(Message, :count) == 0
    end
  end

  describe "held rows per person (R7)" do
    setup do
      {:ok, user: user_uuid!()}
    end

    defp held_attrs(user, extra \\ %{}) do
      attrs(
        Map.merge(
          %{
            status: "held",
            user_uuid: user,
            hold_until: DateTime.add(DateTime.utc_now(), 3600, :second),
            tags: Messages.respect_window_tags(%{}),
            queued_at: nil
          },
          extra
        )
      )
    end

    test "the 51st held row is blocked at creation", %{user: user} do
      for _ <- 1..50,
          do: assert({:ok, %Message{status: "held"}} = Messages.create(held_attrs(user)))

      assert {:ok, %Message{status: "blocked", error_code: "held_overflow", hold_until: nil}} =
               Messages.create(held_attrs(user))

      assert Repo.aggregate(from(m in Message, where: m.status == "held"), :count) == 50
    end

    test "another person's held rows do not count", %{user: user} do
      other = user_uuid!()
      for _ <- 1..50, do: Messages.create(held_attrs(other))
      assert {:ok, %Message{status: "held"}} = Messages.create(held_attrs(user))
    end

    test "rows that are not held do not count", %{user: user} do
      for _ <- 1..60, do: insert_message!(%{user_uuid: user, status: "queued"})
      assert {:ok, %Message{status: "held"}} = Messages.create(held_attrs(user))
    end

    test "a held row of nobody (no user) is not capped" do
      for _ <- 1..52 do
        assert {:ok, %Message{status: "held"}} = Messages.create(held_attrs(nil))
      end
    end
  end

  describe "transition/4 and the number" do
    test "is not changed by a move that is not the release of a held row" do
      row = insert_message!(%{status: "queued", to: "+37255550000"})

      assert {:ok, %Message{to: "+37255550000", status: "sent"}} =
               Messages.transition(row, "sent", %{to: "+37255551234"})

      row = insert_message!(%{status: "held", to: "+37255550000"})

      assert {:ok, %Message{to: "+37255550000", status: "queued"}} =
               Messages.transition(row, "queued", %{to: "+37255551234"})
    end
  end

  describe "transition/4 can set the number" do
    test "a held row is retargeted while it is taken" do
      row = insert_message!(%{status: "held", to: "+37255550000"})

      assert {:ok, %Message{to: "+37255551234", status: "queued"}} =
               Messages.transition(row, "queued", %{to: "+37255551234"}, from: "held")
    end
  end
end
