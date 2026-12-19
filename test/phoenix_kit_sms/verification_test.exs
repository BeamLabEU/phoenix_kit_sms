defmodule PhoenixKitSms.VerificationTest do
  use PhoenixKitSms.SmsCase

  import ExUnit.CaptureLog
  import Ecto.Query
  import PhoenixKitSms.Fixtures

  alias PhoenixKit.Activity.Entry
  alias PhoenixKitSms.Verification

  require Logger

  @number "+37255551234"
  @own %{"user_token" => "root-token", "pk_session_accounts" => ["root-token"]}
  @borrowed %{
    "user_token" => "other-token",
    "pk_session_accounts" => ["root-token", "other-token"]
  }

  setup do
    live!()
    {:ok, user: user_fixture("verify")}
  end

  defp request(user, number \\ @number, session \\ @own),
    do: Verification.request_code(user, number, session)

  defp fresh(user), do: Repo.get!(PhoenixKit.Users.Auth.User, user.uuid)

  # The code the SMS carried (from the request the provider got).
  defp sent_code do
    assert_received {:twilio_request, %{form: %{"Body" => body}}}
    [code] = Regex.run(~r/\d{6}/, body)
    code
  end

  defp verification_rows(user \\ nil) do
    query = from(m in Message, where: m.source == "verification")
    query = if user, do: from(m in query, where: m.user_uuid == ^user.uuid), else: query
    Repo.all(query)
  end

  defp age_all!(seconds) do
    for m <- Repo.all(Message), do: age!(m, seconds)
  end

  describe "request_code/3" do
    test "sends a six-digit code; the config holds a keyed hash, not the code", %{user: user} do
      assert {:ok, :sent} = request(user)
      code = sent_code()

      assert code =~ ~r/\A\d{6}\z/

      config = sms_config(user)
      assert config["phone_pending"] == @number
      assert config["code_attempts"] == 0
      assert {:ok, expires, _} = DateTime.from_iso8601(config["code_expires_at"])
      assert_in_delta DateTime.diff(expires, DateTime.utc_now()), 600, 5

      hash = config["code_hash"]
      assert is_binary(hash)
      refute hash =~ code
      refute hash == Base.encode16(:crypto.hash(:sha256, code), case: :lower)
      refute hash == Base.encode64(:crypto.hash(:sha256, code))
      assert hash == Verification.code_hash(user.uuid, @number, code)
      # bound to the person and the number
      refute hash == Verification.code_hash(Ecto.UUID.generate(), @number, code)
      refute hash == Verification.code_hash(user.uuid, "+37255550000", code)
    end

    test "the text is in the language of the person asking, a dialect included" do
      expected = [
        {"en", "Your confirmation code: "},
        {"et", "Sinu kinnituskood: "},
        {"ru", "Ваш код подтверждения: "},
        {"uk", "Ваш код підтвердження: "},
        {"uk-UA", "Ваш код підтвердження: "},
        {"de", "Ihr Bestätigungscode: "},
        {"de_AT", "Ihr Bestätigungscode: "},
        {"fr", "Votre code de confirmation : "},
        {"fr-CA", "Votre code de confirmation : "}
      ]

      for {{locale, prefix}, i} <- Enum.with_index(expected) do
        # one person per language: the budget of codes is per person
        user = user_fixture("lang#{i}")
        Gettext.put_locale(PhoenixKitSms.Gettext, locale)
        age_all!(3600)
        assert {:ok, :sent} = request(user)
        assert_received {:twilio_request, %{form: %{"Body" => body}}}
        assert body =~ ~r/\A#{Regex.escape(prefix)}\d{6}\z/, "#{locale}: #{body}"
      end
    end

    test "the German and French texts are GSM-7, the Ukrainian one is not" do
      for {{locale, encoding}, i} <-
            Enum.with_index([{"de", :gsm7}, {"fr", :gsm7}, {"uk", :ucs2}]) do
        user = user_fixture("enc#{i}")
        Gettext.put_locale(PhoenixKitSms.Gettext, locale)
        age_all!(3600)
        assert {:ok, :sent} = request(user)
        assert_received {:twilio_request, %{form: %{"Body" => body}}}
        assert PhoenixKitSms.Text.encoding(body) == encoding
      end
    end

    test "the row holds the text with the code masked, and nothing keeps the code", %{user: user} do
      assert {:ok, :sent} = request(user)
      code = sent_code()

      assert [%Message{source: "verification", status: status, body: body, user_uuid: uuid}] =
               verification_rows()

      assert status in ["sent", "queued"]
      assert uuid == user.uuid
      assert body =~ "••••••"
      refute body =~ code

      refute inspect(Repo.all(Oban.Job)) =~ code
      refute inspect(Repo.all(from(e in Entry, where: e.module == "sms"))) =~ code

      refute inspect(Repo.query!("SELECT custom_fields FROM phoenix_kit_users").rows) =~ code
    end

    test "nothing the module logs holds the code or the number", %{user: user} do
      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      stub_twilio(fn _ -> {:transport_error, :timeout} end)

      raw =
        capture_log([level: :debug], fn ->
          # the module logs here: the outcome of this message is unknown
          assert {:error, :send_failed} = request(user)
          flush_twilio()
          stub_twilio()
          Logger.debug("sms-log-control-marker")
          assert {:ok, :sent} = request(user)
          code = sent_code()
          assert {:error, :wrong} = Verification.confirm(user, "000000", @own)
          assert :ok = Verification.confirm(user, code, @own)
          send(self(), {:code, code})
        end)

      assert_received {:code, code}
      log = without_sql(raw)

      # the controls: debug is captured, and the module did write a line about the failed send
      assert log =~ "sms-log-control-marker"
      assert log =~ "the outcome of message"

      # the code is nowhere in the log, Ecto's queries with their parameters included
      refute raw =~ code
      # the number: not in what the module writes (Ecto's debug SQL binds it, see above)
      refute log =~ "5555 1234"
      refute log =~ "37255551234"
    end

    test "a different number from the confirmed one drops the confirmation", %{user: user} do
      assert {:ok, :sent} = request(user)
      assert :ok = Verification.confirm(user, sent_code(), @own)
      assert sms_config(user)["phone"] == @number

      age_all!(7200)
      assert {:ok, :sent} = request(user, "+37255550000")

      config = sms_config(user)
      assert config["phone_pending"] == "+37255550000"
      refute config["phone_verified_at"]
      refute config["phone"]
    end

    test "the same number again keeps the confirmation until the new code is entered", %{
      user: user
    } do
      assert {:ok, :sent} = request(user)
      assert :ok = Verification.confirm(user, sent_code(), @own)
      age_all!(7200)

      assert {:ok, :sent} = request(user)
      assert sms_config(user)["phone_verified_at"]
    end

    test "a number without the country code is refused with a hint, a nonsense one is invalid",
         %{user: user} do
      assert {:error, :no_country_code} = request(user, "5555 1234")
      assert {:error, :no_country_code} = request(user, "8 5555 1234")
      assert {:error, :invalid_number} = request(user, "+12")
      assert {:error, :invalid_number} = request(user, nil)
      assert verification_rows() == []
      refute_received {:twilio_request, _}
    end

    test "00… and spaces are accepted", %{user: user} do
      assert {:ok, :sent} = request(user, "00372 5555 1234")
      assert sms_config(user)["phone_pending"] == @number
    end

    test "an impersonated session cannot ask for a code", %{user: user} do
      assert {:error, :impersonated} = request(user, @number, @borrowed)
      assert verification_rows() == []
    end

    test "a session that is not a map is refused", %{user: user} do
      assert {:error, :impersonated} = request(user, @number, nil)
    end

    test "inactive, managed and service accounts cannot", %{user: user} do
      for changes <- [
            [is_active: false],
            [managed_by_members: true, account_type: "organization"],
            [api_only: true]
          ] do
        Repo.update_all(from(u in PhoenixKit.Users.Auth.User, where: u.uuid == ^user.uuid),
          set:
            Keyword.merge(
              [
                is_active: true,
                managed_by_members: false,
                account_type: "person",
                api_only: false
              ],
              changes
            )
        )

        assert {:error, :not_eligible} = request(fresh(user))
      end

      assert verification_rows() == []
    end

    test "no secret to key the hash: unavailable, nothing sent", %{user: user} do
      previous = Application.get_env(:phoenix_kit, :secret_key_base)
      Application.put_env(:phoenix_kit, :secret_key_base, nil)
      on_exit(fn -> Application.put_env(:phoenix_kit, :secret_key_base, previous) end)

      assert {:error, :unavailable} = request(user)
      assert {:error, :unavailable} = Verification.confirm(user, "123456", @own)
      assert verification_rows() == []
    end

    test "the module off: unavailable", %{user: user} do
      {:ok, _} = PhoenixKitSms.disable_system()
      assert {:error, :unavailable} = request(user)
    end
  end

  describe "the send result is read correctly" do
    test "the provider refuses: not sent, no code stored", %{user: user} do
      stub_twilio(fn _ -> {400, %{"code" => 21_211, "message" => "bad number"}} end)

      assert {:error, :send_failed} = request(user)

      config = sms_config(user)
      refute config["code_hash"]
      refute config["phone_pending"]
      assert [%Message{status: "failed"}] = verification_rows()
    end

    test "the provider is down (5xx): not sent", %{user: user} do
      stub_twilio(fn _ -> {500, %{"message" => "oops"}} end)
      assert {:error, :send_failed} = request(user)
      refute sms_config(user)["code_hash"]
    end

    test "an unknown outcome (a timeout) is not reported as sent", %{user: user} do
      stub_twilio(fn _ -> {:transport_error, :timeout} end)
      assert {:error, :send_failed} = request(user)
      refute sms_config(user)["code_hash"]
      assert [%Message{status: "sending"}] = verification_rows()
    end

    test "no connection: not sent", %{user: user} do
      put_config!(:integration_uuid, nil)
      assert {:error, :send_failed} = request(user)
    end

    test "a failed attempt still counts against the budget of the log (it left a row)", %{
      user: user
    } do
      stub_twilio(fn _ -> {:transport_error, :timeout} end)
      for _ <- 1..3, do: assert({:error, :send_failed} = request(user))
      stub_twilio()
      assert {:error, :budget} = request(user)
    end

    test "a refusal by the provider uses the budget too: no unlimited provider calls", %{
      user: user
    } do
      stub_twilio(fn _ -> {400, %{"code" => 21_211, "message" => "bad number"}} end)
      for _ <- 1..3, do: assert({:error, :send_failed} = request(user))

      # the fourth is stopped before any call to the provider
      flush_twilio()
      assert {:error, :budget} = request(user)
      refute_received {:twilio_request, _}
      assert length(verification_rows()) == 3
    end

    test "refusals count against the number across accounts, and against the site" do
      stub_twilio(fn _ -> {400, %{"code" => 21_211, "message" => "bad number"}} end)
      users = for _ <- 1..3, do: sms_user()
      for u <- users, do: assert({:error, :send_failed} = request(u))

      other = sms_user()
      assert {:error, :budget} = request(other)

      for n <- 1..47 do
        insert_message!(%{
          source: "verification",
          status: "failed",
          to: "+3725551#{String.pad_leading("#{n}", 4, "0")}"
        })
      end

      assert {:error, :budget} = request(other, "+37255559999")
    end

    test "no connection: no row is written and nothing is counted", %{user: user} do
      put_config!(:integration_uuid, nil)
      for _ <- 1..5, do: assert({:error, :send_failed} = request(user))
      assert verification_rows() == []
    end

    test "a number that is not allowed writes no row and costs nothing", %{user: user} do
      put_config!(:mode, "allowlist")
      put_config!(:allowlist, ["+37255559999"])
      for _ <- 1..5, do: assert({:error, :not_allowed} = request(user))
      assert verification_rows() == []
    end
  end

  describe "modes" do
    test "test mode shows the code on the page; nothing is sent", %{user: user} do
      put_config!(:mode, "log_only")
      refuse_twilio()

      assert {:ok, {:shown, code}} = request(user)
      assert code =~ ~r/\A\d{6}\z/
      refute_received {:twilio_request, _}

      assert :ok = Verification.confirm(user, code, @own)
      config = sms_config(user)
      assert config["phone_verified_via"] == "log_only"
      assert config["phone"] == @number
    end

    test "test mode: the row is logged with the code masked", %{user: user} do
      put_config!(:mode, "log_only")
      assert {:ok, {:shown, code}} = request(user)
      assert [%Message{status: "logged", body: body}] = verification_rows()
      refute body =~ code
    end

    test "allowlist: a number off the list cannot be confirmed", %{user: user} do
      put_config!(:mode, "allowlist")
      put_config!(:allowlist, ["+37255559999"])

      assert {:error, :not_allowed} = request(user)
      refute_received {:twilio_request, _}
      refute sms_config(user)["code_hash"]
    end

    test "allowlist: a listed number is sent a real code", %{user: user} do
      put_config!(:mode, "allowlist")
      put_config!(:allowlist, [@number])

      assert {:ok, :sent} = request(user)
      assert :ok = Verification.confirm(user, sent_code(), @own)
      assert sms_config(user)["phone_verified_via"] == "sms"
    end

    test "live: confirmed by a real SMS", %{user: user} do
      assert {:ok, :sent} = request(user)
      assert :ok = Verification.confirm(user, sent_code(), @own)
      assert sms_config(user)["phone_verified_via"] == "sms"
    end
  end

  describe "a code with no recorded way of sending (fail closed)" do
    test "is never a confirmation", %{user: user} do
      number = @number
      hash = Verification.code_hash(user.uuid, number, "123456")
      expires = DateTime.utc_now() |> DateTime.add(600) |> DateTime.to_iso8601()

      put_sms_config(user, %{
        "phone_pending" => number,
        "code_hash" => hash,
        "code_expires_at" => expires,
        "code_attempts" => 0
      })

      assert {:error, :none} = Verification.confirm(user, "123456", @own)
      refute sms_config(user)["phone_verified_at"]
    end

    test "nor is one with a way nobody writes", %{user: user} do
      hash = Verification.code_hash(user.uuid, @number, "123456")
      expires = DateTime.utc_now() |> DateTime.add(600) |> DateTime.to_iso8601()

      put_sms_config(user, %{
        "phone_pending" => @number,
        "code_hash" => hash,
        "code_expires_at" => expires,
        "code_attempts" => 0,
        "code_via" => "carrier-pigeon"
      })

      assert {:error, :none} = Verification.confirm(user, "123456", @own)
    end
  end

  describe "the mode changes between asking and confirming" do
    test "a code shown in test mode confirms as a test-mode number, which live mode ignores", %{
      user: user
    } do
      put_config!(:mode, "log_only")
      assert {:ok, {:shown, code}} = request(user)

      put_config!(:mode, "live")
      assert :ok = Verification.confirm(user, code, @own)

      config = sms_config(user)
      assert config["phone_verified_via"] == "log_only"
      refute PhoenixKitSms.NotificationChannel.configured?(user.uuid, config)
    end
  end

  describe "confirm/3" do
    setup %{user: user} do
      assert {:ok, :sent} = request(user)
      {:ok, code: sent_code()}
    end

    test "the right code confirms the number and turns nothing on (R12)", %{
      user: user,
      code: code
    } do
      assert :ok = Verification.confirm(user, code, @own)

      config = sms_config(user)
      assert config["phone"] == @number
      assert {:ok, _, _} = DateTime.from_iso8601(config["phone_verified_at"])
      assert config["phone_verified_via"] == "sms"
      assert config["enabled"] == true
      assert (config["types"] || %{}) == %{}

      for key <- ~w(phone_pending code_hash code_expires_at code_attempts) do
        refute Map.has_key?(config, key), key
      end

      assert PhoenixKitSms.NotificationChannel.configured?(user.uuid, config)
    end

    test "confirming again re-enables a channel the module had switched off", %{
      user: user,
      code: code
    } do
      put_sms_config(user, %{
        "enabled" => false,
        "status" => "disabled",
        "disabled_reason" => "x",
        "types" => %{"test.type" => true}
      })

      assert :ok = Verification.confirm(user, code, @own)

      config = sms_config(user)
      assert config["enabled"] == true
      refute Map.has_key?(config, "status")
      refute Map.has_key?(config, "disabled_reason")
      assert config["types"] == %{"test.type" => true}
    end

    test "a wrong code is refused and counted", %{user: user} do
      assert {:error, :wrong} = Verification.confirm(user, "000000", @own)
      assert sms_config(user)["code_attempts"] == 1
      assert sms_config(user)["code_hash"]
    end

    test "five wrong codes are allowed; the sixth call is too many, even with the right code", %{
      user: user,
      code: code
    } do
      wrong = if code == "000000", do: "111111", else: "000000"
      for _ <- 1..5, do: assert({:error, :wrong} = Verification.confirm(user, wrong, @own))

      assert {:error, :too_many} = Verification.confirm(user, wrong, @own)
      assert {:error, :too_many} = Verification.confirm(user, code, @own)
      refute sms_config(user)["phone_verified_at"]
    end

    test "the right code on the fifth try still works", %{user: user, code: code} do
      wrong = if code == "000000", do: "111111", else: "000000"
      for _ <- 1..4, do: assert({:error, :wrong} = Verification.confirm(user, wrong, @own))
      assert :ok = Verification.confirm(user, code, @own)
    end

    test "a new code resets the attempts", %{user: user, code: code} do
      wrong = if code == "000000", do: "111111", else: "000000"
      for _ <- 1..5, do: Verification.confirm(user, wrong, @own)
      assert {:error, :too_many} = Verification.confirm(user, code, @own)

      assert {:ok, :sent} = request(user)
      assert sms_config(user)["code_attempts"] == 0
      assert :ok = Verification.confirm(user, sent_code(), @own)
    end

    test "an expired code is refused and cleared", %{user: user, code: code} do
      past = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -1, :second))
      put_sms_config(user, %{"code_expires_at" => past})

      assert {:error, :expired} = Verification.confirm(user, code, @own)

      config = sms_config(user)
      refute Map.has_key?(config, "code_hash")
      refute Map.has_key?(config, "phone_pending")
      assert {:error, :none} = Verification.confirm(user, code, @own)
    end

    test "nothing pending: none" do
      other = user_fixture("none")
      assert {:error, :none} = Verification.confirm(other, "123456", @own)
    end

    test "a code is single use", %{user: user, code: code} do
      assert :ok = Verification.confirm(user, code, @own)
      assert {:error, :none} = Verification.confirm(user, code, @own)
    end

    test "junk input is a wrong code, not a crash", %{user: user} do
      assert {:error, :wrong} = Verification.confirm(user, nil, @own)
      assert {:error, :wrong} = Verification.confirm(user, String.duplicate("9", 1000), @own)
      assert {:error, :wrong} = Verification.confirm(user, " 12 ", @own)
    end

    test "spaces around the right code do not matter", %{user: user, code: code} do
      assert :ok = Verification.confirm(user, " " <> code <> " ", @own)
    end

    test "an impersonated session cannot enter a code", %{user: user, code: code} do
      assert {:error, :impersonated} = Verification.confirm(user, code, @borrowed)
      assert sms_config(user)["code_hash"]
    end

    test "another account's hash is not accepted (the hash is bound to the person)", %{
      user: user,
      code: code
    } do
      other = user_fixture("other")
      stolen = sms_config(user)

      put_sms_config(
        other,
        Map.take(stolen, ~w(phone_pending code_hash code_expires_at code_attempts code_via))
      )

      assert {:error, :wrong} = Verification.confirm(other, code, @own)
    end
  end

  describe "the budgets (R10)" do
    test "three codes an hour per person; the fourth is refused before anything is sent", %{
      user: user
    } do
      for _ <- 1..3, do: assert({:ok, :sent} = request(user))
      flush_twilio()

      assert {:error, :budget} = request(user)
      refute_received {:twilio_request, _}
      assert length(verification_rows(user)) == 3
    end

    test "an hour later the person may ask again", %{user: user} do
      for _ <- 1..3, do: assert({:ok, :sent} = request(user))
      age_all!(3700)
      assert {:ok, :sent} = request(user)
    end

    test "ten a day per person", %{user: user} do
      for _ <- 1..3, do: assert({:ok, :sent} = request(user))
      age_all!(3700)
      for _ <- 1..3, do: assert({:ok, :sent} = request(user))
      age_all!(3700)
      for _ <- 1..3, do: assert({:ok, :sent} = request(user))
      age_all!(3700)
      assert {:ok, :sent} = request(user)
      age_all!(3700)

      assert {:error, :budget} = request(user)
      age_all!(86_400)
      assert {:ok, :sent} = request(user)
    end

    test "three an hour per number across accounts" do
      users = for i <- 1..4, do: user_fixture("many#{i}")
      for u <- Enum.take(users, 3), do: assert({:ok, :sent} = request(u))

      assert {:error, :budget} = request(List.last(users))
      # another number is not affected
      assert {:ok, :sent} = request(List.last(users), "+37255550000")
    end

    test "removing the number does not reset the budget" do
      user = user_fixture("loop")
      for _ <- 1..3, do: assert({:ok, :sent} = request(user))
      assert :ok = Verification.remove(user, @own)
      assert {:error, :budget} = request(user)
    end

    test "fifty verification messages a day for the whole site" do
      for i <- 1..50 do
        insert_message!(%{
          source: "verification",
          status: "sent",
          to: "+3725550#{String.pad_leading(Integer.to_string(i), 4, "0")}",
          user_uuid: user_uuid!()
        })
        |> age!(7200)
      end

      user = user_fixture("site")
      assert {:error, :budget} = request(user)
      refute_received {:twilio_request, _}
    end

    test "the cap per number does not hold codes back", %{user: user} do
      put_config!(:limit_user_day, 1)
      for _ <- 1..3, do: assert({:ok, :sent} = request(user))
    end

    test "the site's daily limit holds codes back like any other message", %{user: user} do
      put_config!(:limit_global_day, 2)
      insert_message!(%{status: "sent", to: "+37255550001"})

      assert {:ok, :sent} = request(user)
      assert_received {:twilio_request, _}
      pending = sms_config(user)

      assert {:error, :send_failed} = request(user)
      refute_received {:twilio_request, _}
      assert sms_config(user) == pending
      assert Enum.any?(verification_rows(user), &(&1.error_code == "limit_global"))
    end

    test "requests refused at the site's limit use up the person's own budget", %{user: user} do
      put_config!(:limit_global_day, 1)
      insert_message!(%{status: "sent", to: "+37255550001"})

      for _ <- 1..3, do: assert({:error, :send_failed} = request(user))
      assert {:error, :budget} = request(user)

      assert length(verification_rows(user)) == 3
      refute_received {:twilio_request, _}
    end

    test "such refusals use up neither the number's budget nor the site's", %{user: user} do
      for _ <- 1..50 do
        insert_message!(%{
          source: "verification",
          status: "blocked",
          error_code: "limit_global",
          to: @number,
          user_uuid: user_uuid!()
        })
      end

      assert {:ok, :sent} = request(user)
    end

    test "a blocked row is not an attempt, a failed one is", %{user: user} do
      for _ <- 1..3 do
        insert_message!(%{
          source: "verification",
          status: "blocked",
          to: @number,
          user_uuid: user.uuid
        })
      end

      for _ <- 1..3, do: assert({:ok, :sent} = request(user))
      assert {:error, :budget} = request(user)
    end
  end

  describe "remove/2" do
    test "clears the number and turns the channel off; the type choices stay" do
      user =
        sms_user(
          extra: %{
            "code_hash" => "x",
            "phone_pending" => "+1",
            "status" => "disabled",
            "disabled_reason" => PhoenixKitSms.Account.number_failure_reason()
          }
        )

      assert :ok = Verification.remove(user, @own)

      config = sms_config(user)

      # the reason of a switch-off goes with the number it was about
      for key <- ~w(phone phone_verified_at phone_verified_via phone_pending code_hash
                    code_expires_at code_attempts status disabled_reason) do
        refute Map.has_key?(config, key), key
      end

      assert config["enabled"] == false
      assert config["types"] == %{"test.type" => true}
      refute PhoenixKitSms.NotificationChannel.configured?(user.uuid, config)
    end

    test "a borrowed session cannot remove it", %{user: _} do
      user = sms_user()
      assert {:error, :impersonated} = Verification.remove(user, @borrowed)
      assert sms_config(user)["phone"]
    end

    test "removing when there is nothing is fine", %{user: user} do
      assert :ok = Verification.remove(user, @own)
    end
  end

  describe "activity" do
    test "nothing about numbers or codes is written", %{user: user} do
      assert {:ok, :sent} = request(user)
      assert :ok = Verification.confirm(user, sent_code(), @own)
      assert :ok = Verification.remove(user, @own)

      for entry <- Repo.all(from(e in Entry, where: e.module == "sms")) do
        refute inspect(entry) =~ "37255551234"
      end
    end
  end

  # What the module and the framework write, not Ecto's SQL log: at debug level Ecto
  # prints every query with its bound parameters (core's own writes to the users
  # table included); that log is the host's to switch off.
  defp without_sql(log) do
    ~r/\n(?=\d\d:\d\d:\d\d\.\d+ \[)/
    |> Regex.split(log)
    |> Enum.reject(&String.contains?(&1, ["QUERY OK", "QUERY ERROR"]))
    |> Enum.join("\n")
  end

  defp flush_twilio do
    receive do
      {:twilio_request, _} -> flush_twilio()
    after
      0 -> :ok
    end
  end
end
