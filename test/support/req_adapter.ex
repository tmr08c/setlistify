defmodule Setlistify.ReqAdapter do
  @moduledoc """
  Test helper: a `Req` adapter module that delegates to a function.

  `Req` deprecated passing a function as `:adapter`, so tests pass this module
  instead. The function is looked up by a key sent in a request header, so it
  works for requests made from other processes.
  """

  @header "x-test-adapter"

  @doc "Request options that route the request through `fun`, which returns `{request, response}`."
  def options(fun) when is_function(fun, 1) do
    key = Integer.to_string(System.unique_integer([:positive]))
    :persistent_term.put({__MODULE__, key}, fun)
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({__MODULE__, key}) end)
    [adapter: __MODULE__, headers: [{@header, key}]]
  end

  @doc false
  def run(request) do
    [key] = Req.Request.get_header(request, @header)
    fun = :persistent_term.get({__MODULE__, key})
    fun.(request)
  end
end
