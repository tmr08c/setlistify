defmodule Setlistify.Spotify.SessionManagerRefreshTest do
  use Setlistify.DataCase, async: true

  import ExUnit.CaptureLog
  import Hammox

  alias Setlistify.Spotify.API.MockClient
  alias Setlistify.Spotify.SessionManager
  alias Setlistify.Spotify.SessionSupervisor
  alias Setlistify.Spotify.UserSession

  setup :verify_on_exit!

  @tokens %{access_token: "new_access", refresh_token: "new_refresh", expires_in: 3600}

  setup do
    user_id = unique_user_id()

    session = %UserSession{
      access_token: "old_access",
      refresh_token: "secret_refresh",
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: "test_user"
    }

    {:ok, pid} = SessionSupervisor.start_user_token(user_id, session)
    on_exit(fn -> DynamicSupervisor.terminate_child(Setlistify.UserSessionSupervisor, pid) end)
    Process.monitor(pid)
    Phoenix.PubSub.subscribe(Setlistify.PubSub, "user:#{user_id}")

    %{user_id: user_id, pid: pid, session: session}
  end

  defp expect_slow_refresh(pid) do
    test_pid = self()

    expect(MockClient, :refresh_token, fn "secret_refresh" ->
      send(test_pid, {:refreshing, self()})

      receive do
        {:finish, result} -> result
        {:raise, message} -> raise message
      end
    end)

    allow(MockClient, self(), pid)
  end

  defp start_refresh_callers(pid, user_id, count) do
    :erlang.trace(pid, true, [:receive])
    callers = for _ <- 1..count, do: Task.async(fn -> SessionManager.refresh_session(user_id) end)

    for _ <- 1..count do
      assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, :refresh_session}}
    end

    :erlang.trace(pid, false, [:receive])
    callers
  end

  defp scheduled_in(pid) do
    %{timer: timer} = :sys.get_state(pid)
    div(Process.read_timer(timer), 1000)
  end

  test "answers with the current session while a refresh is running, then with the new one", context do
    %{pid: pid, user_id: user_id, session: session} = context
    expect_slow_refresh(pid)
    send(pid, :refresh_token)
    assert_receive {:refreshing, request}

    assert {:ok, ^session} = SessionManager.get_session(user_id)
    assert {:ok, "old_access"} = SessionManager.get_token(user_id)

    send(request, {:finish, {:ok, @tokens}})

    assert_receive {:token_refreshed, %UserSession{access_token: "new_access"} = refreshed}
    assert {:ok, ^refreshed} = SessionManager.get_session(user_id)
    assert refreshed.refresh_token == "new_refresh"
    assert refreshed.username == "test_user"
    assert_in_delta refreshed.expires_at, System.system_time(:second) + 3600, 5
    assert_in_delta scheduled_in(pid), 3300, 5
  end

  test "concurrent and scheduled refreshes share one request", %{pid: pid, user_id: user_id} do
    expect_slow_refresh(pid)
    callers = start_refresh_callers(pid, user_id, 3)
    send(pid, :refresh_token)
    assert_receive {:refreshing, request}
    assert {:ok, _} = SessionManager.get_session(user_id)

    send(request, {:finish, {:ok, @tokens}})

    for caller <- callers do
      assert {:ok, %UserSession{access_token: "new_access"}} = Task.await(caller)
    end

    assert_receive {:token_refreshed, _}
    refute_receive {:token_refreshed, _}, 50
    refute_received {:refreshing, _}
  end

  test "a successful refresh replaces the scheduled one", %{pid: pid, user_id: user_id} do
    %{timer: old_timer} = :sys.get_state(pid)
    expect_slow_refresh(pid)
    [caller] = start_refresh_callers(pid, user_id, 1)
    assert_receive {:refreshing, request}

    send(request, {:finish, {:ok, @tokens}})
    assert {:ok, _} = Task.await(caller)

    assert Process.read_timer(old_timer) == false
  end

  test "a rejected refresh token is returned to every caller and ends the session", %{pid: pid, user_id: user_id} do
    expect_slow_refresh(pid)
    callers = start_refresh_callers(pid, user_id, 2)
    assert_receive {:refreshing, request}

    capture_log(fn ->
      send(request, {:finish, {:error, :invalid_token}})

      for caller <- callers, do: assert({:error, :invalid_token} = Task.await(caller))
      assert_receive {:DOWN, _, :process, ^pid, :normal}
    end)
  end

  test "a temporary failure keeps the session and retries a scheduled refresh", context do
    %{pid: pid, user_id: user_id, session: session} = context
    expect_slow_refresh(pid)
    send(pid, :refresh_token)
    [caller] = start_refresh_callers(pid, user_id, 1)
    assert_receive {:refreshing, request}

    reason = {:ok, %Req.Response{status: 503}}

    capture_log(fn ->
      send(request, {:finish, {:error, reason}})
      assert {:error, ^reason} = Task.await(caller)
    end)

    assert {:ok, ^session} = SessionManager.get_session(user_id)
    assert_in_delta scheduled_in(pid), 60, 2
    refute_received {:token_refreshed, _}
  end

  test "a scheduled refresh that comes due as another fails waits for the retry", %{pid: pid} do
    test_pid = self()
    expect_slow_refresh(pid)
    send(pid, :refresh_token)
    assert_receive {:refreshing, request}

    stub(MockClient, :refresh_token, fn _ ->
      send(test_pid, :second_request)
      {:error, :unavailable}
    end)

    :sys.suspend(pid)
    :erlang.trace(pid, true, [:receive])
    send(request, {:finish, {:error, :unavailable}})
    assert_receive {:trace, ^pid, :receive, {_ref, {:error, :unavailable}}}
    send(pid, :refresh_token)
    :erlang.trace(pid, false, [:receive])

    capture_log(fn ->
      :sys.resume(pid)
      assert_in_delta scheduled_in(pid), 60, 2
      refute_receive :second_request, 50
    end)
  end

  test "a crashing refresh keeps the session and does not log the reason", context do
    %{pid: pid, user_id: user_id, session: session} = context
    expect_slow_refresh(pid)
    send(pid, :refresh_token)
    [caller] = start_refresh_callers(pid, user_id, 1)
    assert_receive {:refreshing, request}

    log =
      capture_log(fn ->
        monitor = Process.monitor(request)
        send(request, {:raise, "boom secret_refresh"})
        assert {:error, :refresh_failed} = Task.await(caller)
        assert_receive {:DOWN, ^monitor, _, _, _}
      end)

    assert log =~ "Token refresh crashed"
    refute log =~ "secret_refresh"
    assert {:ok, ^session} = SessionManager.get_session(user_id)
    assert_in_delta scheduled_in(pid), 60, 2
  end

  test "a killed refresh keeps the session and allows another one", %{pid: pid, user_id: user_id, session: session} do
    expect_slow_refresh(pid)
    [caller] = start_refresh_callers(pid, user_id, 1)
    assert_receive {:refreshing, request}

    capture_log(fn ->
      Process.exit(request, :kill)
      assert {:error, :refresh_failed} = Task.await(caller)
    end)

    assert {:ok, ^session} = SessionManager.get_session(user_id)

    expect(MockClient, :refresh_token, fn _ -> {:ok, @tokens} end)
    assert {:ok, %UserSession{access_token: "new_access"}} = SessionManager.refresh_session(user_id)
  end

  test "a session stopped during a refresh neither broadcasts nor logs errors", %{pid: pid, user_id: user_id} do
    expect_slow_refresh(pid)
    send(pid, :refresh_token)
    assert_receive {:refreshing, request}

    log =
      capture_log(fn ->
        assert :ok = SessionManager.stop(user_id)
        monitor = Process.monitor(request)
        send(request, {:finish, {:ok, @tokens}})
        assert_receive {:DOWN, ^monitor, _, _, :normal}
      end)

    # A crash report would name the task. Other error logs may come from concurrent tests.
    refute log =~ inspect(request)
    refute_received {:token_refreshed, _}
  end
end
