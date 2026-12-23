defmodule Setlistify.LogRedactor do
  @moduledoc """
  Removes tokens from OTP reports before they are formatted and shipped.

  A crash report holds raw terms that struct `Inspect` rules can't cover: the
  last message (LiveView event params, or the socket and its cookie session when
  mounting fails), plain assigns, and stacktrace arguments. This walks the report
  and replaces strings, or lists of strings, stored under a name that contains
  "token", "authorization" or "cookie" in any case, or that is exactly "code",
  "query_string" or "qs" (Cowboy's query string). The cookie maps of a
  `Plug.Conn` are replaced whole.

  As a filter it only sees structured reports. Tokens already interpolated into a
  message string, or held as bare values, pass through.
  """

  @filtered "[FILTERED]"

  def install do
    :logger.add_primary_filter(__MODULE__, {&__MODULE__.filter/2, []})
  end

  def filter(%{msg: {:report, report}} = event, _opts), do: %{event | msg: {:report, redact(report)}}
  def filter(event, _opts), do: event

  @doc """
  Replaces the sensitive values inside any term, keeping its shape.
  """
  def redact(%{} = map), do: :maps.map(&redact_value/2, map)
  # Not Enum.map, which raises on the improper lists that iodata can contain
  def redact([head | tail]), do: [redact(head) | redact(tail)]
  def redact({key, value}), do: {redact(key), redact_value(key, value)}
  def redact(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> redact() |> List.to_tuple()
  def redact(other), do: other

  defp redact_value(key, %{}) when key in [:cookies, :req_cookies, :resp_cookies], do: @filtered

  defp redact_value(key, value) when is_binary(value) and value != "" do
    if sensitive?(key), do: mask(value), else: value
  end

  defp redact_value(key, [head | _] = value) when is_binary(head) do
    if sensitive?(key), do: [mask(head)], else: redact(value)
  end

  defp redact_value(_key, value), do: redact(value)

  # Req's Inspect raises on an authorization header that has no scheme
  defp mask("Bearer " <> _), do: "Bearer " <> @filtered
  defp mask(_value), do: @filtered

  defp sensitive?(key) when is_binary(key) or is_atom(key) do
    name = key |> to_string() |> String.downcase(:ascii)

    name in ["code", "query_string", "qs"] or String.contains?(name, ["token", "authorization", "cookie"])
  end

  defp sensitive?(_key), do: false
end
