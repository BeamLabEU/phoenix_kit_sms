defmodule PhoenixKitSms.Verification do
  @moduledoc """
  Proving that a person owns the number they give: a six-digit code sent by SMS
  and typed back (R9, R10, R11, R24, R27). The only writer of the `phone*` and
  `code*` keys of a person's SMS channel config (R22).

  ## The code

  Six digits, valid for 10 minutes, five tries. It exists in clear only in the
  outgoing message and on the person's screen in test mode; what is stored is an
  HMAC-SHA256 keyed with a secret derived from the application's
  `secret_key_base` (`config :phoenix_kit, :secret_key_base`, else the parent
  endpoint's — none: verification is unavailable, nothing is sent or accepted)
  over the person's uuid, the number and the code, so a hash is good for one
  person and one number only, and six digits cannot be brute-forced offline
  without the secret. The attempt counter is raised inside
  `PhoenixKit.Notifications.ChannelConfig.update/3` (the row's lock) **before**
  the code is compared, so parallel guesses cannot exceed five.

  ## Budget

  The budget counts verification rows, including failed attempts. It excludes
  blocked rows except as described below. The transaction that writes the next row
  counts them under one advisory lock in the `:guard` of `PhoenixKitSms.send/3`.
  Two requests cannot take the last place. Removing or changing a number preserves
  the limits of 3 codes an hour per person **and** per number (across all
  accounts), 10 a day per person, 50 a day for the site. They are outside the
  cap per number (R2) but count against the site's daily cap
  (`sms_limit_global_day`) and are stopped by it. A request stopped that way
  counts for the person who made it, not for the number or the site.

  ## Who may

  A signed-in, active account that is not a managed organization and not a
  service (`api_only`) account, in a real session
  (`PhoenixKitWeb.Users.MultiSession.impersonated?/1` is false) — the caller
  hands over the session map, or `false` for "I checked: it is the person's own
  session" (a page that read it at mount); anything else is refused as borrowed.

  ## Modes (R9, R24)

  `log_only`: nothing is sent, the code is returned to be shown on the page and
  the number is confirmed `"log_only"`, which counts only while the mode stays
  `log_only`. `allowlist`: a number off the list cannot be confirmed. `live`: a
  number is confirmed only by a message that really went out.
  """

  import Ecto.Query

  alias PhoenixKit.Notifications.ChannelConfig
  alias PhoenixKit.RepoHelper
  alias PhoenixKitSms.{Account, Config, Locale, Phone}
  alias PhoenixKitSms.Schemas.Message
  alias PhoenixKitWeb.Users.MultiSession

  use Gettext, backend: PhoenixKitSms.Gettext

  @code_ttl 600
  @max_attempts 5
  @per_hour 3
  @per_user_day 10
  @per_site_day 50
  @hour 3600
  @day 86_400

  # What counts against the budget: every attempt that reached the provider or
  # wrote a row — sent, refused (`failed`), outcome unknown (`sending`). A row
  # the module itself stopped (`blocked`) is free. A refusal by the provider is
  # still a synchronous call and a log row, so it must not be unlimited; neither
  # must the rows a person can add while the site's cap is reached, which count
  # in their own budget.
  @not_counted ~w(blocked)
  @ways ~w(sms log_only)

  @pending_keys ~w(phone_pending code_hash code_expires_at code_attempts code_via)
  @confirmed_keys ~w(phone phone_verified_at phone_verified_via)
  @state_keys ~w(status disabled_reason)

  @type request_error ::
          :budget
          | :not_allowed
          | :invalid_number
          | :no_country_code
          | :unavailable
          | :impersonated
          | :not_eligible
          | :send_failed

  @type confirm_error ::
          :wrong
          | :expired
          | :too_many
          | :none
          | :not_allowed
          | :unavailable
          | :impersonated
          | :not_eligible

  @doc "Whether codes can be sent and checked now: the module is on and a secret exists."
  @spec available?() :: boolean()
  def available?, do: PhoenixKitSms.enabled?() and secret() != nil

  @doc """
  Sends `phone` a code. Returns `{:ok, :sent}` when a real message went out,
  `{:ok, {:shown, code}}` in test mode (the page shows the code) or an error.
  Only a message that really went out is `:sent`: a provider that refused, a
  timeout (the outcome is unknown), a missing connection and the site's daily
  cap are `{:error, :send_failed}` and store nothing. An attempt that reached the
  provider counts against the budgets whatever came of it (a missing connection
  writes nothing and counts nothing).
  """
  @spec request_code(map(), term(), term()) ::
          {:ok, :sent | {:shown, String.t()}} | {:error, request_error()}
  def request_code(user, phone, session) do
    with :ok <- real_session(session),
         {:ok, user} <- eligible(user),
         :ok <- available(),
         {:ok, number} <- number(phone),
         :ok <- allowed(number) do
      # No connection: nothing to call and no row to write, so nothing to count.
      if is_nil(Config.integration_uuid()),
        do: {:error, :send_failed},
        else: send_code(user, number, new_code())
    end
  end

  @doc """
  Checks a code. `:ok` confirms the number (and switches the channel on; it
  switches no notification type on, R12). Otherwise `{:error, reason}`: `:wrong`
  (counted), `:expired`, `:too_many` (five wrong codes: ask for a new one) or
  `:none` (no code is waiting).
  """
  @spec confirm(map(), term(), term()) :: :ok | {:error, confirm_error()}
  def confirm(user, code, session) do
    with :ok <- real_session(session),
         {:ok, user} <- eligible(user),
         :ok <- available() do
      check(user, code)
    end
  end

  @doc """
  Removes the person's number and everything about its confirmation and turns
  the channel off; their choices of notification types are left.
  """
  @spec remove(map(), term()) :: :ok | {:error, :impersonated | :not_eligible | :unavailable}
  def remove(user, session) do
    with :ok <- real_session(session),
         {:ok, user} <- eligible(user) do
      case ChannelConfig.update(user, Account.channel_key(), &forget/1) do
        {:ok, _user} -> :ok
        {:error, _reason} -> {:error, :unavailable}
      end
    end
  end

  # ── who may ───────────────────────────────────────────────────────────

  # The session map as it is, or what a page computed from it at mount
  # (`MultiSession.impersonated?/1`): a LiveView keeps that boolean, not the
  # session, whose tokens should not sit in its state.
  defp real_session(session) when is_map(session) do
    if MultiSession.impersonated?(session), do: {:error, :impersonated}, else: :ok
  end

  defp real_session(false), do: :ok

  defp real_session(_session), do: {:error, :impersonated}

  defp eligible(%{uuid: uuid}) when is_binary(uuid) do
    user = Account.load(uuid)
    if Account.usable?(user), do: {:ok, user}, else: {:error, :not_eligible}
  end

  defp eligible(_user), do: {:error, :not_eligible}

  defp available, do: if(available?(), do: :ok, else: {:error, :unavailable})

  defp number(phone) do
    case Phone.normalize(phone) do
      {:ok, number} -> {:ok, number}
      {:error, :no_country_code} -> {:error, :no_country_code}
      {:error, _} -> {:error, :invalid_number}
    end
  end

  defp allowed(number) do
    if Config.mode() == :allowlist and number not in Config.allowlist(),
      do: {:error, :not_allowed},
      else: :ok
  end

  # ── the secret and the hash ───────────────────────────────────────────

  # The application's `secret_key_base`: `config :phoenix_kit, :secret_key_base`,
  # else the parent endpoint's. Short or missing: none (R27).
  defp secret do
    usable(PhoenixKit.Config.get(:secret_key_base, nil)) || from_parent_endpoint()
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp from_parent_endpoint do
    case PhoenixKit.Config.get_parent_endpoint() do
      {:ok, endpoint} -> usable(endpoint_secret(endpoint))
      _ -> nil
    end
  end

  defp endpoint_secret(endpoint) do
    if Code.ensure_loaded?(endpoint) and function_exported?(endpoint, :config, 1),
      do: endpoint.config(:secret_key_base)
  rescue
    _ -> nil
  end

  defp usable(secret) when is_binary(secret) and byte_size(secret) >= 32, do: secret
  defp usable(_other), do: nil

  @doc false
  @spec code_hash(String.t(), String.t(), String.t()) :: String.t()
  def code_hash(user_uuid, number, code) do
    key = :crypto.mac(:hmac, :sha256, secret() || raise("no secret"), "phoenix_kit_sms:code:v1")

    :hmac
    |> :crypto.mac(:sha256, key, Enum.join([user_uuid, number, code], "|"))
    |> Base.url_encode64(padding: false)
  end

  defp new_code do
    :crypto.strong_rand_bytes(8)
    |> :binary.decode_unsigned()
    |> rem(1_000_000)
    |> Integer.to_string()
    |> String.pad_leading(6, "0")
  end

  # ── asking ────────────────────────────────────────────────────────────

  defp send_code(user, number, code) do
    text = confirmation_text(code)

    opts = [
      source: "verification",
      mask: code,
      user_uuid: user.uuid,
      guard: fn -> budget(user.uuid, number) end
    ]

    case PhoenixKitSms.send(number, text, opts) do
      {:ok, %Message{} = row} -> sent(row, user, number, code)
      {:error, :budget} -> {:error, :budget}
      {:error, :disabled} -> {:error, :unavailable}
      {:error, _other} -> {:error, :send_failed}
    end
  end

  # In the language of the process (the person's own, set by the page that asked
  # for the code), reduced to its base language: a dialect would read as English.
  defp confirmation_text(code) do
    locale = PhoenixKitSms.Gettext |> Gettext.get_locale() |> Locale.base()

    Gettext.with_locale(PhoenixKitSms.Gettext, locale, fn ->
      gettext("Your confirmation code: %{code}", code: code)
    end)
  end

  # What the row says about the message: only one that went out counts, or the
  # test mode's `logged` row, whose code the page shows.
  defp sent(%Message{status: status}, user, number, code) when status in ~w(sent delivered),
    do: remember(user, number, code, "sms", {:ok, :sent})

  defp sent(%Message{status: "logged"}, user, number, code) do
    if Config.mode() == :log_only,
      do: remember(user, number, code, "log_only", {:ok, {:shown, code}}),
      else: {:error, :send_failed}
  end

  defp sent(%Message{status: "blocked", error_code: "not_allowed"}, _user, _number, _code),
    do: {:error, :not_allowed}

  defp sent(%Message{}, _user, _number, _code), do: {:error, :send_failed}

  # The pending code, hashed, in the person's channel config. A different number
  # than the confirmed one drops the confirmation (the old number stops
  # receiving at once); the same number keeps it until the new code is entered.
  defp remember(user, number, code, via, answer) do
    hash = code_hash(user.uuid, number, code)
    expires = DateTime.utc_now() |> DateTime.add(@code_ttl, :second) |> DateTime.to_iso8601()

    result =
      ChannelConfig.update(user, Account.channel_key(), fn config ->
        config
        |> unconfirm_other(number)
        |> Map.merge(%{
          "phone_pending" => number,
          "code_hash" => hash,
          "code_expires_at" => expires,
          "code_attempts" => 0,
          "code_via" => via
        })
      end)

    case result do
      {:ok, _user} -> answer
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp unconfirm_other(config, number) do
    if config["phone"] == number, do: config, else: Map.drop(config, @confirmed_keys)
  end

  # ── the budget ────────────────────────────────────────────────────────

  # Run by the row's own transaction, before the row is written. One lock for
  # all verification messages (they are rare and the check is short), so the
  # counts below cannot be raced.
  defp budget(user_uuid, number) do
    repo = RepoHelper.repo()
    repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["pk_sms_verify"])
    now = DateTime.utc_now()
    hour = DateTime.add(now, -@hour, :second)
    day = DateTime.add(now, -@day, :second)

    cond do
      count(repo, user_uuid: user_uuid, since: hour) >= @per_hour -> {:error, :budget}
      count(repo, to: number, since: hour) >= @per_hour -> {:error, :budget}
      count(repo, user_uuid: user_uuid, since: day) >= @per_user_day -> {:error, :budget}
      count(repo, since: day) >= @per_site_day -> {:error, :budget}
      true -> :ok
    end
  end

  defp count(repo, opts) do
    query =
      from(m in Message,
        where: m.source == "verification",
        where: m.inserted_at > ^opts[:since]
      )

    query =
      if opts[:user_uuid],
        do: own_attempts(query, opts[:user_uuid]),
        else: from(m in query, where: m.status not in @not_counted)

    query = if opts[:to], do: from(m in query, where: m.to == ^opts[:to]), else: query

    repo.aggregate(query, :count)
  end

  defp own_attempts(query, user_uuid) do
    from(m in query,
      where: m.user_uuid == ^user_uuid,
      where: m.status not in @not_counted or m.error_code == "limit_global"
    )
  end

  # ── checking ──────────────────────────────────────────────────────────

  defp check(user, code) do
    mark = make_ref()

    result =
      ChannelConfig.update(user, Account.channel_key(), fn config ->
        {verdict, config} = judge(config, user.uuid, code)
        Process.put(mark, verdict)
        config
      end)

    verdict = Process.delete(mark)

    case {result, verdict} do
      {{:ok, _user}, :ok} -> :ok
      {{:ok, _user}, {:error, _reason} = error} -> error
      _failed -> {:error, :unavailable}
    end
  end

  # `{verdict, config'}` for the config as it stands under the row's lock.
  defp judge(config, user_uuid, code) do
    pending = config["phone_pending"]
    hash = config["code_hash"]

    cond do
      # A code with no recorded way of sending is not one this module wrote:
      # fail closed, ask for a new one.
      not (is_binary(pending) and is_binary(hash) and config["code_via"] in @ways) ->
        {{:error, :none}, config}

      expired?(config) ->
        {{:error, :expired}, Map.drop(config, @pending_keys)}

      attempts(config) >= @max_attempts ->
        {{:error, :too_many}, config}

      true ->
        config = Map.put(config, "code_attempts", attempts(config) + 1)
        compare(config, user_uuid, pending, hash, code)
    end
  end

  defp compare(config, user_uuid, pending, hash, code) do
    cond do
      not matches?(user_uuid, pending, hash, code) -> {{:error, :wrong}, config}
      not allowed?(pending) -> {{:error, :not_allowed}, config}
      true -> {:ok, confirmed(config, pending)}
    end
  end

  defp matches?(user_uuid, pending, hash, code) do
    case clean_code(code) do
      nil -> false
      code -> Plug.Crypto.secure_compare(code_hash(user_uuid, pending, code), hash)
    end
  end

  defp clean_code(code) when is_binary(code) do
    code = String.trim(code)
    if code =~ ~r/\A\d{6}\z/, do: code
  end

  defp clean_code(_code), do: nil

  defp allowed?(number), do: Config.mode() != :allowlist or number in Config.allowlist()

  defp attempts(%{"code_attempts" => n}) when is_integer(n), do: n
  defp attempts(_config), do: 0

  defp expired?(%{"code_expires_at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, expires, _offset} -> DateTime.compare(DateTime.utc_now(), expires) != :lt
      _ -> true
    end
  end

  defp expired?(_config), do: true

  # The number is confirmed; the channel is on again (a person who confirms after
  # the module switched it off wants it back); no notification type is touched.
  defp confirmed(config, number) do
    via = config["code_via"]

    config
    |> Map.drop(@pending_keys ++ @state_keys)
    |> Map.merge(%{
      "phone" => number,
      "phone_verified_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "phone_verified_via" => via,
      "enabled" => true
    })
  end

  defp forget(config) when map_size(config) == 0, do: config

  defp forget(config) do
    config
    |> Map.drop(@confirmed_keys ++ @pending_keys ++ @state_keys)
    |> Map.put("enabled", false)
  end
end
