defmodule Setlistify.Spotify.SessionManager do
  @moduledoc """
  GenServer that manages Spotify user sessions including tokens and user data.

  The SessionManager is responsible for:
  - Storing and managing UserSession data (tokens, user info)
  - Automatically refreshing tokens before they expire, without blocking readers:
    the request runs in a supervised task and the current session is served meanwhile
  - Broadcasting token refresh events via PubSub
  - Providing a centralized access point for session data

  ## Architecture Diagram

  ```mermaid
  graph TB
    subgraph "Session Management"
      SS[SessionSupervisor]
      SM1[SessionManager<br/>User 1]
      SM2[SessionManager<br/>User 2]
      SM3[SessionManager<br/>User N]
      REG[(UserSessionRegistry)]
    end

    subgraph "Web Layer"
      LV1[LiveView 1]
      LV2[LiveView 2]
      CTRL[Controllers]
    end

    subgraph "External"
      SPOT[Spotify API]
    end

    SS -->|supervises| SM1
    SS -->|supervises| SM2
    SS -->|supervises| SM3

    SM1 -->|registers| REG
    SM2 -->|registers| REG
    SM3 -->|registers| REG

    LV1 -->|get_session| SM1
    LV2 -->|get_session| SM2
    CTRL -->|get_session| SM1

    SM1 -->|refresh_token| SPOT
    SM1 -->|broadcasts| PubSub

    PubSub -.->|token_refreshed| LV1
    PubSub -.->|token_refreshed| LV2
  ```

  ## Token Refresh Flow

  ```mermaid
  sequenceDiagram
    participant SM as SessionManager
    participant Timer
    participant Task as Refresh task
    participant API as Spotify API
    participant PS as PubSub
    participant LV as LiveView

    Note over SM: Token expires in 60 min
    SM->>Timer: Schedule refresh<br/>(55 min)
    Note over SM: Wait...
    Timer-->>SM: :refresh_token message
    SM->>Task: Start (unless one is running)
    Task->>API: POST /api/token<br/>(refresh_token)
    API-->>Task: New tokens
    Task-->>SM: New tokens
    SM->>SM: Update state
    SM->>Timer: Schedule next refresh
    SM->>PS: broadcast(:token_refreshed)
    PS-->>LV: {:token_refreshed, session}
    LV->>LV: Update socket assigns
  ```

  ## Usage Example

  ```elixir
  # Start a new session
  {:ok, pid} = SessionManager.start_link({user_id, user_session})

  # Get current session data
  {:ok, session} = SessionManager.get_session(user_id)

  # Manually refresh (usually automatic)
  {:ok, new_session} = SessionManager.refresh_session(user_id)
  ```
  """

  @behaviour Setlistify.UserSessionManager

  # Sessions are never restarted by the supervisor: a restart would bring back the
  # original, stale tokens, and repeated restarts would exceed the restart limit of the
  # supervisor all users share. The restore plugs rebuild a session from the cookie.
  use GenServer, restart: :temporary

  alias Setlistify.SessionRegistry
  alias Setlistify.Spotify.API
  alias Setlistify.Spotify.UserSession

  require Logger
  require OpenTelemetry.Tracer

  # Refresh token 5 minutes before expiration
  @refresh_buffer 5 * 60

  # Wait before retrying a scheduled refresh that failed for a temporary reason
  @retry_after 60

  @task_supervisor Setlistify.TokenRefreshSupervisor

  # Client API

  @impl Setlistify.UserSessionManager
  def start_link({user_id, initial_tokens_or_session}) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.start_link" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", user_id},
        {"enduser.id", user_id},
        {"session.operation", "start"}
      ])

      name = SessionRegistry.via_tuple(:spotify, user_id)

      case GenServer.start_link(__MODULE__, {user_id, initial_tokens_or_session}, name: name) do
        {:ok, pid} = result ->
          Logger.info("Session manager started", %{user_id: user_id, pid: inspect(pid)})
          OpenTelemetry.Tracer.set_status(:ok, "")
          result

        {:error, reason} = error ->
          Logger.error("Failed to start session manager", %{user_id: user_id, error: reason})

          OpenTelemetry.Tracer.set_status(
            :error,
            "Failed to start session manager: #{inspect(reason)}"
          )

          error
      end
    end
  end

  @spec get_token(binary()) :: {:ok, binary()} | {:error, :not_found | :timeout}
  def get_token(user_id) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.get_token" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", user_id},
        {"enduser.id", user_id},
        {"session.operation", "get_token"}
      ])

      case SessionRegistry.lookup(:spotify, user_id) do
        {:ok, pid} ->
          result = SessionRegistry.call(pid, :get_token)

          case result do
            {:ok, _token} ->
              OpenTelemetry.Tracer.set_status(:ok, "")
              result

            {:error, reason} ->
              OpenTelemetry.Tracer.set_status(:error, "Failed to get token: #{inspect(reason)}")
              result
          end

        :error ->
          OpenTelemetry.Tracer.set_status(:error, "Session not found")
          {:error, :not_found}
      end
    end
  end

  @doc """
  Refreshes the token for a specific user and returns the updated UserSession.
  """
  @spec refresh_session(binary()) :: {:ok, UserSession.t()} | {:error, term()}
  def refresh_session(user_id) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.refresh_session" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", user_id},
        {"enduser.id", user_id},
        {"session.operation", "refresh"}
      ])

      case SessionRegistry.lookup(:spotify, user_id) do
        {:ok, pid} ->
          result = SessionRegistry.call(pid, :refresh_session)

          case result do
            {:ok, _session} ->
              Logger.info("Session refreshed", %{user_id: user_id})
              OpenTelemetry.Tracer.set_status(:ok, "")
              OpenTelemetry.Tracer.set_attribute("session.refreshed", true)
              result

            {:error, reason} ->
              Logger.error("Session refresh failed", %{user_id: user_id, error: reason})

              OpenTelemetry.Tracer.set_status(
                :error,
                "Session refresh failed: #{inspect(reason)}"
              )

              result
          end

        :error ->
          OpenTelemetry.Tracer.set_status(:error, "Session not found")
          {:error, :not_found}
      end
    end
  end

  @impl Setlistify.UserSessionManager
  def get_session(user_id) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.get_session" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", user_id},
        {"enduser.id", user_id},
        {"session.operation", "get"}
      ])

      case SessionRegistry.lookup(:spotify, user_id) do
        {:ok, pid} ->
          result = SessionRegistry.call(pid, :get_session)

          case result do
            {:ok, _session} ->
              OpenTelemetry.Tracer.set_status(:ok, "")
              result

            {:error, reason} ->
              OpenTelemetry.Tracer.set_status(:error, "Failed to get session: #{inspect(reason)}")
              result
          end

        :error ->
          OpenTelemetry.Tracer.set_status(:error, "Session not found")
          {:error, :not_found}
      end
    end
  end

  @impl Setlistify.UserSessionManager
  def stop(user_id) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.stop" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", user_id},
        {"enduser.id", user_id},
        {"session.operation", "stop"}
      ])

      case SessionRegistry.lookup(:spotify, user_id) do
        {:ok, pid} ->
          result = GenServer.stop(pid, :normal)
          Logger.info("Session manager stopped", %{user_id: user_id})
          OpenTelemetry.Tracer.set_status(:ok, "")
          result

        :error ->
          OpenTelemetry.Tracer.set_status(:error, "Session not found")
          {:error, :not_found}
      end
    end
  end

  # Server Callbacks
  #
  # State is the current session, the refresh timer, and the refresh in flight
  # (nil, or its task ref, the callers waiting on it, and whether the timer asked for it).

  @impl true
  def init({user_id, %UserSession{} = session}) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.init" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", user_id},
        {"enduser.id", user_id},
        {"genserver.operation", "init"}
      ])

      # Use the passed user_id to ensure consistency with Registry key
      state = %{session: %{session | user_id: user_id}, timer: nil, refresh: nil}
      OpenTelemetry.Tracer.set_status(:ok, "")
      {:ok, state, {:continue, :schedule_refresh}}
    end
  end

  @impl true
  def handle_continue(:schedule_refresh, state) do
    {:noreply, schedule_refresh(state, state.session.expires_at - timestamp() - @refresh_buffer)}
  end

  @impl true
  def handle_call(:get_token, _from, %{session: session} = state) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.handle_call.get_token" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", session.user_id},
        {"enduser.id", session.user_id},
        {"genserver.operation", "handle_call"},
        {"genserver.message", "get_token"}
      ])

      OpenTelemetry.Tracer.set_status(:ok, "")
      {:reply, {:ok, session.access_token}, state}
    end
  end

  @impl true
  def handle_call(:get_session, _from, %{session: session} = state) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.handle_call.get_session" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", session.user_id},
        {"enduser.id", session.user_id},
        {"genserver.operation", "handle_call"},
        {"genserver.message", "get_session"}
      ])

      OpenTelemetry.Tracer.set_status(:ok, "")
      {:reply, {:ok, session}, state}
    end
  end

  @impl true
  def handle_call(:refresh_session, from, %{session: session} = state) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.handle_call.refresh_session" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", session.user_id},
        {"enduser.id", session.user_id},
        {"genserver.operation", "handle_call"},
        {"genserver.message", "refresh_session"}
      ])

      state = ensure_refreshing(state)
      {:noreply, update_in(state.refresh.waiters, &[from | &1])}
    end
  end

  @impl true
  def handle_info(:refresh_token, %{session: session} = state) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.handle_info.refresh_token" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", session.user_id},
        {"enduser.id", session.user_id},
        {"genserver.operation", "handle_info"},
        {"genserver.message", "refresh_token"},
        {"session.scheduled_refresh", true}
      ])

      state = ensure_refreshing(state)
      {:noreply, put_in(state.refresh.scheduled?, true)}
    end
  end

  @impl true
  def handle_info({ref, result}, %{refresh: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    finish_refresh(result, state)
  end

  # The task catches its own exceptions, so this means it was killed from outside
  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{refresh: %{ref: ref}} = state) do
    Logger.error("Token refresh crashed", %{user_id: state.session.user_id})
    finish_refresh({:error, :refresh_failed}, state)
  end

  # Helper functions

  @doc """
  Looks up a token manager process by user ID.
  Returns {:ok, pid} if found, :error otherwise.
  """
  def lookup(user_id), do: SessionRegistry.lookup(:spotify, user_id)

  defp schedule_refresh(state, after_seconds) when after_seconds > 0 do
    %{state | timer: Process.send_after(self(), :refresh_token, to_timeout(second: after_seconds))}
  end

  defp schedule_refresh(state, _) do
    Process.send(self(), :refresh_token, [])
    %{state | timer: nil}
  end

  defp reschedule_refresh(state, after_seconds) do
    if state.timer, do: Process.cancel_timer(state.timer)

    # The timer may have fired already, leaving its message queued
    receive do
      :refresh_token -> :ok
    after
      0 -> :ok
    end

    schedule_refresh(state, after_seconds)
  end

  defp timestamp, do: System.system_time(:second)

  # Only one refresh runs at a time. Later requests share its result.
  defp ensure_refreshing(%{refresh: nil, session: session} = state) do
    %{user_id: user_id, refresh_token: refresh_token} = session
    otel_ctx = OpenTelemetry.Ctx.get_current()

    %Task{ref: ref} =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        OpenTelemetry.Ctx.attach(otel_ctx)
        request_new_tokens(user_id, refresh_token)
      end)

    %{state | refresh: %{ref: ref, waiters: [], scheduled?: false}}
  end

  defp ensure_refreshing(state), do: state

  # Runs in the task. Exceptions are caught here because a task crash report would
  # include the reason and stacktrace, which can contain tokens.
  defp request_new_tokens(user_id, refresh_token) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.SessionManager.do_refresh_token" do
      OpenTelemetry.Tracer.set_attributes([
        {"user.id", user_id},
        {"enduser.id", user_id},
        {"session.operation", "token_refresh"}
      ])

      case API.refresh_token(refresh_token) do
        {:ok, new_tokens} = result ->
          OpenTelemetry.Tracer.set_attributes([
            {"session.token.expires_in", new_tokens.expires_in},
            {"session.token.refreshed", true}
          ])

          OpenTelemetry.Tracer.add_event("token_refreshed", %{
            "user.id" => user_id,
            "expires_in" => new_tokens.expires_in
          })

          OpenTelemetry.Tracer.set_status(:ok, "")
          result

        {:error, reason} = error ->
          OpenTelemetry.Tracer.set_status(:error, "Token refresh failed: #{inspect(reason)}")

          OpenTelemetry.Tracer.add_event("token_refresh_failed", %{
            "user.id" => user_id,
            "error" => inspect(reason)
          })

          error
      end
    end
  catch
    kind, reason ->
      type = if is_exception(reason), do: inspect(reason.__struct__), else: inspect(kind)
      Logger.error("Token refresh crashed: #{type}", %{user_id: user_id})
      {:error, :refresh_failed}
  end

  defp finish_refresh({:ok, new_tokens}, %{refresh: refresh} = state) do
    session = %{struct(state.session, new_tokens) | expires_at: timestamp() + new_tokens.expires_in}
    state = reschedule_refresh(%{state | session: session, refresh: nil}, new_tokens.expires_in - @refresh_buffer)

    # Broadcast token refresh event to interested LiveViews
    broadcast_token_refreshed(session)
    reply_all(refresh.waiters, {:ok, session})

    {:noreply, state}
  end

  defp finish_refresh({:error, reason} = error, %{refresh: refresh} = state) do
    if refresh.scheduled? do
      Logger.error("Scheduled token refresh failed", %{user_id: state.session.user_id, error: reason})
    end

    reply_all(refresh.waiters, error)
    state = %{state | refresh: nil}

    # Only a rejected refresh token is final. Other failures may be temporary.
    cond do
      reason == :invalid_token -> {:stop, :normal, state}
      refresh.scheduled? -> {:noreply, reschedule_refresh(state, @retry_after)}
      true -> {:noreply, state}
    end
  end

  defp reply_all(waiters, reply), do: Enum.each(waiters, &GenServer.reply(&1, reply))

  defp broadcast_token_refreshed(session) do
    Phoenix.PubSub.broadcast(Setlistify.PubSub, "user:#{session.user_id}", {:token_refreshed, session})
  end
end
