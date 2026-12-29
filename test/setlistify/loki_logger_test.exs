defmodule Setlistify.LokiLoggerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Setlistify.LokiLogger
  alias Setlistify.LokiLogger.Buffer

  require Logger

  @config %{config: %{labels: %{"application" => "setlistify"}, metadata: [:user_id, :trace_id]}}

  setup context do
    start_supervised!(
      {Task.Supervisor, name: Buffer.task_supervisor(), max_children: Map.get(context, :max_children, :infinity)}
    )

    :ok
  end

  test "pushes entries with their level, trace, metadata and auth" do
    start_buffer(req_options: [auth: {:basic, "user:key"}])

    LokiLogger.log(event(:warning, {:string, "something odd"}, %{user_id: "u1", trace_id: "abc", ignored: 1}), @config)
    LokiLogger.log(event(:info, {~c"count: ~p", [3]}, %{span_id: "not configured"}), @config)
    LokiLogger.log(event(:info, {:report, %{reason: :boom}}, %{}), @config)
    stop_supervised!(Buffer)

    assert_received {:pushed, %{"streams" => streams}, headers}
    assert "Basic " <> _ = headers["authorization"]

    assert %{
             "stream" => %{"application" => "setlistify", "level" => "warning", "trace_id" => "abc"},
             "values" => [[nanoseconds, line]]
           } =
             Enum.find(streams, &(&1["stream"]["level"] == "warning"))

    assert nanoseconds == "1700000000000000000"
    assert line == ~s(something odd user_id="u1" trace_id="abc")

    assert %{"values" => [[_, formatted], [_, report]]} = Enum.find(streams, &(&1["stream"]["level"] == "info"))
    assert formatted == "count: 3"
    assert report =~ "boom"
  end

  test "labels a trace id that isn't a string instead of crashing" do
    start_buffer()

    LokiLogger.log(event(:info, {:string, "a"}, %{trace_id: {1, 2}}), @config)
    stop_supervised!(Buffer)

    assert_received {:pushed, %{"streams" => [%{"stream" => %{"trace_id" => "{1, 2}"}}]}, _headers}
  end

  test "pushes once the buffer is full" do
    start_buffer(max_buffer: 2)

    LokiLogger.log(event(:info, {:string, "a"}, %{}), @config)
    refute_receive {:pushed, _body, _headers}, 50
    LokiLogger.log(event(:info, {:string, "b"}, %{}), @config)

    # Well before the 1s flush timer, which would also push both entries
    assert_receive {:pushed, %{"streams" => [%{"values" => [[_, "a"], [_, "b"]]}]}, _headers}, 300
  end

  test "pushes nothing on shutdown when nothing is queued" do
    start_buffer()
    stop_supervised!(Buffer)

    refute_received {:pushed, _body, _headers}
  end

  test "reports a rejected push on stderr" do
    start_buffer(status: 500)

    stderr =
      capture_io(:stderr, fn ->
        LokiLogger.log(event(:info, {:string, "a"}, %{}), @config)
        stop_supervised!(Buffer)
      end)

    assert stderr =~ "Failed to send logs. Status: 500"
  end

  @tag max_children: 0
  test "drops a batch, and says so, when too many pushes are in flight" do
    start_buffer(max_buffer: 1)

    stderr =
      capture_io(:stderr, fn ->
        LokiLogger.log(event(:info, {:string, "a"}, %{}), @config)
        stop_supervised!(Buffer)
      end)

    assert stderr =~ "Dropped 1 entries"
    refute_received {:pushed, _body, _headers}
  end

  test "reports an unreachable Loki on stderr" do
    start_supervised!({Buffer, url: "http://localhost:1"})

    stderr =
      capture_io(:stderr, fn ->
        LokiLogger.log(event(:info, {:string, "a"}, %{}), @config)
        stop_supervised!(Buffer)
      end)

    assert stderr =~ "Failed to send logs:"
  end

  test "attaches as a :logger handler" do
    original = Application.get_env(:logger, LokiLogger)
    Application.put_env(:logger, LokiLogger, labels: %{"application" => "setlistify"}, level: :info, metadata: [:user_id])

    on_exit(fn ->
      LokiLogger.detach()

      if original,
        do: Application.put_env(:logger, LokiLogger, original),
        else: Application.delete_env(:logger, LokiLogger)
    end)

    pid = start_buffer()
    assert :ok = LokiLogger.attach()

    ExUnit.CaptureLog.capture_log(fn -> Logger.warning("from logger", user_id: 7) end)
    send(pid, :flush)

    assert_receive {:pushed, %{"streams" => streams}, _headers}, 1_000

    assert Enum.any?(streams, fn stream ->
             stream["stream"]["level"] == "warning" and
               Enum.any?(stream["values"], fn [_, line] -> line == "from logger user_id=7" end)
           end)
  end

  test "children are the task supervisor and the buffer, and only when Loki is configured" do
    original = Application.get_env(:logger, LokiLogger)

    on_exit(fn ->
      if original,
        do: Application.put_env(:logger, LokiLogger, original),
        else: Application.delete_env(:logger, LokiLogger)
    end)

    Application.put_env(:logger, LokiLogger,
      url: "http://loki.test/push",
      max_buffer: 7,
      req_options: [auth: {:basic, "user:key"}],
      labels: %{"application" => "setlistify"}
    )

    assert [{Task.Supervisor, [name: Setlistify.LokiTaskSupervisor, max_children: 5]}, {Buffer, buffer_opts}] =
             LokiLogger.children()

    assert Enum.sort(buffer_opts) == [
             max_buffer: 7,
             req_options: [auth: {:basic, "user:key"}],
             url: "http://loki.test/push"
           ]

    Application.delete_env(:logger, LokiLogger)
    assert LokiLogger.children() == []
    assert :ok = LokiLogger.attach()
  end

  defp start_buffer(opts \\ []) do
    test_pid = self()
    {status, opts} = Keyword.pop(opts, :status, 204)
    {req_options, opts} = Keyword.pop(opts, :req_options, [])

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:pushed, JSON.decode!(body), Map.new(conn.req_headers)})
      Plug.Conn.send_resp(conn, status, "")
    end

    start_supervised!({Buffer, [req_options: [plug: plug] ++ req_options] ++ opts})
  end

  defp event(level, msg, meta), do: %{level: level, msg: msg, meta: Map.put(meta, :time, 1_700_000_000_000_000)}
end
