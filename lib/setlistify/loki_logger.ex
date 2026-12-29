defmodule Setlistify.LokiLogger do
  @moduledoc """
  An Erlang `:logger` handler that ships logs to Grafana Loki.

  The handler only formats events and hands them to `Setlistify.LokiLogger.Buffer`,
  which batches them and pushes them to Loki's HTTP API. Both are driven by the
  `config :logger, Setlistify.LokiLogger` options. Start `children/0` in the
  supervision tree, then call `attach/0`.
  """

  alias Setlistify.LokiLogger.Buffer

  @handler_id :loki

  def children do
    case Application.get_env(:logger, __MODULE__) do
      nil ->
        []

      config ->
        [
          {Task.Supervisor, name: Buffer.task_supervisor(), max_children: 5},
          {Buffer, Keyword.take(config, [:url, :max_buffer, :req_options])}
        ]
    end
  end

  def attach do
    case Application.get_env(:logger, __MODULE__) do
      nil ->
        :ok

      config ->
        handler_config = %{
          level: Keyword.get(config, :level, :all),
          config: %{labels: Keyword.get(config, :labels, %{}), metadata: Keyword.get(config, :metadata, [])}
        }

        case :logger.add_handler(@handler_id, __MODULE__, handler_config) do
          {:error, {:already_exist, _}} -> :ok
          result -> result
        end
    end
  end

  def detach, do: :logger.remove_handler(@handler_id)

  # `:logger` handler callbacks

  @doc false
  def log(%{level: level, msg: msg, meta: meta}, %{config: config}) do
    metadata = for key <- config.metadata, {:ok, value} <- [Map.fetch(meta, key)], do: {key, value}
    labels = Map.put(config.labels, "level", Atom.to_string(level))
    labels = put_label(labels, "trace_id", metadata[:trace_id])
    labels = put_label(labels, "span_id", metadata[:span_id])

    Buffer.push({labels, timestamp(meta), line(level, msg, meta, metadata)})
  end

  @doc false
  def removing_handler(_config), do: Buffer.flush()

  defp timestamp(%{time: microseconds}), do: Integer.to_string(microseconds * 1000)

  defp line(level, msg, meta, metadata) do
    message =
      %{level: level, msg: msg, meta: meta}
      |> :logger_formatter.format(%{template: [:msg], single_line: true})
      |> IO.chardata_to_string()

    case metadata do
      [] -> message
      _ -> message <> " " <> Enum.map_join(metadata, " ", fn {key, value} -> "#{key}=#{inspect(value)}" end)
    end
  end

  defp put_label(labels, _name, nil), do: labels
  defp put_label(labels, name, value), do: Map.put(labels, name, to_string(value))
end
