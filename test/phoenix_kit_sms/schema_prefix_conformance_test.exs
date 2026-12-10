defmodule PhoenixKitSms.SchemaPrefixConformanceTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Guards the runtime half of named-schema (`--prefix`) support: every
  table-backed schema must `use PhoenixKit.SchemaPrefix` so its queries target
  the schema core's migrations installed into. A schema missing it silently
  falls back to `search_path` resolution — invisible on public installs, broken
  on prefixed ones. (The migration half is `PhoenixKitSms.Migrations`, which
  qualifies every statement with the validated prefix.)
  """

  test "every table-backed schema uses PhoenixKit.SchemaPrefix" do
    schemas =
      Path.wildcard("lib/**/*.ex")
      |> Enum.filter(&String.contains?(File.read!(&1), ~s[schema "phoenix_kit]))

    assert schemas != [], "no table-backed schema found: has lib/ moved?"

    offenders =
      Enum.reject(schemas, &String.contains?(File.read!(&1), "use PhoenixKit.SchemaPrefix"))

    assert offenders == [],
           "table-backed schemas missing `use PhoenixKit.SchemaPrefix` " <>
             "(add it right after `use Ecto.Schema`): #{inspect(offenders)}"
  end
end
