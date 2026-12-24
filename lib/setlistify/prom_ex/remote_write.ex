defmodule Setlistify.PromEx.RemoteWrite do
  @moduledoc """
  Pushes `Setlistify.PromEx` metrics to a Prometheus remote write 1.0 endpoint.

  PromEx can run a Grafana Agent to do this, but the agent adds about 50 MB and could not
  deliver metrics in tests that matched a 256 MB Fly machine.

  ## Options

    * `:request` - `Req` options for the push, such as `:url` and `:auth`
    * `:labels` - labels added to every series
    * `:interval` - milliseconds between pushes
  """

  use GenServer

  require Logger

  @label ~r/([a-zA-Z_][a-zA-Z0-9_]*)="((?:[^"\\]|\\.)*)"/
  @max_literal 65_536

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    # Without this, `terminate/2` is skipped and the metrics since the last push are lost
    Process.flag(:trap_exit, true)
    state = Map.new(opts)
    schedule_push(state)
    {:ok, state}
  end

  @impl true
  def handle_info(:push, state) do
    schedule_push(state)
    # Grafana Cloud sometimes refuses a push with a 429, and `Req` doesn't retry POSTs by default
    push(state, :transient)
    {:noreply, state, :hibernate}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Retrying here could use up the few seconds Fly allows for shutdown
  @impl true
  def terminate(_reason, state), do: push(state, false)

  defp schedule_push(state), do: Process.send_after(self(), :push, state.interval)

  defp push(state, retry) do
    with metrics when is_binary(metrics) <- PromEx.get_metrics(Setlistify.PromEx) do
      metrics
      |> encode(state.labels, System.system_time(:millisecond))
      |> post(state.request, retry)
    end
  end

  defp post(body, request, retry) do
    headers = [
      content_type: "application/x-protobuf",
      content_encoding: "snappy",
      x_prometheus_remote_write_version: "0.1.0"
    ]

    case Req.post(request, body: body, headers: headers, retry: retry) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, response} -> Logger.warning("Metrics push failed: #{response.status} #{inspect(response.body)}")
      {:error, reason} -> Logger.warning("Metrics push failed: #{inspect(reason)}")
    end
  end

  @doc false
  def encode(metrics, labels, timestamp) do
    metrics
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "#"))
    |> Enum.map(&time_series(&1, labels, timestamp))
    |> IO.iodata_to_binary()
    |> snappy()
  end

  defp time_series(line, extra_labels, timestamp) do
    [_, series, value] = Regex.run(~r/^(.+) (\S+)$/, line)
    [name | _] = String.split(series, "{", parts: 2)

    # Remote write requires labels sorted by name
    labels =
      @label
      |> Regex.scan(series, capture: :all_but_first)
      |> Map.new(fn [key, value] -> {key, unescape(value)} end)
      |> Map.merge(extra_labels)
      |> Map.put("__name__", name)
      |> Enum.sort()
      |> Enum.map(fn {key, value} -> field(1, [field(1, key), field(2, value)]) end)

    {value, ""} = Float.parse(value)
    sample = [<<1::5, 1::3, value::little-float-64, 2::5, 0::3>>, varint(timestamp)]

    field(1, [labels, field(2, sample)])
  end

  defp unescape(value) do
    Regex.replace(~r/\\(.)/, value, fn
      _, "n" -> "\n"
      _, char -> char
    end)
  end

  defp field(number, data), do: [<<number::5, 2::3>>, varint(IO.iodata_length(data)), data]

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<1::1, n::7, varint(Bitwise.bsr(n, 7))::binary>>

  # Snappy allows data to be stored uncompressed, which avoids a NIF dependency
  defp snappy(data), do: IO.iodata_to_binary([varint(byte_size(data)) | literals(data)])

  defp literals(<<chunk::binary-size(@max_literal), rest::binary>>), do: [literal(chunk) | literals(rest)]
  defp literals(""), do: []
  defp literals(chunk), do: [literal(chunk)]

  defp literal(chunk), do: [<<61::6, 0::2, byte_size(chunk) - 1::little-16>>, chunk]
end
