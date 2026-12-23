defmodule Setlistify.Observability do
  @moduledoc """
  Central module for setting up all observability components.
  """

  alias Setlistify.LogRedactor

  require Logger

  def setup do
    :ok = :opentelemetry_cowboy.setup()
    :ok = OpentelemetryPhoenix.setup(adapter: :cowboy2, liveview: false)
    :ok = attach_live_view_handler()
    :ok = OpentelemetryLoggerMetadata.setup()
  end

  @doc """
  Passes LiveView telemetry to `OpentelemetryPhoenix`, which records an exception's
  message and stacktrace on the span.

  Both can hold event params, assigns and the cookie session, so sensitive values
  are redacted from the reason and arguments are removed from the stacktrace.
  """
  def handle_live_view_event(event, measurements, %{reason: reason, stacktrace: stacktrace} = meta, config) do
    meta = %{
      meta
      | reason: LogRedactor.redact(reason),
        stacktrace: Plug.Crypto.prune_args_from_stacktrace(stacktrace)
    }

    OpentelemetryPhoenix.handle_liveview_event(event, measurements, meta, config)
  end

  def handle_live_view_event(event, measurements, meta, config) do
    OpentelemetryPhoenix.handle_liveview_event(event, measurements, meta, config)
  end

  defp attach_live_view_handler do
    events =
      for {source, action} <- [
            live_view: :mount,
            live_view: :handle_params,
            live_view: :handle_event,
            live_component: :handle_event
          ],
          stage <- [:start, :stop, :exception] do
        [:phoenix, source, action, stage]
      end

    :telemetry.attach_many({__MODULE__, :live_view}, events, &__MODULE__.handle_live_view_event/4, %{})
  end
end
