defmodule PhoenixKitSms.Workers.ReleaseWorkerTest do
  use PhoenixKitSms.SmsCase

  import Ecto.Query
  import PhoenixKitSms.Fixtures

  alias PhoenixKit.Modules.Languages
  alias PhoenixKitSms.{Held, Messages}
  alias PhoenixKitSms.Workers.{ReleaseWorker, SendWorker}

  setup do
    live!()
    open_window!()
    refuse_twilio()
    {:ok, user: sms_user()}
  end

  defp past, do: DateTime.add(DateTime.utc_now(), -60, :second)

  defp held!(user, attrs \\ %{}) do
    insert_message!(
      Map.merge(
        %{
          status: "held",
          source: "notification",
          user_uuid: user.uuid,
          to: "+37255551234",
          type_key: "test.type",
          body: "Order 7: Moved",
          hold_until: past(),
          tags: Messages.respect_window_tags(%{})
        },
        attrs
      )
    )
  end

  defp release(user), do: perform_job(ReleaseWorker, %{"user_uuid" => user.uuid})

  defp rows(user, status \\ nil) do
    query = from(m in Message, where: m.user_uuid == ^user.uuid, order_by: m.inserted_at)
    query = if status, do: from(m in query, where: m.status == ^status), else: query
    Repo.all(query)
  end

  defp send_jobs, do: all_enqueued(worker: SendWorker)

  describe "a held row with no type" do
    test "is released like the others while the channel is on", %{user: user} do
      row = held!(user, %{type_key: nil})
      assert :ok = release(user)
      assert %Message{status: "queued"} = Repo.get!(Message, row.uuid)
    end

    test "is still stopped by the channel's own switch", %{user: user} do
      row = held!(user, %{type_key: nil})
      put_sms_config(user, %{"enabled" => false})
      assert :ok = release(user)
      assert %Message{status: "blocked", error_code: "turned_off"} = Repo.get!(Message, row.uuid)
    end
  end

  describe "what a failed release says" do
    test "never carries a number or a text" do
      changeset =
        Message.create_changeset(%{
          to: "+37255551234",
          body: "Your order 77 is ready",
          status: "queued",
          source: "notification",
          mode: "live",
          encoding: "gsm7",
          segments: 1,
          tags: %{},
          queued_at: DateTime.utc_now()
        })

      for reason <- [
            {:summary, {:error, changeset}},
            {:summary, {:error, :budget}},
            {:job, changeset},
            {:job, %{secret: "+37255551234"}},
            :other
          ] do
        text = ReleaseWorker.failure_text(reason)
        assert is_binary(text)
        refute text =~ "37255551234"
        refute text =~ "order 77"
      end

      assert ReleaseWorker.failure_text({:summary, {:error, :budget}}) =~ "budget"
    end
  end

  describe "fewer rows than the summary threshold" do
    test "a single held row is sent as it is, to the current number", %{user: user} do
      row = held!(user, %{to: "+37255550000"})
      user = put_sms_config(user, %{"phone" => "+37255557777"})

      assert :ok = release(user)

      assert %Message{status: "queued", to: "+37255557777", queued_at: %DateTime{}} = reload(row)
      assert_enqueued(worker: SendWorker, args: %{"message_uuid" => row.uuid})
      assert rows(user, "merged") == []
    end

    test "with the threshold raised, two rows go out one by one", %{user: user} do
      put_config!(:summary_threshold, 3)
      a = held!(user)
      b = held!(user)

      assert :ok = release(user)

      assert [%{status: "queued"}, %{status: "queued"}] = [reload(a), reload(b)]
      assert length(send_jobs()) == 2
      assert length(rows(user)) == 2
    end
  end

  describe "a summary" do
    test "three rows become one summary row and the three are merged", %{user: user} do
      held = for _ <- 1..3, do: held!(user)

      assert :ok = release(user)

      assert [summary] = Enum.filter(rows(user), &(&1.status == "queued"))
      assert summary.source == "notification"
      assert summary.to == "+37255551234"
      assert summary.body =~ "3 new notifications"
      assert summary.body =~ "https://sms.example.org"
      assert summary.body =~ "/admin/notifications"
      assert Messages.respect_window?(summary)

      for row <- held do
        assert %Message{status: "merged", summary_uuid: summary_uuid, summary_count: 3} =
                 reload(row)

        assert summary_uuid == summary.uuid
      end

      assert_enqueued(worker: SendWorker, args: %{"message_uuid" => summary.uuid})
      assert length(send_jobs()) == 1
    end

    test "the text is in the recipient's language, with the right plural form" do
      ru = sms_user(locale: "ru")
      for _ <- 1..5, do: held!(ru)
      assert :ok = release(ru)
      assert [%{body: body}] = rows(ru, "queued")
      assert body =~ "У вас 5 новых уведомлений"

      et = sms_user(locale: "et", number: "+37255550003")
      for _ <- 1..2, do: held!(et, %{to: "+37255550003"})
      assert :ok = release(et)
      assert [%{body: body}] = rows(et, "queued")
      assert body =~ "Sul on 2 uut teavitust"
    end

    test "the summary keeps the recipient's enabled dialect in the inbox link" do
      {:ok, _} = Languages.enable_system()
      {:ok, _} = Languages.add_language("fr-FR")
      {:ok, _} = Languages.add_language("fr-CA")

      for locale <- ["fr-CA", "FR_ca"] do
        user = sms_user(locale: locale)
        for _ <- 1..2, do: held!(user)
        assert :ok = release(user)
        assert [%{body: body}] = rows(user, "queued")

        assert body ==
                 "Vous avez 2 nouvelles notifications : https://sms.example.org/fr-ca/admin/notifications"
      end
    end

    test "a long Unicode summary keeps the entire link inside the four-part limit" do
      site = "https://" <> String.duplicate("subdomain.", 21) <> "example.org"
      site_url!(site)
      user = sms_user(locale: "uk-UA")
      for _ <- 1..2, do: held!(user)
      assert :ok = release(user)
      assert [%{body: body, segments: segments}] = rows(user, "queued")
      assert String.starts_with?(body, "У вас 2")
      assert String.ends_with?(body, site <> "/admin/notifications")
      assert segments <= 4
    end

    test "the process locale does not decide the language" do
      Gettext.put_locale(PhoenixKitSms.Gettext, "et")
      ru = sms_user(locale: "ru")
      for _ <- 1..2, do: held!(ru)
      assert :ok = release(ru)
      assert [%{body: body}] = rows(ru, "queued")
      assert body =~ "У вас 2 новых уведомления"
    end

    test "the summary goes through the gate: test mode logs it, and the rows are still merged",
         %{user: user} do
      put_config!(:mode, "log_only")
      held = for _ <- 1..2, do: held!(user)

      assert :ok = release(user)

      assert [%{status: "logged"}] = rows(user, "logged")
      assert Enum.all?(held, &(reload(&1).status == "merged"))
      assert send_jobs() == []
    end

    test "the summary obeys the allowlist: a current number off the list is blocked", %{
      user: user
    } do
      put_config!(:mode, "allowlist")
      for _ <- 1..2, do: held!(user)

      assert :ok = release(user)

      assert [%{error_code: "not_allowed"}] = rows(user, "blocked")
    end

    test "the summary is one SMS for the daily cap: it is queued like any other", %{user: user} do
      put_config!(:limit_user_day, 1)
      for _ <- 1..4, do: held!(user)
      assert :ok = release(user)
      assert [summary] = rows(user, "queued")
      assert :ok = perform_job(SendWorker, %{"message_uuid" => summary.uuid})
      assert_received {:twilio_request, %{form: %{"To" => "+37255551234"}}}
    end
  end

  describe "the person's state at release time" do
    test "the channel turned off: the rows are blocked, nothing is sent", %{user: user} do
      rows = for _ <- 1..3, do: held!(user)
      put_sms_config(user, %{"enabled" => false})

      assert :ok = release(user)

      assert Enum.all?(rows, fn r ->
               match?(%Message{status: "blocked", error_code: "turned_off"}, reload(r))
             end)

      assert send_jobs() == []
    end

    test "only the type that was turned off: the other types are still released", %{user: user} do
      off = held!(user, %{type_key: "other.type"})
      on = held!(user)
      put_config!(:summary_threshold, 3)

      assert :ok = release(user)

      assert %Message{status: "blocked", error_code: "turned_off"} = reload(off)
      assert %Message{status: "queued"} = reload(on)
    end

    test "no confirmed number: blocked", %{user: user} do
      row = held!(user)
      put_sms_config(user, %{"phone" => nil, "phone_verified_at" => nil})
      assert :ok = release(user)
      assert %Message{status: "blocked", error_code: "turned_off"} = reload(row)
    end

    test "an inactive account: blocked", %{user: user} do
      row = held!(user)

      Repo.update_all(from(u in PhoenixKit.Users.Auth.User, where: u.uuid == ^user.uuid),
        set: [is_active: false]
      )

      assert :ok = release(user)
      assert %Message{status: "blocked", error_code: "turned_off"} = reload(row)
    end

    test "confirmed in test mode, the mode is live now: nothing reaches the number (Review Focus 5)" do
      put_config!(:mode, "log_only")
      user = sms_user(via: "log_only")
      rows = for _ <- 1..3, do: held!(user)

      put_config!(:mode, "live")
      assert :ok = release(user)

      assert Enum.all?(rows, &(reload(&1).status == "blocked"))
      assert send_jobs() == []
      refute_received {:twilio_request, _}
    end

    test "the module is off: nothing happens, the rows stay held", %{user: user} do
      row = held!(user)
      {:ok, _} = PhoenixKitSms.disable_system()

      assert :ok = release(user)

      assert reload(row).status == "held"
    end

    test "settings that cannot be read are not 'off': the job fails, so Oban tries again", %{
      user: user
    } do
      row = held!(user)
      # rolled back with the sandbox
      Repo.query!("ALTER TABLE phoenix_kit_settings RENAME TO phoenix_kit_settings_unreadable")

      assert {:error, "release failed: settings (unreadable)"} = release(user)

      assert %Message{status: "held", error_code: nil} = reload(row)
    end
  end

  describe "the window" do
    test "still closed at run time: the rows stay held and a job is set for the next opening",
         %{user: user} do
      closed_window!()
      row = held!(user)

      assert :ok = release(user)

      assert reload(row).status == "held"
      assert [job] = all_enqueued(worker: ReleaseWorker)
      assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) == :gt
      assert DateTime.compare(reload(row).hold_until, DateTime.utc_now()) == :gt
    end

    test "no time zone: nothing is released and nothing is scheduled (R25)", %{user: user} do
      closed_window!()
      legacy_site_zone!()
      put_config!(:timezone, nil)
      row = held!(user, %{hold_until: nil})

      assert :ok = release(user)

      assert reload(row).status == "held"
      assert all_enqueued(worker: ReleaseWorker) == []
    end
  end

  describe "taking the rows" do
    test "a delayed job expires overdue rows before building a summary", %{user: user} do
      overdue = held!(user) |> age!(25 * 3600, [:hold_until])
      no_zone = held!(user, %{hold_until: nil}) |> age!(25 * 3600)
      fresh = held!(user)
      assert :ok = release(user)
      assert %Message{status: "blocked", error_code: "stale"} = reload(overdue)
      assert %Message{status: "blocked", error_code: "no_timezone"} = reload(no_zone)
      assert reload(fresh).status == "queued"
      assert length(send_jobs()) == 1
    end

    test "a closed window cannot postpone an already expired row", %{user: user} do
      closed_window!()
      overdue = held!(user) |> age!(25 * 3600, [:hold_until])
      assert :ok = release(user)
      assert %Message{status: "blocked", error_code: "stale"} = reload(overdue)
      assert all_enqueued(worker: ReleaseWorker) == []
    end

    test "a row another step already settled is left alone (from: held)", %{user: user} do
      stale = held!(user, %{hold_until: DateTime.add(DateTime.utc_now(), -25 * 3600, :second)})
      fresh = held!(user)

      # the sweeper's own pass blocks the stale one first
      Held.due(DateTime.utc_now())
      assert %Message{status: "blocked", error_code: "stale"} = reload(stale)

      assert :ok = release(user)

      assert %Message{status: "blocked", error_code: "stale"} = reload(stale)
      assert reload(fresh).status == "queued"
    end

    test "running twice sends once", %{user: user} do
      for _ <- 1..3, do: held!(user)
      assert :ok = release(user)
      assert :ok = release(user)
      assert length(rows(user, "queued")) == 1
      assert length(send_jobs()) == 1
    end

    test "other people's rows are not touched", %{user: user} do
      other = sms_user(number: "+37255550009")
      mine = held!(user)
      theirs = held!(other, %{to: "+37255550009"})
      closed_other = reload(theirs)

      assert :ok = release(user)

      assert reload(mine).status == "queued"
      assert reload(theirs) == closed_other
    end

    test "a user with nothing held: nothing happens", %{user: user} do
      assert :ok = release(user)
      assert rows(user) == []
    end

    test "junk args are ignored" do
      assert :ok = perform_job(ReleaseWorker, %{})
      assert :ok = perform_job(ReleaseWorker, %{"user_uuid" => "nope"})
    end
  end

  describe "a row that was queued, then held past a day" do
    # The window closes between the queueing and the send; days pass; the row is
    # then released.
    defp held_after_queued!(attrs) do
      row = insert_message!(Map.merge(%{tags: Messages.respect_window_tags(%{})}, attrs))
      closed_window!()
      assert :ok = perform_job(SendWorker, %{"message_uuid" => row.uuid})
      assert %Message{status: "held"} = reload(row)

      held = age!(row, 3 * 86_400)
      open_window!()
      age!(held, 60, [:hold_until])
    end

    defp assert_sent(row) do
      assert :ok = perform_job(SendWorker, %{"message_uuid" => row.uuid})
      assert_received {:twilio_request, _}
      assert %Message{status: "sent", error_code: nil} = reload(row)
    end

    test "is sent, not stale, after the release job", %{user: user} do
      row = held_after_queued!(%{user_uuid: user.uuid})

      assert :ok = release(user)

      assert_sent(row)
    end

    test "is sent, not stale, after the sweeper releases a row without a user" do
      row = held_after_queued!(%{})

      Held.due(DateTime.utc_now())

      assert_sent(row)
    end
  end

  describe "scheduling (after_hold)" do
    test "a held row schedules one job at its time; a second row adds none", %{user: user} do
      at = DateTime.add(DateTime.utc_now(), 3600, :second)
      row = held!(user, %{hold_until: at})

      assert :ok = Messages.after_hold(row)
      assert :ok = Messages.after_hold(held!(user, %{hold_until: at}))

      assert [job] = all_enqueued(worker: ReleaseWorker)
      assert job.args == %{"user_uuid" => user.uuid}
      assert DateTime.diff(job.scheduled_at, at, :second) |> abs() <= 1
    end

    test "an earlier time moves the waiting job earlier, a later one leaves it", %{user: user} do
      late = DateTime.add(DateTime.utc_now(), 7200, :second)
      early = DateTime.add(DateTime.utc_now(), 600, :second)

      Messages.after_hold(held!(user, %{hold_until: late}))
      Messages.after_hold(held!(user, %{hold_until: early}))

      assert [job] = all_enqueued(worker: ReleaseWorker)
      assert DateTime.diff(job.scheduled_at, early, :second) |> abs() <= 1

      Messages.after_hold(held!(user, %{hold_until: late}))
      assert [job2] = all_enqueued(worker: ReleaseWorker)
      assert job2.id == job.id
      assert DateTime.diff(job2.scheduled_at, early, :second) |> abs() <= 1
    end

    test "the job is scheduled at the user's earliest hold, not the row's", %{user: user} do
      early = DateTime.add(DateTime.utc_now(), 600, :second)
      late = DateTime.add(DateTime.utc_now(), 7200, :second)
      held!(user, %{hold_until: early})
      row = held!(user, %{hold_until: late})

      Messages.after_hold(row)

      assert [job] = all_enqueued(worker: ReleaseWorker)
      assert DateTime.diff(job.scheduled_at, early, :second) |> abs() <= 1
    end

    test "a row without a release time or without a user schedules nothing", %{user: user} do
      Messages.after_hold(held!(user, %{hold_until: nil}))
      Messages.after_hold(held!(user, %{user_uuid: nil, source: "api", hold_until: past()}))
      assert all_enqueued(worker: ReleaseWorker) == []
    end

    test "a time already past is released now", %{user: user} do
      Messages.after_hold(held!(user))
      assert [job] = all_enqueued(worker: ReleaseWorker)

      assert DateTime.compare(job.scheduled_at, DateTime.add(DateTime.utc_now(), 5, :second)) ==
               :lt
    end

    test "the sweeper hands a user's due row to the release job", %{user: user} do
      row = held!(user)
      Held.due(DateTime.utc_now())
      assert reload(row).status == "held"
      assert_enqueued(worker: ReleaseWorker, args: %{"user_uuid" => user.uuid})
    end

    test "a job whose user is deleted is dropped by before_user_delete/1", %{user: user} do
      Messages.after_hold(held!(user))
      assert [_] = all_enqueued(worker: ReleaseWorker)

      PhoenixKitSms.before_user_delete(user.uuid)

      assert all_enqueued(worker: ReleaseWorker) == []
    end
  end
end
