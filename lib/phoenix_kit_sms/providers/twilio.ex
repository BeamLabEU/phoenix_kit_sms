defmodule PhoenixKitSms.Providers.Twilio do
  @moduledoc """
  Twilio: sending through the Messages API, reading its status callbacks and
  checking their signature. Plain `Req`, no vendor library.

  Credentials are the integration's data: `"account_sid"`, `"secret_key"` (the
  Auth Token) and `"sender"` (an E.164 number, an alphanumeric sender id, or a
  Messaging Service SID `MG…`, which is sent as `MessagingServiceSid`), and the
  optional `"trial_template"` (below).

  ## Trial accounts

  A Twilio trial account does not send a text of your own: it takes the name of
  one of its ready-made templates (`trial_templates/0`) as `Body` and refuses
  anything else with HTTP 400, code 572006. That refusal is how a trial account
  is recognised; nothing is configured or guessed beforehand. It proves the
  message was not taken, so `send/3` makes exactly one more request, identical
  but for `Body`: the connection's `"trial_template"`, or
  `sms_order_confirmation` when it holds none of the names. The answer to that
  second request is the answer of `send/3`; an accepted one (and an unknown
  outcome) carries `:trial_template`, because the recipient did not get the
  caller's text. With `verbatim: true` in the options there is no second request:
  a confirmation code replaced by a template would reach nobody. A transient
  failure of the second request is a transient failure of the message: the
  worker's next attempt makes the pair again (the caller's text, then the
  template), up to its limit, and Twilio accepts at most one of those requests.

  572005 is a recipient that was added as a verified number in Twilio without
  finishing the verification; a trial account sends to verified numbers only.

  ## What a failed request means

  A request is made once (`retry: false`; the trial template above is the one
  case of a second one): a duplicate would be a second paid message. The host
  is pinned as well (`base_url` is forced on every request, after the host's
  own `:req_options` are merged), so a host override cannot point the request —
  and with it the basic-auth credentials — at another server. Only what
  proves Twilio did not take the message is
  `:transient` — a refused connection, an unknown host, a 429, or a 503 that
  carries a Twilio error body. A timeout, a dropped connection, any other 5xx
  (a 500 or a 504 can follow a message already created), a 5xx without an
  error body or a 2xx we cannot read may have been accepted:
  `{:error, {:unknown_outcome, reason}}`, left to the status callback.

  ## Failure kinds

  Twilio says its error codes are not meant to be read by programs, so the
  split below is ours (`failure_kind/1`):

    * `:number` — the recipient cannot get this message and will not: 21211
      (invalid `To`), 21610 (the number replied STOP), 21614 (not a mobile
      number), 30005 (unknown destination handset), 30006 (landline or
      unreachable carrier). Only these switch a user's channel off.
    * `:account` — the site's own setup or account (20003 authentication,
      21606 `From` not usable, 21608 trial account / unverified number, 30002
      account suspended, 572005 and 572006 the trial account's limits): not the
      recipient's fault, no user is blamed.
    * `:retry` — 20429 (rate limit), 30003 (handset unreachable), 30008
      (unknown error). This describes the code. Only the HTTP and transport
      outcomes above can authorise another request.
    * `:unknown` — anything else: the message fails, nobody is blamed.

  ## Callback signature

  `verify_callback/4` is Twilio's request validation: HMAC-SHA1 keyed with the
  Auth Token over the callback URL followed by the POST parameters sorted by
  name, each as name and value (a repeated value once, sorted), base64 encoded
  and compared with `X-Twilio-Signature` in constant time. The URL is tried as
  given and with the default port added or removed, as Twilio's own helper
  libraries do (twilio-python `request_validator.py`, twilio-ruby
  `request_validator.rb`). A request signed with a shared key
  (`X-Twilio-Webhooks-Signature-Settings` present) is refused.
  """

  @behaviour PhoenixKitSms.Provider

  @base_url "https://api.twilio.com"
  @sid_pattern ~r/\AAC[0-9a-fA-F]{32}\z/
  @service_sid_pattern ~r/\AMG[0-9a-fA-F]{32}\z/

  @number_codes [21_211, 21_610, 21_614, 30_005, 30_006]
  @account_codes [20_003, 21_606, 21_608, 30_002, 572_005, 572_006]
  @retry_codes [20_429, 30_003, 30_008]

  # Failures that happen before a request can have reached Twilio.
  @not_sent [:econnrefused, :nxdomain, :ehostunreach, :enetunreach]

  @default_retry_ms 60_000

  # A trial account's answer to a text of the caller's own.
  @trial_refusal "572006"

  # The default first: core's select shows the first when nothing is stored.
  @trial_templates ~w(sms_order_confirmation sms_2fa sms_appointment_reminders
                      sms_delivery_updates sms_customer_support sms_marketing_promotions
                      sms_event_notifications sms_account_alerts sms_feedback_surveys
                      sms_internal_alerts)

  @impl true
  def provider_key, do: "twilio"

  @impl true
  def capability, do: :sms_send

  # ── send ──────────────────────────────────────────────────────────────

  @impl true
  def send(%{to: to, body: body}, credentials, opts) do
    with {:ok, sid, token} <- account(credentials) do
      route = sender_field(credentials["sender"]) ++ callback_field(opts[:status_callback])
      post = fn text -> post_message(sid, token, [{"To", to}, {"Body", text}] ++ route) end

      body |> post.() |> after_trial_refusal(post, credentials, opts[:verbatim])
    end
  end

  def send(_message, _credentials, _opts) do
    {:error,
     {:permanent, %{kind: :unknown, code: nil, message: "the message has no recipient or text"}}}
  end

  defp post_message(sid, token, form) do
    [
      url: "/2010-04-01/Accounts/#{sid}/Messages.json",
      auth: {:basic, "#{sid}:#{token}"},
      form: form
    ]
    |> request(:post)
    |> handle_send()
  end

  # A trial account refused the text: once more with a template, unless only the
  # exact text will do.
  defp after_trial_refusal(
         {:error, {:permanent, %{code: @trial_refusal}}} = refusal,
         post,
         credentials,
         verbatim
       ) do
    if verbatim, do: refusal, else: send_template(post, trial_template(credentials))
  end

  defp after_trial_refusal(answer, _post, _credentials, _verbatim), do: answer

  # Whatever may have been accepted says which template it was.
  defp send_template(post, template) do
    case post.(template) do
      {:ok, sent} ->
        {:ok, Map.put(sent, :trial_template, template)}

      {:error, {:unknown_outcome, reason}} ->
        {:error, {:unknown_outcome, Map.put(reason, :trial_template, template)}}

      refusal ->
        refusal
    end
  end

  defp trial_template(%{"trial_template" => name}) when name in @trial_templates, do: name
  defp trial_template(_credentials), do: hd(@trial_templates)

  @doc "The names a trial account accepts as the text, the default first."
  @spec trial_templates() :: [String.t()]
  def trial_templates, do: @trial_templates

  defp sender_field(sender) when is_binary(sender) do
    if Regex.match?(@service_sid_pattern, sender),
      do: [{"MessagingServiceSid", sender}],
      else: [{"From", sender}]
  end

  defp sender_field(_sender), do: []

  defp callback_field(url) when is_binary(url) and url != "", do: [{"StatusCallback", url}]
  defp callback_field(_url), do: []

  defp handle_send({:ok, %Req.Response{status: status, body: body}}) when status in 200..299 do
    with %{"sid" => sid} <- body, true <- nonblank?(sid) do
      {:ok,
       %{
         provider_message_id: sid,
         status: to_string(body["status"] || "queued"),
         segments: segments(body["num_segments"])
       }
       |> with_error_code(body["error_code"])}
    else
      _ -> {:error, {:unknown_outcome, %{http_status: status, message: "unreadable answer"}}}
    end
  end

  defp handle_send({:ok, %Req.Response{status: 429} = response}) do
    {:error, {:transient, failure(429, response.body)}, retry_after(response)}
  end

  # Only a 503 in Twilio's own error shape says the message was not taken. A
  # 500 or a 504 can come after the message was created on Twilio's side, so
  # sending again could send it twice: it is an unknown outcome (left to the
  # callback and the sweeper), as is any 5xx without Twilio's error body.
  defp handle_send({:ok, %Req.Response{status: 503, body: body}}) do
    if error_body?(body),
      do: {:error, {:transient, failure(503, body)}},
      else: {:error, {:unknown_outcome, %{http_status: 503, message: "no error body"}}}
  end

  defp handle_send({:ok, %Req.Response{status: status, body: body}}) when status >= 500 do
    message = if error_body?(body), do: "server error", else: "no error body"
    {:error, {:unknown_outcome, %{http_status: status, message: message}}}
  end

  defp handle_send({:ok, %Req.Response{status: status, body: body}}) when status in 400..499 do
    {:error, {:permanent, failure(status, body)}}
  end

  defp handle_send({:ok, %Req.Response{status: status}}) do
    {:error, {:unknown_outcome, %{http_status: status, message: "unexpected status"}}}
  end

  defp handle_send({:error, %Req.TransportError{reason: reason}}) when reason in @not_sent do
    {:error, {:transient, %{kind: :retry, code: nil, message: "connection failed: #{reason}"}}}
  end

  defp handle_send({:error, %Req.TransportError{reason: reason}}) do
    {:error, {:unknown_outcome, %{message: "transport error: #{inspect(reason)}"}}}
  end

  defp handle_send({:error, exception}) do
    {:error, {:unknown_outcome, %{message: "request failed: #{inspect(exception.__struct__)}"}}}
  end

  defp with_error_code(sent, code) do
    case blank_to_nil(code) do
      nil -> sent
      value -> Map.put(sent, :error_code, value)
    end
  end

  defp failure(http_status, body) do
    code = error_code(body)

    %{
      http_status: http_status,
      code: code,
      kind: kind_for(http_status, code),
      message: error_message(body)
    }
  end

  defp kind_for(status, code) do
    case failure_kind(code) do
      :unknown when status in [401, 403, 404] -> :account
      :unknown when status == 429 -> :retry
      kind -> kind
    end
  end

  # Twilio's own error document: an integer `code`, a `message`, and the
  # `status` or `more_info` it always adds. A gateway's JSON in front of Twilio
  # (just a message, or a code of its own) proves nothing about whether the
  # request was taken, so it does not count.
  defp error_body?(%{"code" => code, "message" => message} = body)
       when is_integer(code) and is_binary(message),
       do: is_integer(body["status"]) or is_binary(body["more_info"])

  defp error_body?(_body), do: false

  defp error_code(%{"code" => code}) when is_integer(code) or is_binary(code), do: to_string(code)
  defp error_code(_body), do: nil

  defp error_message(%{"message" => message}) when is_binary(message),
    do: String.slice(message, 0, 200)

  defp error_message(_body), do: nil

  # Zero means the count is still pending. Ignore counts that cannot fit the
  # integer column so writing the provider's SID can still succeed.
  defp segments(value) when value in 1..2_147_483_647, do: value

  defp segments(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> segments(n)
      _ -> nil
    end
  end

  defp segments(_value), do: nil

  defp retry_after(response) do
    with [value | _] <- Req.Response.get_header(response, "retry-after"),
         {seconds, ""} when seconds > 0 <- Integer.parse(String.trim(value)) do
      min(seconds * 1000, 300_000)
    else
      _ -> @default_retry_ms
    end
  end

  # ── statuses and failure kinds ────────────────────────────────────────

  @doc """
  Twilio's status as the module's: `"delivered"`, `"undelivered"`, `"failed"`,
  or `"sent"` for everything Twilio still holds or has handed to the carrier
  (`accepted`, `scheduled`, `queued`, `sending`, `sent`). An unknown word is
  `"sent"` too: it must not move a row anywhere that matters. The module's own
  `queued` and `sending` are never produced here.
  """
  @spec normalize_status(String.t()) :: String.t()
  def normalize_status("delivered"), do: "delivered"
  def normalize_status("read"), do: "delivered"
  def normalize_status("undelivered"), do: "undelivered"
  def normalize_status("failed"), do: "failed"
  def normalize_status("canceled"), do: "failed"
  def normalize_status(_status), do: "sent"

  @doc "Which kind of failure an error code is (see the module doc)."
  @spec failure_kind(term()) :: :number | :account | :retry | :unknown
  def failure_kind(code) do
    case to_code(code) do
      c when c in @number_codes -> :number
      c when c in @account_codes -> :account
      c when c in @retry_codes -> :retry
      _ -> :unknown
    end
  end

  defp to_code(code) when is_integer(code), do: code

  defp to_code(code) when is_binary(code) do
    case Integer.parse(code) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp to_code(_code), do: nil

  # ── callbacks ─────────────────────────────────────────────────────────

  @impl true
  def parse_callback(%{} = params) do
    sid = params["MessageSid"] || params["SmsSid"]
    status = params["MessageStatus"] || params["SmsStatus"]

    if nonblank?(sid) and nonblank?(status) do
      {:ok,
       %{
         provider_message_id: sid,
         status: normalize_status(status),
         provider_status: status,
         error_code: blank_to_nil(params["ErrorCode"])
       }}
    else
      :ignore
    end
  end

  def parse_callback(_params), do: :ignore

  defp nonblank?(value), do: is_binary(value) and String.trim(value) != ""

  defp blank_to_nil(value) when is_binary(value) and value != "", do: value
  defp blank_to_nil(value) when is_integer(value), do: Integer.to_string(value)
  defp blank_to_nil(_value), do: nil

  @impl true
  def verify_callback(url, params, headers, credentials)
      when is_binary(url) and is_map(params) do
    with token when is_binary(token) and token != "" <- credentials["secret_key"],
         nil <- header(headers, "x-twilio-webhooks-signature-settings"),
         signature when is_binary(signature) and signature != "" <-
           header(headers, "x-twilio-signature"),
         {:ok, pairs} <- signed_pairs(params) do
      url
      |> url_variants()
      |> Enum.map(&sign(&1 <> pairs, token))
      |> Enum.any?(&equal?(&1, signature))
      |> if(do: :ok, else: :error)
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def verify_callback(_url, _params, _headers, _credentials), do: :error

  defp header(headers, name) when is_map(headers), do: headers |> Map.to_list() |> header(name)

  defp header(headers, name) when is_list(headers) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) and is_binary(value) ->
        if String.downcase(key) == name, do: value

      _ ->
        nil
    end)
  end

  defp header(_headers, _name), do: nil

  # name+value for every parameter: names sorted, a repeated value once, sorted.
  defp signed_pairs(params) do
    params
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, []}, fn
      {name, value}, {:ok, acc} when is_binary(name) ->
        case values(value) do
          {:ok, list} -> {:cont, {:ok, [Enum.map(list, &(name <> &1)) | acc]}}
          :error -> {:halt, :error}
        end

      _other, _acc ->
        {:halt, :error}
    end)
    |> case do
      {:ok, acc} -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
      :error -> :error
    end
  end

  defp values(value) when is_binary(value), do: {:ok, [value]}

  defp values(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: {:ok, list |> Enum.uniq() |> Enum.sort()}, else: :error
  end

  defp values(_value), do: :error

  defp url_variants(url) do
    case Regex.run(~r{\A(https?)://([^/?#]*)(.*)\z}s, url) do
      [_, scheme, authority, rest] ->
        {host, port} = split_port(authority)
        default = if scheme == "https", do: "443", else: "80"
        bare = "#{scheme}://#{host}#{rest}"

        Enum.uniq([url, bare, "#{scheme}://#{host}:#{port || default}#{rest}"])

      _ ->
        [url]
    end
  end

  defp split_port(authority) do
    case Regex.run(~r/\A(.*):(\d+)\z/, authority) do
      [_, host, port] -> {host, port}
      _ -> {authority, nil}
    end
  end

  defp sign(data, token), do: :hmac |> :crypto.mac(:sha, token, data) |> Base.encode64()

  defp equal?(a, b) when byte_size(a) == byte_size(b), do: :crypto.hash_equals(a, b)
  defp equal?(_a, _b), do: false

  # ── HTTP ──────────────────────────────────────────────────────────────

  @doc false
  # The request the validator shares: one attempt, short timeouts, the options
  # a test stubs the endpoint with.
  @spec request(keyword(), :get | :post, pos_integer()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def request(options, method, receive_timeout \\ 15_000) do
    [
      base_url: @base_url,
      method: method,
      receive_timeout: receive_timeout,
      connect_options: [timeout: 5_000]
    ]
    |> Keyword.merge(Application.get_env(:phoenix_kit_sms, :req_options, []))
    |> Req.new()
    # Neither a host override nor a redirect may replay the paid request, and
    # the credentials only ever go to Twilio's own host: the endpoint is pinned
    # per request, after the host's options are merged.
    |> Req.request(Keyword.merge(options, base_url: @base_url, retry: false, redirect: false))
  end

  @doc false
  @spec account(map()) :: {:ok, String.t(), String.t()} | {:error, {:permanent, map()}}
  def account(credentials) do
    sid = credentials["account_sid"]
    token = credentials["secret_key"]

    if is_binary(sid) and Regex.match?(@sid_pattern, sid) and is_binary(token) and token != "" do
      {:ok, sid, token}
    else
      {:error,
       {:permanent,
        %{
          kind: :account,
          code: nil,
          message: "the Twilio credentials are incomplete or malformed"
        }}}
    end
  end
end
