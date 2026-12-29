defmodule Setlistify.LokiLogger.Buffer do
  @moduledoc """
  Batches log entries for `Setlistify.LokiLogger` and pushes them to Loki.

  Batches are posted from a `Task.Supervisor`, which drops a batch when too many posts are
  already in flight. `flush/1` and shutdown post synchronously.
  """
  use GenServer

  @default_url "http://localhost:3100/loki/api/v1/push"
  @default_max_buffer 100
  @flush_interval to_timeout(second: 1)
  @task_supervisor Setlistify.LokiTaskSupervisor

  def task_supervisor, do: @task_supervisor

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Queues an entry: `{labels, unix_nano_string, line}`."
  def push(entry, server \\ __MODULE__), do: GenServer.cast(server, {:push, entry})

  @doc "Posts everything queued so far and waits for the response."
  def flush(server \\ __MODULE__) do
    GenServer.call(server, :flush)
  catch
    :exit, _ -> :ok
  end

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
       entries: [],
       count: 0
     }}
  end

  @impl true
  def handle_cast({:push, entry}, state) do
    state = %{state | entries: [entry | state.entries], count: state.count + 1}
    {:noreply, if(state.count >= state.max_buffer, do: send_entries(state, :async), else: state)}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, send_entries(state, :sync)}

  @impl true
  def handle_info(:flush, state) do
    schedule_flush()
    {:noreply, send_entries(state, :async)}
  end

  @impl true
  def terminate(_reason, state), do: send_entries(state, :sync)

  defp schedule_flush, do: Process.send_after(self(), :flush, @flush_interval)

  defp send_entries(%{entries: []} = state, _mode), do: state

  defp send_entries(state, mode) do
    payload = payload(state.entries)
    post = fn -> post(state, payload) end

    case mode do
      :async -> Task.Supervisor.start_child(@task_supervisor, post)
      :sync -> post.()
    end

    %{state | entries: [], count: 0}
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
  defp post(state, payload) do
    case Req.post([url: state.url, json: payload, retry: false] ++ state.req_options) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> IO.puts(:stderr, "[LokiLogger] Failed to send logs. Status: #{status}")
      {:error, reason} -> IO.puts(:stderr, "[LokiLogger] Failed to send logs: #{inspect(reason)}")
    end
  end
end
