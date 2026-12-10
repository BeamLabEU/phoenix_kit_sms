defmodule PhoenixKitSms.MixProject do
  use Mix.Project

  @version "0.1.0"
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
      description:
        "SMS module for PhoenixKit: providers (Twilio first), a message log and a notification channel",
      package: package(),
      name: "PhoenixKitSms",
      source_url: @source_url,
      docs: docs(),
      test_coverage: [ignore_modules: [~r/^PhoenixKitSms\.Test\./, PhoenixKitSms.DataCase]]
    ]
  end

  def application do
    [extra_applications: [:logger, :gettext, :phoenix_kit]]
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
        "gettext.extract --check-up-to-date",
        "deps.unlock --check-unused",
        "quality.ci"
      ]
    ]
  end

  # phoenix_kit deps resolve from their pin (Hex requirement or git source). For
  # cross-repo work against a local checkout, export <APP>_PATH — e.g.
  # PHOENIX_KIT_PATH=../phoenix_kit. Unset => the pin.
  defp pk_dep(app, requirement_or_source, opts \\ []) do
    env_var = String.upcase(Atom.to_string(app)) <> "_PATH"

    case System.get_env(env_var) do
      nil when is_list(requirement_or_source) -> {app, requirement_or_source ++ opts}
      nil when opts == [] -> {app, requirement_or_source}
      nil -> {app, requirement_or_source, opts}
      path -> {app, [path: path, override: true] ++ opts}
    end
  end

  defp deps do
    [
      # PhoenixKit provides the Module behaviour, Settings, Integrations,
      # Notifications and the time-zone helpers.
      pk_dep(:phoenix_kit, "~> 3.10"),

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
      files: ~w(lib priv .formatter.exs mix.exs README.md LICENSE)
    ]
  end

  defp docs do
    [main: "PhoenixKitSms", source_ref: "v#{@version}"]
  end
end
