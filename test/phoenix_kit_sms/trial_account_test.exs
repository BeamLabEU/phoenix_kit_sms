defmodule PhoenixKitSms.TrialAccountTest do
  @moduledoc """
  A Twilio trial account refuses free text (572006): what the send step does
  about it, what the log keeps of it, and what a confirmation code does not do.
  """

  use PhoenixKitSms.SmsCase

  import PhoenixKitSms.Fixtures

  alias PhoenixKit.Integrations
  alias PhoenixKitSms.{Messages, Text, Verification}
  alias PhoenixKitSms.Web.Components
  alias PhoenixKitSms.Workers.SendWorker

  @number "+37255551234"
  @own %{"user_token" => "root-token", "pk_session_accounts" => ["root-token"]}
  @refusal %{"code" => 572_006, "message" => "Invalid template name", "status" => 400}

  setup do
    live!()
    stub_trial()
    :ok
  end

  # A trial account: free text is refused, a template name gets `answer`.
  defp stub_trial(answer \\ &default_reply/1) do
    stub_twilio(fn form ->
      if String.starts_with?(form["Body"], "sms_"), do: answer.(form), else: {400, @refusal}
    end)
  end

  defp bodies do
    receive do
      {:twilio_request, %{form: %{"Body" => body}}} -> [body | bodies()]
    after
      0 -> []
    end
  end

  defp send!(text \\ "Order 7 is ready") do
    {:ok, %Message{} = row} = PhoenixKitSms.send(@number, text, [])
    assert :ok = perform_job(SendWorker, %{"message_uuid" => row.uuid})
    reload(row)
  end

  defp trial_events(row),
    do: row |> Messages.events() |> Enum.filter(&(&1.event_type == "trial_template"))

  describe "an ordinary message" do
    test "goes out as the template, and the log says so" do
      subscribe_status()
      row = send!()

      assert bodies() == ["Order 7 is ready", "sms_order_confirmation"]
      assert row.status == "sent"
      assert row.provider_message_id
      assert row.body == "Order 7 is ready"
      assert row.error_code == nil

      assert [%{payload: %{"template" => "sms_order_confirmation"}}] = trial_events(row)

      uuid = row.uuid
      assert_received {:sms_status, ^uuid, "sent"}
    end

    test "uses the template chosen on the connection", %{integration: integration} do
      {:ok, _} =
        Integrations.save_setup(integration, %{"trial_template" => "sms_internal_alerts"})

      row = send!()

      assert [_, "sms_internal_alerts"] = bodies()
      assert [%{payload: %{"template" => "sms_internal_alerts"}}] = trial_events(row)
    end

    test "with the template request's outcome unknown, the log still names the template" do
      stub_trial(fn _ -> {:transport_error, :timeout} end)

      row = send!()

      assert row.status == "sending"
      assert [%{payload: %{"template" => "sms_order_confirmation"}}] = trial_events(row)
      assert [_, _] = bodies()
    end

    test "with the template refused too, it fails with that refusal and claims nothing" do
      stub_trial(fn _ -> {400, %{"code" => 572_005, "message" => "pending"}} end)

      row = send!()

      assert row.status == "failed"
      assert row.error_code == "572005"
      assert trial_events(row) == []
      assert [_, _] = bodies()
    end

    test "a transient failure of the template request repeats the pair, up to the worker's limit" do
      stub_trial(fn _ -> {503, %{"code" => 20_500, "message" => "down", "status" => 503}} end)
      {:ok, %Message{} = row} = PhoenixKitSms.send(@number, "Order 7 is ready", [])
      run = fn -> perform_job(SendWorker, %{"message_uuid" => row.uuid}) end

      assert {:snooze, _} = run.()
      assert reload(row).status == "queued"
      assert bodies() == ["Order 7 is ready", "sms_order_confirmation"]

      for _ <- 2..5, do: run.()

      assert %Message{status: "failed", attempts: 5, error_code: "20500"} = reload(row)

      assert bodies() ==
               List.flatten(List.duplicate(["Order 7 is ready", "sms_order_confirmation"], 4))

      assert trial_events(row) == []
    end

    test "the row keeps its own text's part count, not the template's" do
      text = String.duplicate("Заказ готов. ", 12)

      row = send!(text)

      assert row.status == "sent"
      assert row.segments == Text.segments(row.body)
      assert row.segments > 1
    end

    test "a full account's message takes the provider's part count" do
      stub_twilio(fn form ->
        {201, body} = default_reply(form)
        {201, %{body | "num_segments" => "3"}}
      end)

      assert send!().segments == 3
    end

    test "a full account's message leaves no trial note" do
      stub_twilio()

      row = send!()

      assert row.status == "sent"
      assert trial_events(row) == []
      assert bodies() == ["Order 7 is ready"]
    end
  end

  describe "a confirmation code" do
    test "is never replaced by a template: one request, the row fails" do
      assert {:ok, %Message{status: "failed", error_code: "572006"} = row} =
               PhoenixKitSms.send(@number, "Code 123456",
                 source: "verification",
                 mask: "123456"
               )

      assert bodies() == ["Code 123456"]
      assert trial_events(row) == []
    end

    test "is not reported as sent and leaves no code waiting" do
      user = user_fixture("trial")

      assert {:error, :send_failed} = Verification.request_code(user, @number, @own)

      assert [body] = bodies()
      assert body =~ ~r/\d{6}/
      refute sms_config(user)["code_hash"]
      refute sms_config(user)["phone_pending"]
    end
  end

  describe "the operator's words for the refusals" do
    # A code the module writes itself is not "Provider error <code>": the
    # provider had no part in it.
    test "name every code the module itself writes" do
      codes =
        for path <- Path.wildcard("lib/**/*.ex"),
            [_, code] <- Regex.scan(~r/error_code: "([a-z_]+)"/, File.read!(path)),
            uniq: true,
            do: code

      assert "verification_not_sync" in codes
      assert length(codes) >= 8

      for code <- codes ++ ~w(limit_user limit_global no_timezone) do
        refute Components.error_label(code) =~ code, "#{code} has no words of its own"
      end
    end

    test "name the trial account's limits in each language, not a bare code" do
      for code <- ~w(572006 572005) do
        [en, et, ru] =
          for locale <- ~w(en et ru) do
            Gettext.with_locale(PhoenixKitSms.Gettext, locale, fn ->
              Components.error_label(code)
            end)
          end

        for label <- [en, et, ru] do
          refute label =~ code
          assert label =~ "Twilio"
        end

        assert length(Enum.uniq([en, et, ru])) == 3
        assert ru =~ ~r/\p{Cyrillic}/u
      end
    end

    test "in Russian say whose text it is: «ваш», never the ambiguous «свой»" do
      Gettext.with_locale(PhoenixKitSms.Gettext, "ru", fn ->
        [twilio] = PhoenixKitSms.integration_providers()
        field = Enum.find(twilio.setup_fields, &(&1.key == "trial_template"))

        for text <- [
              field.help,
              Components.error_label("572006"),
              Components.trial_text("sms_2fa", true),
              Components.trial_text("sms_2fa", false),
              Gettext.gettext(
                PhoenixKitSms.Gettext,
                "Trial account: a Twilio template is sent instead of your own text"
              )
            ] do
          assert text =~ ~r/ваш/iu
          refute text =~ ~r/(^|\P{L})сво(й|его|и|им)($|\P{L})/iu
        end
      end)
    end

    test "say in each language which template left, sure of it or not" do
      texts =
        for accepted? <- [true, false], locale <- ~w(en et ru) do
          Gettext.with_locale(PhoenixKitSms.Gettext, locale, fn ->
            Components.trial_text("sms_2fa", accepted?)
          end)
        end

      assert Enum.all?(texts, &(&1 =~ "sms_2fa" and &1 =~ "Twilio"))
      assert length(Enum.uniq(texts)) == 6
    end
  end
end
