defmodule PhoenixKitSms.MixProject do
  use Mix.Project

  @version "0.2.0"
  @source_url "https://github.com/BeamLabEU/phoenix_kit_sms"

  def project do
    [
      app: :phoenix_kit_sms,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),

      # Hex
      description:
        "SMS module for PhoenixKit: providers (Twilio first), a message log and a notification channel",
      package: package(),

      # Dialyzer
      dialyzer: [
        plt_add_apps: [:phoenix_kit, :mix],
        ignore_warnings: ".dialyzer_ignore.exs",
        # An entry of .dialyzer_ignore.exs that no longer matches a warning is
        # reported, so the list cannot outlive what it excuses.
        list_unused_filters: true
      ],

      # Docs
      name: "PhoenixKitSms",
      source_url: @source_url,
      docs: docs(),
      test_coverage: [
        ignore_modules: [
          ~r/^PhoenixKitSms\.Test\./,
          PhoenixKitSms.DataCase,
          PhoenixKitSms.LiveCase,
          PhoenixKitSms.SmsCase,
          PhoenixKitSms.Fixtures
        ]
      ]
    ]
  end

  def application do
    [extra_applications: [:logger, :gettext, :phoenix_kit]]
  end

  # The test repo is compiled only in :test (test/support), so the aliases that
  # name it run there. Without this `mix test.setup` runs in :dev and stops on
  # "Could not load PhoenixKitSms.Test.Repo".
  def cli do
    [preferred_envs: ["test.setup": :test, "test.reset": :test]]
  end

  # test/support/ is compiled only in :test so DataCase and the test repo
  # don't leak into the published package.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp aliases do
    [
      quality: ["format", "credo --strict", "dialyzer"],
      "quality.ci": ["format --check-formatted", "credo --strict", "dialyzer"],
      precommit: [
        "format",
        "compile --force --warnings-as-errors",
        # Extraction forces a second compile. Use a fresh VM so Inspect is
        # not already consolidated when the redacted structs are compiled.
        "cmd mix gettext.extract --check-up-to-date",
        "deps.unlock --check-unused",
        # Scan for retired Hex deps. Run via `cmd` so Hex bootstraps in a fresh
        # process: the hex.* archive tasks aren't resolvable via Mix.Task.run
        # inside an alias.
        "cmd mix hex.audit",
        "quality.ci",
        # `mix hex.publish` builds the docs: a broken reference fails here,
        # not in the middle of a release.
        "docs --warnings-as-errors"
      ],
      # The test database (`createdb phoenix_kit_sms_test`); test_helper.exs builds
      # the schema on every run. The preflight's error message names this alias.
      "test.setup": ["ecto.create --quiet -r PhoenixKitSms.Test.Repo"],
      "test.reset": ["ecto.drop --quiet -r PhoenixKitSms.Test.Repo", "test.setup"]
    ]
  end

  # phoenix_kit deps resolve from Hex by default. For cross-repo work against a
  # local checkout, export <APP>_PATH — e.g. PHOENIX_KIT_PATH=../phoenix_kit.
  # Unset => the published pin, so mix hex.publish is unaffected.
  #
  # <APP>_FLOOR=1 resolves exactly the requirement's floor (`>= 3.13.0 and …`
  # becomes `== 3.13.0`). mix.lock pins core at the floor so the suite proves
  # the code against the oldest core it admits; a plain `mix deps.update --all`
  # moves it off. Update with `PHOENIX_KIT_FLOOR=1 mix deps.update --all`
  # instead (test/core_pin_conformance_test.exs fails on a lock off the floor).
  defp pk_dep(app, requirement, opts \\ []) do
    prefix = String.upcase(Atom.to_string(app))

    requirement =
      if System.get_env(prefix <> "_FLOOR"), do: floor_of(requirement), else: requirement

    case System.get_env(prefix <> "_PATH") do
      nil when opts == [] -> {app, requirement}
      nil -> {app, requirement, opts}
      path -> {app, [path: path, override: true] ++ opts}
    end
  end

  defp floor_of(requirement) do
    case Regex.run(~r/>=\s*(\d+\.\d+\.\d+)/, requirement) do
      [_match, floor] -> "== " <> floor
      nil -> requirement
    end
  end

  defp deps do
    [
      # PhoenixKit provides the Module behaviour, Settings, Integrations,
      # Notifications and the time-zone helpers. Floor 3.13.0 (what the code
      # is built and tested against), ceiling open through every core 3.x
      # (see test/phoenix_kit_sms/core_pin_conformance_test.exs).
      pk_dep(:phoenix_kit, ">= 3.13.0 and < 4.0.0"),

      # LiveView is needed for the admin pages.
      {:phoenix_live_view, "~> 1.1"},

      # HTTP client of the providers (no vendor library).
      {:req, "~> 0.5"},

      # The module's own gettext backend.
      {:gettext, "~> 1.0"},

      # Documentation
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},

      # LiveView tests (Phoenix.LiveViewTest parses the rendered HTML with it).
      {:lazy_html, ">= 0.1.0", only: :test},

      # Code quality
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      # Tags in this repo are bare version numbers (`0.1.0`), as in the module
      # template; a "v#{@version}" ref points at a tag that does not exist and
      # 404s every "Source" link on HexDocs.
      source_ref: @version,
      source_url: @source_url,
      extras: ["README.md", "CHANGELOG.md", "LICENSE"],
      groups_for_modules: [
        Providers: ~r/^PhoenixKitSms\.Providers/,
        Workers: ~r/^PhoenixKitSms\.Workers\./,
        Web: ~r/^PhoenixKitSms\.Web\./,
        Schemas: ~r/^PhoenixKitSms\.Schemas\./
      ]
    ]
  end
end
