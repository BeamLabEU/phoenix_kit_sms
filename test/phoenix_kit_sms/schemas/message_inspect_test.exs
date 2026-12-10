defmodule PhoenixKitSms.Schemas.MessageInspectTest do
  use PhoenixKitSms.SmsCase

  test "inspecting a row shows neither the number nor the text nor the error text" do
    row =
      insert_message!(%{
        to: "+37255551234",
        body: "Your order 77 is ready",
        status: "failed",
        error_message: "could not reach +37255551234"
      })

    text = inspect(row)
    refute text =~ "37255551234"
    refute text =~ "order 77"
    refute text =~ "could not reach"
    # what is safe to see is still there
    assert text =~ "failed"
  end

  test "inspecting a changeset (an {:error, changeset} a host may log) shows neither" do
    changeset =
      PhoenixKitSms.Schemas.Message.create_changeset(%{
        to: "+37255551234",
        body: "Your order 77 is ready",
        error_message: "could not reach +37255551234",
        status: "not a status"
      })

    text = inspect(changeset)
    refute text =~ "37255551234"
    refute text =~ "order 77"
    refute text =~ "could not reach"
  end
end
