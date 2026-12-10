defmodule PhoenixKitSms.NotificationChannel do
  @moduledoc """
  SMS as a notification channel (`PhoenixKit.Notifications.Channel`), next to
  e-mail, browser push and Telegram. Registered through
  `PhoenixKitSms.notification_channels/0`.

  A person gets a notification by SMS when the module is on, a sending
  connection is chosen, their account is usable and they confirmed a number
  (`PhoenixKitSms.Verification`) **and** ticked the notification's type for
  "SMS" in the settings matrix — confirming a number switches no type on (R12).

  `deliver/2` does not talk to the provider: it hands the text to
  `PhoenixKitSms.send/3` (`source: "notification"`, `respect_window: true`),
  which writes a log row and either queues it, holds it until the working
  window opens (a release job sends it later, several as one summary) or
  stops it by the mode and limits. A failure at the provider is handled by the
  send worker, never by blocking the notifications queue.

  ## The text

  The operator's wording for the type and language
  (`PhoenixKit.Notifications.Messages.for_message/3`, Settings → Notifications →
  Messages) when the running core has editable wording for channels like this,
  else the default `{{title}}: {{text}} {{url}}`. Rendered as one clean line
  (`PhoenixKitSms.Text.render/2`) and cut to the module's limit with the link
  kept whole (`PhoenixKitSms.Text.fit/2`, R16, R29).

  ## Calls from core

  Nothing here raises: `label/0`, `icon/0`, `connect_path/0` and the message
  callbacks answer a fallback (`nil`, a fixed text) when something fails, and
  `deliver/2` answers `{:error, {:transient, _}}`. `configured?/2` answers
  `true`, with a warning, when it cannot find out: core drops the notification
  of a channel that answers `false`, while `deliver/2` checks the same things
  again and has its failures retried. The four `message_*` callbacks exist only
  on a core that knows them; this module is written without `@impl` so it
  compiles without a warning on both.
  """

  @behaviour PhoenixKit.Notifications.Channel

  use Gettext, backend: PhoenixKitSms.Gettext

  alias PhoenixKit.Notifications.Messages, as: OperatorMessages
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitSms.{Account, Text}

  require Logger

  @default "{{title}}: {{text}} {{url}}"
  @limit 480

  def key, do: "sms"

  def label, do: safely(fn -> gettext("SMS") end, "SMS")

  def icon, do: "hero-device-phone-mobile"

  def configured?(user_uuid, config) do
    case Account.readiness(user_uuid, config) do
      {:ok, _number} -> true
      :not_ready -> false
      {:error, reason} -> not_known(reason)
    end
  rescue
    exception -> not_known(exception.__struct__)
  catch
    kind, _reason -> not_known(kind)
  end

  defp not_known(class) do
    Logger.warning("[PhoenixKitSms] checking the SMS channel failed (#{inspect(class)})")
    true
  end

  def connect_path do
    safely(
      fn -> if PhoenixKitSms.enabled?(), do: Routes.path("/profile/settings/sms") end,
      nil
    )
  end

  # ── delivery ──────────────────────────────────────────────────────────

  def deliver(%{visible: false}, _config), do: :ok

  def deliver(envelope, config) do
    do_deliver(envelope, config)
  rescue
    exception ->
      Logger.error(
        "[PhoenixKitSms] delivering a notification failed (#{inspect(exception.__struct__)})"
      )

      {:error, {:transient, :exception}}
  catch
    kind, _reason ->
      Logger.error("[PhoenixKitSms] delivering a notification failed (#{inspect(kind)})")
      {:error, {:transient, kind}}
  end

  # Everything `configured?/2` looks at is looked at again: it answers `true`
  # when it cannot find out, and time passes between the two.
  defp do_deliver(envelope, config) do
    case Account.readiness(envelope.recipient_uuid, config) do
      {:ok, number} -> send_text(envelope, number)
      :not_ready -> :ok
      {:error, reason} -> {:error, {:transient, reason}}
    end
  end

  defp send_text(envelope, number) do
    text = text(envelope)

    opts =
      [
        source: "notification",
        respect_window: true,
        user_uuid: envelope.recipient_uuid,
        type_key: envelope[:type_key],
        notification_uuid: envelope[:notification_uuid]
      ] ++ dedup(envelope)

    case PhoenixKitSms.send(number, text, opts) do
      {:ok, _row} ->
        :ok

      # Nothing to say, or the module went off meanwhile: nothing to retry.
      {:error, reason} when reason in [:empty_body, :invalid_body, :disabled] ->
        :ok

      # What retrying cannot change (a stored number that is no number): one
      # line, not five retries that end in a silent discard.
      {:error, reason} when reason in [:invalid_number, :invalid_tags, :invalid_mask] ->
        Logger.warning("[PhoenixKitSms] a notification cannot be sent (#{reason})")
        :ok

      {:error, reason} ->
        {:error, {:transient, error_class(reason)}}
    end
  end

  # One row per source and recipient (R3). Without a source id (a core that does
  # not give one) a guess would swallow two legitimate identical messages, so
  # there is no key (R26).
  defp dedup(%{source_uuid: source, recipient_uuid: recipient})
       when is_binary(source) and source != "" and is_binary(recipient),
       do: [dedup_key: "n:" <> source <> ":" <> recipient]

  defp dedup(_envelope), do: []

  defp text(envelope) do
    template = template(envelope)
    url = envelope[:url]

    template
    |> Text.render(vars(envelope))
    |> Text.fit(if(is_binary(url) and url != "", do: url))
  end

  defp vars(envelope) do
    %{"title" => envelope[:title], "text" => envelope[:text], "url" => envelope[:url]}
  end

  # The operator's wording for this type and language, else the default.
  defp template(envelope) do
    case wording(envelope) do
      %{"text" => text} when is_binary(text) and text != "" -> text
      _ -> @default
    end
  end

  defp wording(envelope) do
    if editable_wording?() do
      locale = envelope[:content_locale] || envelope[:locale]
      OperatorMessages.for_message(envelope[:type_key], key(), locale)
    else
      %{}
    end
  end

  # A core that has the channel's own wording on its Messages page (and gives
  # a notification's source id) — the one that has `Channels.shown/0`.
  defp editable_wording?, do: PhoenixKitSms.Health.core_dedup?()

  defp error_class(%Ecto.Changeset{}), do: :invalid_row
  defp error_class(reason) when is_atom(reason), do: reason

  # ── what the operator may write (core's Messages page) ────────────────

  def message_spec do
    safely(
      fn -> %{parts: ["text"], variables: ~w(title text url), limits: %{"text" => @limit}} end,
      nil
    )
  end

  def message_defaults(_locale), do: %{"text" => @default}

  def message_preview(parts, sample, _locale) do
    safely(
      fn ->
        template = parts |> part() |> Kernel.||(@default)
        url = sample[:url]

        template
        |> Text.render(%{
          "title" => sample[:title],
          "text" => sample[:text],
          "url" => url
        })
        |> Text.fit(if(is_binary(url) and url != "", do: url))
      end,
      nil
    )
  end

  # `locale` is the language being edited. The note is interface text, so it is
  # in the operator's own locale (the process's), not in that language.
  def message_note(parts, _locale) do
    safely(fn -> parts |> part() |> Kernel.||(@default) |> Text.note() end, nil)
  end

  defp part(%{"text" => text}) when is_binary(text) and text != "", do: text
  defp part(_parts), do: nil

  defp safely(fun, fallback) do
    fun.()
  rescue
    _ -> fallback
  catch
    :exit, _ -> fallback
  end
end
