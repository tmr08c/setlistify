defmodule Setlistify.LokiLogger.Buffer do
  @moduledoc """
  Batches log entries for `Setlistify.LokiLogger` and pushes them to Loki.

  Full and timed batches are posted from a `Task.Supervisor`, which drops a batch (with a line on
  stderr) when too many posts are already in flight. The final batch on shutdown is posted
  synchronously, with short connect and receive timeouts so that it fits inside the child's shutdown window.
  """
  use GenServer

  @default_url "http://localhost:3100/loki/api/v1/push"
  @default_max_buffer 100
  @flush_interval to_timeout(second: 1)
  @shutdown_options [receive_timeout: to_timeout(second: 2), connect_options: [timeout: to_timeout(second: 2)]]
  @task_supervisor Setlistify.LokiTaskSupervisor

  def task_supervisor, do: @task_supervisor

  def child_spec(opts), do: Map.put(super(opts), :shutdown, to_timeout(second: 6))

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Queues an entry: `{labels, unix_nano_string, line}`."
  def push(entry), do: GenServer.cast(__MODULE__, {:push, entry})

  @impl true
  def init(opts) do
    # Without this, `terminate/2` is skipped and the queued entries are lost on shutdown
    Process.flag(:trap_exit, true)
    schedule_flush()

    {:ok,
     %{
       url: Keyword.get(opts, :url, @default_url),
       max_buffer: Keyword.get(opts, :max_buffer, @default_max_buffer),
       req_options: Keyword.get(opts, :req_options, []),
       entries: []
     }}
  end

  @impl true
  def handle_cast({:push, entry}, state) do
    state = %{state | entries: [entry | state.entries]}
    {:noreply, if(length(state.entries) >= state.max_buffer, do: send_async(state), else: state)}
  end

  @impl true
  def handle_info(:flush, state) do
    schedule_flush()
    {:noreply, send_async(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # `req_options` holds the Grafana credential, which a crash report would otherwise print
  @impl true
  def format_status(status), do: update_in(status.state.req_options, fn _ -> :redacted end)

  @impl true
  def terminate(_reason, %{entries: [_ | _] = entries} = state) do
    post(state, payload(entries), @shutdown_options)
  end

  def terminate(_reason, _state), do: :ok

  defp schedule_flush, do: Process.send_after(self(), :flush, @flush_interval)

  defp send_async(%{entries: []} = state), do: state

  defp send_async(state) do
    payload = payload(state.entries)

    case Task.Supervisor.start_child(@task_supervisor, fn -> post(state, payload) end) do
      {:ok, _pid} ->
        :ok

      {:error, :max_children} ->
        IO.puts(:stderr, "[LokiLogger] Dropped #{length(state.entries)} entries: too many pushes in flight")
    end

    %{state | entries: []}
  end

  defp payload(entries) do
    streams =
      entries
      |> Enum.reverse()
      |> Enum.group_by(&elem(&1, 0), fn {_labels, timestamp, line} -> [timestamp, line] end)
      |> Enum.map(fn {labels, values} -> %{"stream" => labels, "values" => values} end)

    %{"streams" => streams}
  end

  # Failures go to stderr rather than `Logger`, which would feed them back into this buffer
  defp post(state, payload, extra_options \\ []) do
    case Req.post([url: state.url, json: payload, retry: false] ++ extra_options ++ state.req_options) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> IO.puts(:stderr, "[LokiLogger] Failed to send logs. Status: #{status}")
      {:error, reason} -> IO.puts(:stderr, "[LokiLogger] Failed to send logs: #{inspect(reason)}")
    end
  end
end
