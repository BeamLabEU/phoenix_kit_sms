defmodule PhoenixKitSms.LiveCase do
  @moduledoc """
  Test case for the admin pages: the SMS send path (`PhoenixKitSms.SmsCase`),
  the test endpoint and `Phoenix.LiveViewTest`. Tagged `:integration`.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      use PhoenixKitSms.SmsCase

      @endpoint PhoenixKitSms.Test.Endpoint

      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import PhoenixKitSms.Fixtures
      import PhoenixKitSms.LiveCase
    end
  end

  setup do
    {:ok, conn: Phoenix.ConnTest.build_conn() |> Plug.Test.init_test_session(%{})}
  end

  @doc "Signs `user` in with a real browser session."
  def log_in(conn, user) do
    Plug.Test.init_test_session(conn, %{
      "user_token" => PhoenixKitSms.Fixtures.session_token(user)
    })
  end
end
