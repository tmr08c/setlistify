defmodule Setlistify.LokiLoggerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Setlistify.LokiLogger
  alias Setlistify.LokiLogger.Buffer

  require Logger

  @config %{config: %{labels: %{"application" => "setlistify"}, metadata: [:user_id, :trace_id]}}

  setup do
    start_supervised!({Task.Supervisor, name: Buffer.task_supervisor()})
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

    assert_receive {:pushed, %{"streams" => [%{"values" => [[_, "a"], [_, "b"]]}]}, _headers}, 1_000
  end

  test "pushes on :flush" do
    pid = start_buffer()

    LokiLogger.log(event(:info, {:string, "a"}, %{}), @config)
    send(pid, :flush)

    assert_receive {:pushed, %{"streams" => [_]}, _headers}, 1_000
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
    assert %{"values" => [[_, "from logger user_id=7"]]} = Enum.find(streams, &(&1["stream"]["level"] == "warning"))
  end

  test "children are empty unless Loki is configured" do
    original = Application.get_env(:logger, LokiLogger)
    on_exit(fn -> if original, do: Application.put_env(:logger, LokiLogger, original) end)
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
