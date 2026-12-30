defmodule PhoenixKitSms.Account do
  @moduledoc """
  What the module knows about a person's SMS channel, read from their
  notification channel config (`custom_fields["notification_channel:sms"]`,
  `PhoenixKit.Notifications.ChannelConfig`). The one place that decides whether
  a person can be sent an SMS **now** — the channel's `configured?/2`, its
  `deliver/2` and the release of held messages all ask here, at run time, so a
  mode switched to `live`, a number removed or an account closed since the
  message was held is seen at once (R7, R13, R24).

  The keys of the config this module writes (and nobody else, R22):

    * `"phone"`, `"phone_verified_at"`, `"phone_verified_via"` — the confirmed
      number, when, and how: `"sms"` (a real message carried the code) or
      `"log_only"` (the code was shown on the page in test mode);
    * `"phone_pending"`, `"code_hash"`, `"code_expires_at"`, `"code_attempts"` —
      a number waiting for its code.

  `"enabled"`, `"types"`, `"status"` and `"disabled_reason"` are core's reserved
  keys; the module writes `enabled`, `status` and `disabled_reason` only when
  the provider reports the number unusable (R14) or the person removes it.
  """

  alias PhoenixKit.Notifications.ChannelConfig
  alias PhoenixKit.Users.Auth
  alias PhoenixKitSms.Config

  @channel "sms"

  @number_failure_reason "The provider reports that this number cannot receive messages"

  @doc "The channel key, `\"sms\"`."
  @spec channel_key() :: String.t()
  def channel_key, do: @channel

  @doc "The reason stored when a number-level failure switches the channel off."
  @spec number_failure_reason() :: String.t()
  def number_failure_reason, do: @number_failure_reason

  @doc "The person's SMS channel config (`%{}` when unset)."
  @spec config(map()) :: map()
  def config(user), do: ChannelConfig.for_channel(user, @channel)

  @doc """
  A user by uuid: `{:ok, user}`, `:missing` for one that is not there, and
  `{:error, :lookup}` when the lookup itself failed (a database failure, a value
  that is no uuid). The two are different: a person who is gone ends their
  waiting messages, a lookup that failed must only be tried again.
  """
  @spec fetch(term()) :: {:ok, map()} | :missing | {:error, :lookup}
  def fetch(user_uuid) when is_binary(user_uuid) do
    case Auth.get_user(user_uuid) do
      nil -> :missing
      user -> {:ok, user}
    end
  rescue
    _ -> {:error, :lookup}
  catch
    :exit, _ -> {:error, :lookup}
  end

  def fetch(_user_uuid), do: {:error, :lookup}

  @doc "A user by uuid, `nil` when unknown or when the lookup fails."
  @spec load(term()) :: map() | nil
  def load(user_uuid) do
    case fetch(user_uuid) do
      {:ok, user} -> user
      _ -> nil
    end
  end

  @doc """
  Whether the account may use the channel: active, not a managed organization
  and not a service (`api_only`) account (the rule push uses).
  """
  @spec usable?(map() | nil) :: boolean()
  def usable?(%{is_active: true} = user),
    do: Map.get(user, :managed_by_members) != true and Map.get(user, :api_only) != true

  def usable?(_user), do: false

  @doc """
  The person's current confirmed number in `config`, `{:ok, "+372…"}`, or
  `:none`. A number confirmed by SMS always counts; one confirmed in test mode
  (`"log_only"`) counts only while the mode is still `log_only` (R24), so a
  full dry run works on a stand and nothing reaches a number a real message did
  not prove once the mode changes.
  """
  @spec confirmed_number(map()) :: {:ok, String.t()} | :none
  def confirmed_number(%{
        "phone" => phone,
        "phone_verified_at" => at,
        "phone_verified_via" => via
      })
      when is_binary(phone) and phone != "" and is_binary(at) and at != "" do
    if via == "sms" or (via == "log_only" and Config.mode() == :log_only),
      do: {:ok, phone},
      else: :none
  end

  def confirmed_number(_config), do: :none

  @doc """
  The number to send to for `user`, or `:none`: the module is on, the account
  usable, a number confirmed. The channel's own on/off switch and the type's
  are separate (`routed?/2`).
  """
  @spec number_for(map() | nil) :: {:ok, String.t()} | :none
  def number_for(user) do
    if PhoenixKitSms.enabled?() and usable?(user), do: confirmed_number(config(user)), else: :none
  end

  @doc """
  Whether a person can be sent a notification now, by their channel `config`:
  `{:ok, number}`; `:not_ready` (no confirmed number, the module off, no
  connection chosen, the account gone or not usable); or `{:error, :settings |
  :lookup}` when that could not be found out. The last is not "not set up": a
  caller must not drop the message on it.
  """
  @spec readiness(term(), term()) ::
          {:ok, String.t()} | :not_ready | {:error, :settings | :lookup}
  def readiness(user_uuid, %{"phone" => _, "phone_verified_at" => at} = config)
      when is_binary(user_uuid) and is_binary(at) do
    with :ok <- readable_settings(),
         {:ok, number} <- confirmed_number(config),
         true <- PhoenixKitSms.enabled?() and Config.integration_uuid() != nil,
         {:ok, user} <- fetch(user_uuid),
         true <- usable?(user) do
      {:ok, number}
    else
      {:error, reason} -> {:error, reason}
      _not_ready -> :not_ready
    end
  end

  def readiness(_user_uuid, _config), do: :not_ready

  defp readable_settings, do: if(Config.readable?(), do: :ok, else: {:error, :settings})

  @doc """
  Whether the channel is switched on for the type in `config` (core's two
  switches): what the person chose, else what the type does on this channel by
  default (`channel_defaults`, on a core that has them). A notification with no
  type (core delivers those at once, on the channel's switch alone) is only
  stopped by the channel's own switch.
  """
  @spec routed?(map(), String.t() | nil) :: boolean()
  def routed?(config, nil), do: ChannelConfig.enabled?(config)

  def routed?(config, type_key) do
    ChannelConfig.enabled?(config) and is_binary(type_key) and type_on?(config, type_key)
  end

  # `type_enabled?/3` knows the type's default for the channel. A core without
  # it (3.14.1 and older) has no such defaults, so the stored choice is all.
  defp type_on?(config, type_key) do
    if Code.ensure_loaded?(ChannelConfig) and function_exported?(ChannelConfig, :type_enabled?, 3) do
      # A plain call would be a compile warning on a core without the function.
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(ChannelConfig, :type_enabled?, [config, type_key, @channel])
    else
      ChannelConfig.type_enabled?(config, type_key)
    end
  end

  @doc "Rechecks routing for a stored notification. A summary follows the channel switch."
  @spec message_routed?(map(), PhoenixKitSms.Schemas.Message.t()) :: boolean()
  def message_routed?(config, %{summary_count: count}) when is_integer(count),
    do: routed?(config, nil)

  def message_routed?(config, %{type_key: type_key}), do: routed?(config, type_key)
end
