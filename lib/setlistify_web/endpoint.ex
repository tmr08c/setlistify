defmodule SetlistifyWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :setlistify

  # The session is stored in a signed and encrypted cookie: the client can neither
  # read nor tamper with it. It holds the users' music provider tokens, so keep
  # :encryption_salt set. Changing either salt signs everyone out.
  @session_options [
    store: :cookie,
    key: "_setlistify_key",
    signing_salt: "/Y6/mmPH",
    encryption_salt: "yChxbYuM",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  # Serve at "/" the static files from "priv/static" directory.
  #
  # You should set gzip to true if you are running phx.digest
  # when deploying your static files in production.
  plug Plug.Static,
    at: "/",
    from: :setlistify,
    gzip: false,
    only: SetlistifyWeb.static_paths()

  # Tidewave AI assistant plug
  if Mix.env() == :dev do
    plug Tidewave
  end

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
  end

  plug Phoenix.LiveDashboard.RequestLogger,
    param_key: "request_logger",
    cookie_key: "request_logger"

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug SetlistifyWeb.Router
end
