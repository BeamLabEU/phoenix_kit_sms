defmodule PhoenixKitSms.Gate do
  @moduledoc """
  The one function that decides a message's fate (R1). It runs twice: when the
  row is written (`PhoenixKitSms.send/3`) and again in the send step right
  before the provider is called, so a retry, a snooze or a stalled queue can
  never send in a way the settings no longer allow. The mode that counts is
  the mode **at that moment**.

  Order of checks (the module's own switch is the caller's: a disabled module
  never gets here):

    1. mode — `log_only` is `:logged`; `allowlist` and a number off the list is
       `{:blocked, "not_allowed"}`; `live` goes on;
    2. window — only for a row that obeys it (`PhoenixKitSms.Messages.respect_window?/1`)
       and is not a verification message: closed is `{:held, next_opening}`; a
       window that cannot be evaluated (no time zone, no usable days) fails
       closed, `{:held, nil}`, never "send";
    3. `:send`.

  The caps (per number, global) are not here: they are counted under a lock,
  in the transaction that marks the row `sending` (`PhoenixKitSms.Limits`).

  `decide/2` takes a `PhoenixKitSms.Schemas.Message` or the attributes of one
  about to be written (`:to`, `:source`, and `:tags` or `:respect_window`).
  """

  alias PhoenixKitSms.{Config, Messages, Window}

  @type decision ::
          :send
          | :logged
          | {:blocked, String.t()}
          | {:held, DateTime.t() | nil}

  @doc "The decision for `message` at `now` (UTC)."
  @spec decide(map(), DateTime.t()) :: decision()
  def decide(message, now \\ DateTime.utc_now()) do
    with :ok <- check_mode(message) do
      check_window(message, now)
    end
  end

  defp check_mode(message) do
    case Config.mode() do
      :log_only ->
        :logged

      :allowlist ->
        if Map.get(message, :to) in Config.allowlist(), do: :ok, else: {:blocked, "not_allowed"}

      :live ->
        :ok
    end
  end

  defp check_window(message, now) do
    if Messages.respect_window?(message) and Map.get(message, :source) != "verification" do
      window = Config.window()

      case Window.state(window, now) do
        :open -> :send
        :closed -> held(window, now)
        {:invalid, _reason} -> {:held, nil}
      end
    else
      :send
    end
  end

  defp held(window, now) do
    case Window.next_opening(window, now) do
      {:ok, at} -> {:held, %{at | microsecond: {elem(at.microsecond, 0), 6}}}
      {:invalid, _reason} -> {:held, nil}
    end
  end
end
