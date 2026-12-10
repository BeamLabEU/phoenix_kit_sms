defmodule PhoenixKitSms.Test.LoggingLive do
  @moduledoc """
  A LiveView with the default logging: LiveView writes every event it gets,
  parameters included, at debug level. Used as the positive control of the
  profile page's log test (the page must not do the same).
  """

  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <form id="logging-form" phx-submit="send_code">
      <input name="phone[number]" value="" />
    </form>
    """
  end
end
