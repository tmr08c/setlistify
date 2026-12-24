# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.28.2",
  default: [
    args: ~w(js/app.js --bundle --target=es2017 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

# Configures Elixir's Logger
config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# This will be overridden in dev/prod
config :opentelemetry, :resource,
  service: [
    name: "setlistify",
    namespace: "setlistify"
  ]

config :phoenix, :filter_parameters, ["password", "secret", "token", "code", "state"]

# Use Elixir's built-in JSON module for Phoenix
config :phoenix, :json_library, JSON

# Apple Music compresses some replies even when not asked to, and Req no longer
# decompresses by default
config :req, default_options: [compressed: true]

# Configures the endpoint
config :setlistify, SetlistifyWeb.Endpoint,
  url: [host: "localhost"],
  render_errors: [
    formats: [html: SetlistifyWeb.ErrorHTML, json: SetlistifyWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Setlistify.PubSub,
  live_view: [signing_salt: "8A8eHyXo"]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.5",
  setlistify: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/app.css
    ),

    # Import environment specific config. This must remain at the bottom
    # of this file so it overrides the configuration defined above.
    cd: Path.expand("..", __DIR__)
  ]

import_config "#{config_env()}.exs"
