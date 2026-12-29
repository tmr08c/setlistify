defmodule Setlistify.PromEx.RemoteWriteTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Setlistify.PromEx.RemoteWrite

  describe "encode/3" do
    test "turns each sample into a series with sorted, unescaped labels" do
      metrics = """
      # HELP requests_total Requests
      # TYPE requests_total counter
      requests_total{path="/a b",note="say \\"hi\\"\\\\\\n{x}"} 42
      duration_bucket{le="+Inf"} 1.5e-3
      memory_bytes 7
      """

      labels = %{"job" => "setlistify"}

      assert decode(RemoteWrite.encode(metrics, labels, 1_700_000_000_000)) == [
               {[
                  {"__name__", "requests_total"},
                  {"job", "setlistify"},
                  {"note", "say \"hi\"\\\n{x}"},
                  {"path", "/a b"}
                ], 42.0, 1_700_000_000_000},
               {[{"__name__", "duration_bucket"}, {"job", "setlistify"}, {"le", "+Inf"}], 0.0015, 1_700_000_000_000},
               {[{"__name__", "memory_bytes"}, {"job", "setlistify"}], 7.0, 1_700_000_000_000}
             ]
    end

    test "handles more metrics than fit in one snappy literal" do
      metrics = Enum.map_join(1..5_000, "\n", &"metric_#{&1} #{&1}")

      series = decode(RemoteWrite.encode(metrics, %{}, 1))

      assert length(series) == 5_000
      assert List.last(series) == {[{"__name__", "metric_5000"}], 5_000.0, 1}
    end
  end

  test "pushes the app's metrics" do
    start_remote_write()

    assert_receive {:pushed, request}, 1_000

    assert %{
             "authorization" => ["Basic " <> _],
             "content-encoding" => ["snappy"],
             "content-type" => ["application/x-protobuf"],
             "x-prometheus-remote-write-version" => ["0.1.0"]
           } = request.headers

    labels = for {labels, _value, _timestamp} <- decode(request.body), do: Map.new(labels)

    assert %{"job" => "setlistify"} =
             Enum.find(labels, &(&1["__name__"] == "setlistify_prom_ex_beam_system_schedulers_online_info"))
  end

  test "pushes once more on shutdown" do
    start_remote_write(interval: to_timeout(hour: 1))

    refute_received {:pushed, _request}
    stop_supervised!(RemoteWrite)
    assert_received {:pushed, _request}
  end

  test "retries a refused push with the same metrics" do
    log =
      capture_log(fn ->
        start_remote_write(response: Req.Response.new(status: 429))
        assert_receive {:pushed, %{body: body}}, 1_000
        assert_receive {:pushed, %{body: ^body}}, 1_000
        stop_supervised!(RemoteWrite)
      end)

    assert log =~ "retry: got response with status 429"
  end

  test "doesn't retry on shutdown" do
    capture_log(fn ->
      start_remote_write(interval: to_timeout(hour: 1), response: Req.Response.new(status: 429))
      stop_supervised!(RemoteWrite)
    end)

    assert_received {:pushed, _request}
    refute_received {:pushed, _request}
  end

  test "logs a rejected push and keeps pushing" do
    log =
      capture_log(fn ->
        start_remote_write(response: Req.Response.new(status: 400, body: "out of order sample"))
        assert_receive {:pushed, _request}, 1_000
        assert_receive {:pushed, _request}, 1_000
        stop_supervised!(RemoteWrite)
      end)

    assert log =~ "Metrics push failed: 400 \"out of order sample\""
  end

  defp start_remote_write(opts \\ []) do
    test_pid = self()
    {response, opts} = Keyword.pop(opts, :response, Req.Response.new(status: 200))

    adapter = fn request ->
      send(test_pid, {:pushed, request})
      {request, response}
    end

    defaults = [
      name: :"#{__MODULE__}#{System.unique_integer()}",
      interval: 20,
      labels: %{"job" => "setlistify"},
      request:
        [url: "https://prometheus.test/push", auth: {:basic, "user:key"}, retry_delay: 0] ++
          Setlistify.ReqAdapter.options(adapter)
    ]

    start_supervised!({RemoteWrite, Keyword.merge(defaults, opts)})
  end

  defp decode(body) do
    {size, literals} = varint(body)
    data = unsnappy(literals)
    assert byte_size(data) == size

    for {1, series} <- fields(data) do
      fields = fields(series)
      [sample] = for {2, sample} <- fields, do: sample
      <<0x09, value::little-float-64, 0x10, timestamp::binary>> = sample
      labels = for {1, label} <- fields, do: label |> fields() |> Enum.map(&elem(&1, 1)) |> List.to_tuple()
      {labels, value, timestamp |> varint() |> elem(0)}
    end
  end

  defp unsnappy(<<61::6, 0::2, size::little-16, chunk::binary-size(size + 1), rest::binary>>), do: chunk <> unsnappy(rest)
  defp unsnappy(""), do: ""

  defp fields(""), do: []

  defp fields(<<number::5, 2::3, rest::binary>>) do
    {size, rest} = varint(rest)
    <<data::binary-size(^size), rest::binary>> = rest
    [{number, data} | fields(rest)]
  end

  defp varint(<<0::1, n::7, rest::binary>>), do: {n, rest}

  defp varint(<<1::1, n::7, rest::binary>>) do
    {high, rest} = varint(rest)
    {n + high * 128, rest}
  end
end
