defmodule Setlistify.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias Setlistify.PromEx.RemoteWrite

  require Cachex.Spec

  @impl true
  def start(_type, _args) do
    Setlistify.Observability.setup()
    Setlistify.LogRedactor.install()

    # Loki goes first so it stops last and still receives the logs from everything stopping before it
    children =
      Setlistify.LokiLogger.children() ++
        [
          # Start the Telemetry supervisor
          SetlistifyWeb.Telemetry,
          # Start PromEx
          Setlistify.PromEx,
          # Start the PubSub system
          {Phoenix.PubSub, name: Setlistify.PubSub},
          # Start Finch
          {Finch, name: Setlistify.Finch},
          # Start the Endpoint (http/https)
          SetlistifyWeb.Endpoint,
          # Start the Registry for user session processes
          {Registry, keys: :unique, name: Setlistify.UserSessionRegistry},
          {Task.Supervisor, name: Setlistify.TokenRefreshSupervisor},
          # Start the DynamicSupervisor for user session processes
          {DynamicSupervisor, name: Setlistify.UserSessionSupervisor},
          # Start Caches
          cache(:setlist_fm_search_cache),
          cache(:setlist_fm_setlist_cache),
          cache(:spotify_track_cache),
          cache(:apple_music_track_cache)
        ] ++ apple_music_children() ++ remote_write_children()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Setlistify.Supervisor]

    # The buffer is the first child and a log sent before it starts is dropped, so attaching here
    # ships the logs of everything that boots after it
    with {:error, reason} <- Setlistify.LokiLogger.attach() do
      IO.puts(:stderr, "[LokiLogger] Failed to attach the log handler: #{inspect(reason)}")
    end

    # Start the supervisor
    Supervisor.start_link(children, opts)
  end

  # After the tree is down, so that Loki still gets the logs of everything stopping before it
  @impl true
  def stop(_state), do: Setlistify.LokiLogger.detach()

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    SetlistifyWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp cache(name) do
    Supervisor.child_spec(
      {Cachex,
       name: name,
       expiration: Cachex.Spec.expiration(default: to_timeout(minute: 5)),
       hooks: [Cachex.Spec.hook(module: Cachex.Limit.Scheduled, args: {500, [], []})]},
      id: name
    )
  end

  defp remote_write_children do
    case Application.fetch_env(:setlistify, RemoteWrite) do
      {:ok, opts} -> [{RemoteWrite, opts}]
      :error -> []
    end
  end

  defp apple_music_children do
    if Application.get_env(:setlistify, :start_apple_music_token_manager, true) do
      [Setlistify.AppleMusic.DeveloperTokenManager]
    else
      []
    end
  end
end
