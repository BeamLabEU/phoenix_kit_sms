defmodule PhoenixKitSms.Test.SchemaMigration do
  @moduledoc """
  Test-boot wrapper around the module-owned migration chain — the shape of the
  migration file `mix phoenix_kit.update` generates in a host app.
  """

  use Ecto.Migration

  alias PhoenixKitSms.Migrations

  def up, do: Migrations.up(prefix: "public")
  def down, do: Migrations.down(prefix: "public")
end
