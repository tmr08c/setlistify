defmodule Setlistify.LogRedactor do
  @moduledoc """
  Removes tokens from OTP reports before they are formatted and shipped.

  A crash report holds raw terms that struct `Inspect` rules can't cover: the
  last message (LiveView event params, or the socket and its cookie session when
  mounting fails), plain assigns, and stacktrace arguments. This walks the report
  and replaces any string stored under a name containing "token", plus the query
  string of any `Plug.Conn`.

  It only sees structured reports. Tokens already interpolated into a message
  string, or held as bare values, pass through.
  """

  @filtered "[FILTERED]"

  def install do
    :logger.add_primary_filter(__MODULE__, {&__MODULE__.filter/2, []})
  end

  def filter(%{msg: {:report, report}} = event, _opts), do: %{event | msg: {:report, redact(report)}}
  def filter(event, _opts), do: event

  # Cowboy's crash message prints the query string, which holds the OAuth code on the callback
  defp redact(%Plug.Conn{query_string: query} = conn) when query not in ["", @filtered],
    do: redact(%{conn | query_string: @filtered})

  # :maps.map keeps __struct__, so structs stay structs
  defp redact(%{} = map), do: :maps.map(&redact_value/2, map)
  # Not Enum.map, which raises on the improper lists that iodata can contain
  defp redact([head | tail]), do: [redact(head) | redact(tail)]
  defp redact({key, value}) when is_binary(value), do: {redact(key), redact_value(key, value)}
  defp redact(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> redact() |> List.to_tuple()
  defp redact(other), do: other

  defp redact_value(key, value) when is_binary(value) and (is_binary(key) or is_atom(key)) do
    if String.contains?(to_string(key), "token"), do: @filtered, else: value
  end

  defp redact_value(_key, value), do: redact(value)
end
