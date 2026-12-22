defmodule SetlistifyWeb.SessionUnavailableTest do
  # Not async: shortens the session call timeout for the whole application and uses
  # global mocks so the session process can reach them.
  use SetlistifyWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Hammox

  alias Setlistify.AppleMusic
  alias Setlistify.Auth.TokenSalts
  alias Setlistify.Spotify.API.MockClient
  alias Setlistify.Spotify.SessionManager
  alias Setlistify.Spotify.SessionSupervisor
  alias Setlistify.Spotify.UserSession

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    on_exit(fn -> Application.delete_env(:setlistify, :session_call_timeout) end)

    user_id = unique_user_id()

    session = %UserSession{
      access_token: "access_token",
      refresh_token: "refresh_token",
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: "test_user"
    }

    {:ok, pid} = SessionSupervisor.start_user_token(user_id, session)

    %{user_id: user_id, pid: pid}
  end

  describe "while Spotify is slow to refresh" do
    test "a page load is signed in without waiting", %{conn: conn, user_id: user_id, pid: pid} do
      request = start_slow_refresh(pid)

      conn =
        conn
        |> init_test_session(%{auth_provider: "spotify", user_id: user_id})
        |> get(~p"/")

      assert html_response(conn, 200)
      assert conn.assigns.current_scope.user_session.access_token == "access_token"
      refute Phoenix.Flash.get(conn.assigns.flash, :error)

      tokens = %{access_token: "new_access_token", refresh_token: "refresh_token", expires_in: 3600}
      send(request, {:finish, {:ok, tokens}})
    end
  end

  describe "while the Spotify session is too busy to answer" do
    setup %{pid: pid} do
      :sys.suspend(pid)
      Application.put_env(:setlistify, :session_call_timeout, 50)

      on_exit(fn -> DynamicSupervisor.terminate_child(Setlistify.UserSessionSupervisor, pid) end)
    end

    test "client functions return a timeout", %{user_id: user_id} do
      assert {:error, :timeout} = SessionManager.get_session(user_id)
      assert {:error, :timeout} = SessionManager.get_token(user_id)
      capture_log(fn -> assert {:error, :timeout} = SessionManager.refresh_session(user_id) end)
    end

    test "a page load succeeds, signed out for now, and keeps the login cookie", %{conn: conn, user_id: user_id} do
      encrypted_token =
        Phoenix.Token.sign(SetlistifyWeb.Endpoint, TokenSalts.spotify_refresh_token(), "refresh_token")

      conn =
        conn
        |> init_test_session(%{auth_provider: "spotify", user_id: user_id, refresh_token: encrypted_token})
        |> get(~p"/")

      assert html_response(conn, 200)
      assert conn.assigns.current_scope.user_session == nil
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "reach Spotify"
      assert get_session(conn, :user_id) == user_id
      assert get_session(conn, :refresh_token) == encrypted_token
    end

    test "a protected page redirects instead of raising", %{conn: conn, user_id: user_id} do
      conn =
        conn
        |> init_test_session(%{auth_provider: "spotify", user_id: user_id})
        |> get(~p"/playlists")

      assert redirected_to(conn) =~ "/"
      assert get_session(conn, :user_id) == user_id
    end
  end

  describe "when the Spotify session ends while a caller waits" do
    test "get_session returns not found after a rejected refresh token", %{user_id: user_id, pid: pid} do
      request = start_slow_refresh(pid)

      capture_log(fn ->
        # Queue the rejection ahead of the caller
        :sys.suspend(pid)
        send(request, {:finish, {:error, :invalid_token}})
        await_queued_messages(pid, 1)
        caller = Task.async(fn -> SessionManager.get_session(user_id) end)
        await_queued_messages(pid, 2)
        :sys.resume(pid)

        assert {:error, :not_found} = Task.await(caller)
      end)
    end

    for reason <- [:shutdown, {:shutdown, :closed}] do
      test "get_session returns not found when stopped with #{inspect(reason)}", %{user_id: user_id, pid: pid} do
        :sys.suspend(pid)
        caller = Task.async(fn -> SessionManager.get_session(user_id) end)
        await_queued_call(pid)

        GenServer.stop(pid, unquote(Macro.escape(reason)))

        assert {:error, :not_found} = Task.await(caller)
      end
    end

    test "a crash still reaches the caller", %{user_id: user_id, pid: pid} do
      :sys.suspend(pid)
      Process.flag(:trap_exit, true)
      caller = Task.async(fn -> SessionManager.get_session(user_id) end)
      await_queued_call(pid)

      capture_log(fn ->
        GenServer.stop(pid, {%RuntimeError{message: "boom"}, []})
        assert {:exit, {{%RuntimeError{}, _}, _}} = Task.yield(caller)
      end)
    end
  end

  describe "Apple Music session" do
    setup do
      user_id = unique_user_id()
      session = %AppleMusic.UserSession{user_id: user_id, user_token: "user_token", storefront: "us"}
      {:ok, pid} = AppleMusic.SessionSupervisor.start_user_token(user_id, session)
      :sys.suspend(pid)
      on_exit(fn -> DynamicSupervisor.terminate_child(Setlistify.UserSessionSupervisor, pid) end)

      %{apple_user_id: user_id, apple_pid: pid}
    end

    test "a page load succeeds and keeps the login cookie when busy", %{conn: conn, apple_user_id: user_id} do
      Application.put_env(:setlistify, :session_call_timeout, 50)

      assert {:error, :timeout} = AppleMusic.SessionManager.get_session(user_id)

      conn =
        conn
        |> init_test_session(%{auth_provider: "apple_music", user_id: user_id})
        |> get(~p"/")

      assert html_response(conn, 200)
      assert conn.assigns.current_scope.user_session == nil
      assert get_session(conn, :user_id) == user_id
    end

    test "get_session returns not found when the process ends", %{apple_user_id: user_id, apple_pid: pid} do
      caller = Task.async(fn -> AppleMusic.SessionManager.get_session(user_id) end)
      await_queued_call(pid)

      GenServer.stop(pid)

      assert {:error, :not_found} = Task.await(caller)
    end
  end

  # Starts a refresh whose request stays open until told how it ends.
  defp start_slow_refresh(pid) do
    test_pid = self()

    stub(MockClient, :refresh_token, fn _ ->
      send(test_pid, {:refreshing, self()})

      receive do
        {:finish, result} -> result
      end
    end)

    send(pid, :refresh_token)
    assert_receive {:refreshing, request}
    request
  end

  defp await_queued_call(pid), do: await_queued_messages(pid, 1)

  defp await_queued_messages(pid, count) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, length} when length >= count ->
        :ok

      _ ->
        Process.sleep(1)
        await_queued_messages(pid, count)
    end
  end
end
