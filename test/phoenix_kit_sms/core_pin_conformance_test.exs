defmodule PhoenixKitSms.CorePinConformanceTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Guards the `:phoenix_kit` requirement against being narrowed to a single
  core MINOR.

  The trap is the three-segment form: `~> 3.10.0` expands to
  `>= 3.10.0 and < 3.11.0`, so no 3.11 or later core satisfies it. The
  breakage lands on consumers, not here: a host on a newer core minor gets an
  unsolvable dependency set and `mix deps.get` fails, while this repo's own
  test run (which resolves the latest of everything) notices nothing.

  The floor is 3.10.0, the first core the module is built against (see the
  README); the ceiling is open through every core 3.x.
  """

  @floor "3.10.0"
  @must_admit ["3.10.0", "3.10.1", "3.11.0", "3.99.9"]
  @must_reject ["2.65.0", "3.0.0", "3.9.9", "4.0.0"]

  test "the phoenix_kit requirement admits every core 3.x at or above the floor" do
    case core_requirement() do
      :local_override ->
        # PHOENIX_KIT_PATH points the dep at a checkout (see `pk_dep/3` in
        # mix.exs): there is no requirement to check in this run.
        :ok

      requirement ->
        assert match?({:ok, _parsed}, Version.parse_requirement(requirement)),
               "`:phoenix_kit` requirement #{inspect(requirement)} is not a valid version requirement"

        for version <- @must_admit do
          assert Version.match?(version, requirement),
                 "`:phoenix_kit` requirement #{inspect(requirement)} rejects core #{version}. " <>
                   "A pin that excludes a core minor at or above the floor breaks " <>
                   "`mix deps.get` for every host on that core. Keep the ceiling open " <>
                   "(`~> 3.10` or `>= 3.10.0 and < 4.0.0`), never a three-segment `~>`."
        end

        for version <- @must_reject do
          refute Version.match?(version, requirement),
                 "`:phoenix_kit` requirement #{inspect(requirement)} admits core #{version}, " <>
                   "outside the range this module is verified against " <>
                   "(floor #{@floor}, next major excluded)."
        end
    end
  end

  defp core_requirement do
    Mix.Project.config()
    |> Keyword.fetch!(:deps)
    |> Enum.find_value(fn
      {:phoenix_kit, requirement} when is_binary(requirement) -> requirement
      {:phoenix_kit, requirement, _opts} when is_binary(requirement) -> requirement
      {:phoenix_kit, opts} when is_list(opts) -> if opts[:path], do: :local_override
      _ -> nil
    end)
    |> case do
      nil -> raise "No version requirement found for `:phoenix_kit` in mix.exs deps."
      requirement -> requirement
    end
  end
end
