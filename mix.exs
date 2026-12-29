defmodule Setlistify.MixProject do
  use Mix.Project

  def project do
    [
      app: :setlistify,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      listeners: [Phoenix.CodeReloader],
      aliases: aliases(),
      deps: deps(),
      # Skip package releases younger than 7 days to limit exposure to compromised publishes
      hex: [cooldown: "7d"],
      usage_rules: usage_rules(),
      # The exporter must start before OpenTelemetry, or its connection can fail and traces are lost
      releases: [
        setlistify: [applications: [opentelemetry_exporter: :permanent, opentelemetry: :temporary]]
      ],
      dialyzer: [
        plt_file: {:no_warn, "priv/plts/dialyzer.plt"}
      ],
      docs: [
        main: "readme",
        extras: ["README.md"],
        before_closing_head_tag: &before_closing_head_tag/1,
        mermaid: true
      ]
    ]
  end

  def cli do
    [preferred_envs: [precommit: :test]]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Setlistify.Application, []},
      extra_applications: [:logger, :runtime_tools, :opentelemetry_exporter, :opentelemetry]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:dotenv_parser, "~> 2.0", only: [:dev, :test]},
      {:cachex, "~> 4.1"},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:finch, "~> 0.25"},
      {:lazy_html, "~> 0.1", only: :test},
      {:gettext, "~> 1.1"},
      {:hammox, "~> 1.0", only: :test},
      {:heroicons,
       github: "tailwindlabs/heroicons", tag: "v2.2.0", sparse: "optimized", app: false, compile: false, depth: 1},
      {:logger_backends, "~> 1.0"},
      {:phoenix, "~> 1.8", override: true},
      {:phoenix_ecto, "~> 4.7"},
      {:phoenix_html, "~> 4.4"},
      {:phoenix_live_dashboard, "~> 0.9"},
      {:phoenix_live_reload, "~> 1.7", only: :dev},
      {:phoenix_live_view, "~> 1.2"},
      {:plug_cowboy, "~> 2.9"},
      {:req, "~> 0.7"},
      {:tailwind, "~> 0.5", runtime: Mix.env() == :dev},
      {:telemetry_metrics, "~> 1.2"},
      {:telemetry_poller, "~> 1.3"},
      {:prom_ex, "~> 1.12"},

      # OpenTelemetry
      {:opentelemetry_exporter, "~> 1.11"},
      {:opentelemetry, "~> 1.7"},
      {:opentelemetry_api, "~> 1.5"},

      # Framework Integrations
      {:opentelemetry_cowboy, "~> 1.0"},
      {:opentelemetry_phoenix, "~> 2.0"},
      {:opentelemetry_telemetry, "~> 1.0"},
      {:opentelemetry_req, "~> 1.0.0"},

      # Telemetry
      {:telemetry, "~> 1.4"},

      # Logging - enabled in Phase 2
      {:opentelemetry_logger_metadata, "~> 0.2.0"},

      # Code quality
      {:styler, "~> 1.12", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.3", only: [:dev, :test], runtime: false},

      # Tidewave - AI assistant for development
      {:tidewave, "~> 0.9", only: :dev},

      # OpenTelemetry LiveView Process Propagation
      {:opentelemetry_phoenix_live_view_process_propagator, "~> 0.1"}
    ]
  end

  # Dependency usage rules synced into AGENTS.md with `mix usage_rules.sync`.
  # Linked rather than inlined so agents load them only when needed.
  defp usage_rules do
    [
      file: "AGENTS.md",
      usage_rules: [
        {:usage_rules, link: :markdown, sub_rules: []},
        {"phoenix:phoenix", link: :markdown},
        {"phoenix:html", link: :markdown},
        {"phoenix:liveview", link: :markdown}
      ]
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "assets.setup"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.deploy": ["tailwind setlistify --minify", "esbuild default --minify", "phx.digest"],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "credo --strict", "test"]
    ]
  end

  # Add Mermaid support to the generated documentation
  defp before_closing_head_tag(:html) do
    """
    <script type="module">
      import mermaid from 'https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs';
      mermaid.initialize({
        startOnLoad: true,
        theme: 'default',
        themeVariables: {
          primaryColor: '#BB2528',
          primaryTextColor: '#fff',
          primaryBorderColor: '#7C0000',
          lineColor: '#F8B229',
          secondaryColor: '#006100',
          tertiaryColor: '#fff'
        }
      });
    </script>
    """
  end

  defp before_closing_head_tag(_), do: ""
end
