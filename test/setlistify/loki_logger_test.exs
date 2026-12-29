defmodule Setlistify.LokiLoggerTest do
  use ExUnit.Case, async: true

  alias Setlistify.LokiLogger

  for {name, message, line} <- [
        {"accented text", ["Beyonc", ?é], "Beyoncé"},
        {"text outside Latin-1", [~c"宇多田", " crashed"], "宇多田 crashed"},
        {"invalid bytes", ["bad ", <<255>>], "bad �"}
      ] do
    test "keeps a message with #{name}" do
      {:ok, state} = LokiLogger.init({LokiLogger, []})
      event = {:error, self(), {Logger, unquote(message), {{2026, 1, 1}, {0, 0, 0, 0}}, []}}

      assert {:ok, %{buffer: [{_labels, _timestamp, line}]}} = LokiLogger.handle_event(event, state)
      assert line == unquote(line)
    end
  end
end
