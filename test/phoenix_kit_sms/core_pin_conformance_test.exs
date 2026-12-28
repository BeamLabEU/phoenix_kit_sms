defmodule PhoenixKitSms.CorePinConformanceTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Guards the `:phoenix_kit` requirement against being narrowed to a single
  core MINOR, and `mix.lock` against drifting off the floor.

  The trap is the three-segment form: `~> 3.14.1` expands to
  `>= 3.14.1 and < 3.15.0`, so no 3.15 or later core satisfies it. The
  breakage lands on consumers, not here: a host on a newer core minor gets an
  unsolvable dependency set and `mix deps.get` fails, while this repo's own
  test run notices nothing.

  The requirement is `>= 3.14.1 and < 4.0.0`: the floor is the first core the
  module is built against, the ceiling open through every core 3.x.
  """

  alias Mix.Dep.Lock

  @floor "3.14.1"
  @must_admit ["3.14.1", "3.14.2", "3.15.0", "3.99.9"]
  @must_reject ["2.65.0", "3.0.0", "3.12.0", "3.12.9", "3.13.0", "3.13.9", "3.14.0", "4.0.0"]

  test "the phoenix_kit requirement admits every core 3.x at or above the floor" do
    requirement = core_requirement()

    assert match?({:ok, _parsed}, Version.parse_requirement(requirement)),
           "`:phoenix_kit` requirement #{inspect(requirement)} is not a valid version requirement"

    for version <- @must_admit do
      assert Version.match?(version, requirement),
             "`:phoenix_kit` requirement #{inspect(requirement)} rejects core #{version}. " <>
               "A pin that excludes a core minor at or above the floor breaks " <>
               "`mix deps.get` for every host on that core. Keep the floor patch-precise " <>
               "and the ceiling open (`>= #{@floor} and < 4.0.0`), never a three-segment `~>`."
    end

    for version <- @must_reject do
      refute Version.match?(version, requirement),
             "`:phoenix_kit` requirement #{inspect(requirement)} admits core #{version}, " <>
               "outside the range this module is verified against " <>
               "(floor #{@floor}, next major excluded)."
    end
  end

  # "The core floor is what the code may use" holds only while the suite runs on
  # the floor. A plain `mix deps.update --all` silently resolves the newest core,
  # after which a call into a newer core API passes here and crashes a host that
  # runs the floor. Skipped under PHOENIX_KIT_PATH, which is unreleased core.
  test "mix.lock resolves the core floor, so the suite proves the code against it" do
    if System.get_env("PHOENIX_KIT_PATH") do
      :ok
    else
      [_match, floor] = Regex.run(~r/>=\s*(\d+\.\d+\.\d+)/, committed_requirement())
      locked = Lock.read() |> Map.fetch!(:phoenix_kit) |> elem(2)

      assert locked == floor, """
      mix.lock resolves phoenix_kit #{locked}, not the floor #{floor}.

      Re-pin it with `PHOENIX_KIT_FLOOR=1 mix deps.get` (and update other deps
      with `PHOENIX_KIT_FLOOR=1 mix deps.update --all`), then run the suite.
      """
    end
  end

  # `Mix.Project.config()` reports the dep as it resolved THIS run, and
  # `pk_dep/3` rewrites it to a `path:` tuple whenever PHOENIX_KIT_PATH is
  # exported. The committed literal in mix.exs is the fallback, which keeps the
  # check meaningful under that override and still fails on a committed `path:`.
  defp core_requirement do
    resolved_requirement() || committed_requirement() ||
      flunk("""
      No version requirement found for `:phoenix_kit`: a `path:` dep has been
      committed. That ships a broken package; restore the published requirement.
      """)
  end

  defp resolved_requirement do
    Mix.Project.config()
    |> Keyword.get(:deps, [])
    |> Enum.find_value(fn
      {:phoenix_kit, requirement} when is_binary(requirement) -> requirement
      {:phoenix_kit, requirement, _opts} when is_binary(requirement) -> requirement
      _ -> nil
    end)
  end

  defp committed_requirement do
    case Regex.run(~r/:phoenix_kit,\s*"([^"]+)"/, File.read!("mix.exs")) do
      [_full, requirement] -> requirement
      _ -> nil
    end
  end
end
