defmodule Setlistify.SessionRegistry do
  @moduledoc """
  Shared registry and call helpers for provider session managers.

  Both `Spotify.SessionManager` and `AppleMusic.SessionManager` register
  processes in `Setlistify.UserSessionRegistry` under a `{provider, user_id}`
  key. This module centralises the `via_tuple` and `lookup` logic so each
  provider doesn't duplicate it.
  """

  @registry Setlistify.UserSessionRegistry
  @call_timeout to_timeout(second: 5)

  @doc """
  Returns a `:via` tuple for registering or naming a process.

  ## Examples

      iex> Setlistify.SessionRegistry.via_tuple(:spotify, "user_1")
      {:via, Registry, {Setlistify.UserSessionRegistry, {:spotify, "user_1"}}}
  """
  @spec via_tuple(atom(), binary()) :: {:via, Registry, {module(), {atom(), binary()}}}
  def via_tuple(provider, user_id) do
    {:via, Registry, {@registry, {provider, user_id}}}
  end

  @doc """
  Looks up a session manager process by provider and user ID.

  Returns `{:ok, pid}` if found, `:error` otherwise.

  ## Examples

      iex> Setlistify.SessionRegistry.lookup(:spotify, "nonexistent")
      :error
  """
  @spec lookup(atom(), binary()) :: {:ok, pid()} | :error
  def lookup(provider, user_id) do
    case Registry.lookup(@registry, {provider, user_id}) do
      [{pid, _}] -> {:ok, pid}
      [] -> :error
    end
  end

  @doc """
  Calls a session manager process.

  A session process can be too busy to answer, or can stop between being looked
  up and replying. Both are returned as errors so they don't take down the caller.
  Crashes of the session process still propagate.
  """
  @spec call(pid(), term()) :: term() | {:error, :not_found | :timeout}
  def call(pid, message) do
    GenServer.call(pid, message, Application.get_env(:setlistify, :session_call_timeout, @call_timeout))
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, :timeout}
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal, :shutdown] -> {:error, :not_found}
    :exit, {{:shutdown, _}, {GenServer, :call, _}} -> {:error, :not_found}
  end
end
