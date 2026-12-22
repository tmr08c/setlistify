defmodule SetlistifyWeb.SessionCookieTest do
  @moduledoc """
  Drives the session through real `Set-Cookie` / `Cookie` headers.

  `init_test_session/2` bypasses the cookie store, so it is deliberately not used here.
  """
  use SetlistifyWeb.ConnCase, async: false

  import Hammox

  alias Phoenix.Socket.Transport
  alias Plug.Session.COOKIE
  alias Setlistify.AppleMusic
  alias Setlistify.Auth.TokenSalts
  alias Setlistify.Spotify.API.MockClient
  alias Setlistify.Spotify.SessionSupervisor
  alias Setlistify.Spotify.UserSession

  @cookie "_setlistify_key"
  @refresh_token "fake-spotify-refresh-token"
  @user_token "fake-apple-music-user-token"

  setup :verify_on_exit!

  describe "cookie issued by the Spotify callback" do
    setup %{conn: conn} do
      user_id = "cookie_user_#{System.unique_integer([:positive])}"
      on_exit(fn -> SessionSupervisor.stop_user_token(user_id) end)

      conn = get(conn, ~p"/signin/spotify")
      state = get_session(conn, :oauth_state)

      expect(MockClient, :exchange_code, fn _code, _redirect_uri -> {:ok, user_session(user_id)} end)

      conn = get(conn, ~p"/oauth/callbacks/spotify?code=code&state=#{state}")

      %{conn: conn, user_id: user_id}
    end

    test "does not reveal the refresh token", %{conn: conn} do
      refute_reveals(set_cookie(conn), @refresh_token)
    end

    test "keeps the user signed in on the next request", %{conn: conn, user_id: user_id} do
      conn = get(conn, ~p"/")

      assert html_response(conn, 200) =~ "Signed in as #{user_id}"
      refute_reveals(conn.resp_body, @refresh_token)
    end

    test "restores the session once the token process is gone", %{conn: conn, user_id: user_id} do
      SessionSupervisor.stop_user_token(user_id)
      assert_unregistered({:spotify, user_id})

      expect(MockClient, :refresh_to_user_session, fn @refresh_token -> {:ok, user_session(user_id)} end)

      assert conn |> get(~p"/") |> html_response(200) =~ "Signed in as #{user_id}"
    end

    test "is readable by the LiveView socket", %{conn: conn, user_id: user_id} do
      conn = get(conn, ~p"/")
      csrf_token = csrf_token(html_response(conn, 200))

      assert %{"user_id" => ^user_id} =
               socket_session(conn.resp_cookies[@cookie] || conn.req_cookies[@cookie], csrf_token)
    end
  end

  describe "cookie issued by the Apple Music callback" do
    setup %{conn: conn} do
      conn = post(conn, "/oauth/callbacks/apple_music", %{"user_token" => @user_token, "storefront" => "us"})
      user_id = get_session(conn, :user_id)
      on_exit(fn -> AppleMusic.SessionSupervisor.stop_user_token(user_id) end)

      %{conn: conn, user_id: user_id}
    end

    test "does not reveal the user token", %{conn: conn} do
      refute_reveals(set_cookie(conn), @user_token)
    end

    test "restores the session once the token process is gone", %{conn: conn, user_id: user_id} do
      AppleMusic.SessionSupervisor.stop_user_token(user_id)
      assert_unregistered({:apple_music, user_id})

      conn = get(conn, ~p"/")

      assert html_response(conn, 200) =~ "Signed in with Apple Music"
      assert {:ok, %{user_token: @user_token}} = AppleMusic.SessionManager.get_session(user_id)
    end
  end

  describe "signed-only cookie from before the cookie was encrypted" do
    setup %{conn: conn} do
      # In another process: Plug.CSRFProtection keeps the token in the process
      # dictionary, and the requests below run in this one
      {csrf_token, csrf_state} =
        fn -> {Plug.CSRFProtection.get_csrf_token(), Plug.CSRFProtection.dump_state()} end
        |> Task.async()
        |> Task.await()

      cookie = signed_only_cookie(csrf_state)

      %{conn: put_req_cookie(conn, @cookie, cookie), cookie: cookie, csrf_token: csrf_token}
    end

    test "renders an ordinary page signed out and replaces the cookie", %{conn: conn, cookie: old_cookie} do
      conn = get(conn, ~p"/")

      refute html_response(conn, 200) =~ "Signed in"
      assert get_session(conn, :user_id) == nil
      assert set_cookie(conn) != old_cookie

      refute conn |> get(~p"/") |> html_response(200) =~ "Signed in"
    end

    test "redirects /playlists to a signed-out home page", %{conn: conn} do
      conn = get(conn, ~p"/playlists")
      assert redirected_to(conn) == "/?redirect_to=/playlists"

      conn = get(conn, redirected_to(conn))
      refute html_response(conn, 200) =~ "Signed in"
    end

    test "gives the LiveView socket no session until the page is reloaded", context do
      %{conn: conn, cookie: old_cookie, csrf_token: old_csrf_token} = context

      assert socket_session(old_cookie, old_csrf_token) == nil

      conn = get(conn, ~p"/")
      csrf_token = csrf_token(html_response(conn, 200))

      assert %{"_csrf_token" => _} = socket_session(set_cookie(conn), csrf_token)
    end
  end

  defp user_session(user_id) do
    %UserSession{
      access_token: "fake-access-token",
      refresh_token: @refresh_token,
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: user_id
    }
  end

  defp signed_only_cookie(csrf_state) do
    opts = COOKIE.init(signing_salt: "/Y6/mmPH")
    conn = %{build_conn() | secret_key_base: SetlistifyWeb.Endpoint.config(:secret_key_base)}
    refresh_token = Phoenix.Token.sign(SetlistifyWeb.Endpoint, TokenSalts.spotify_refresh_token(), @refresh_token)

    session = %{
      "_csrf_token" => csrf_state,
      "auth_provider" => "spotify",
      "user_id" => "old_cookie_user",
      "refresh_token" => refresh_token
    }

    COOKIE.put(conn, nil, session, opts)
  end

  defp set_cookie(conn), do: Map.fetch!(conn.resp_cookies, @cookie).value

  defp csrf_token(html) do
    [token] =
      html |> LazyHTML.from_document() |> LazyHTML.query("meta[name='csrf-token']") |> LazyHTML.attribute("content")

    token
  end

  # The same lookup the websocket transport runs, using the endpoint's own socket config
  defp socket_session(%{value: cookie}, csrf_token), do: socket_session(cookie, csrf_token)

  defp socket_session(cookie, csrf_token) do
    {"/live", _socket, opts} = List.keyfind(SetlistifyWeb.Endpoint.__sockets__(), "/live", 0)
    config = Transport.load_config(opts[:websocket])

    :get
    |> Phoenix.ConnTest.build_conn("/live/websocket", %{"_csrf_token" => csrf_token})
    |> put_req_cookie(@cookie, cookie)
    |> fetch_query_params()
    |> Transport.connect_info(SetlistifyWeb.Endpoint, config[:connect_info])
    |> Map.fetch!(:session)
  end

  # Decodes every base64 run, recursively, so nested signed tokens are inspected too
  defp refute_reveals(data, secret) do
    refute data =~ secret, "found the secret in: #{inspect(data)}"

    for [run] <- Regex.scan(~r/[A-Za-z0-9+\/_\-]{8,}/, data),
        part <- String.split(run, "/"),
        candidate <- Enum.uniq([run, part]),
        {:ok, decoded} <- [decode64(candidate)] do
      refute_reveals(decoded, secret)
    end
  end

  defp decode64(string) do
    with :error <- Base.url_decode64(string, padding: false) do
      Base.decode64(string, padding: false)
    end
  end

  defp assert_unregistered(key, attempts \\ 100) do
    case Registry.lookup(Setlistify.UserSessionRegistry, key) do
      [] ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(10)
        assert_unregistered(key, attempts - 1)

      _ ->
        flunk("#{inspect(key)} is still registered")
    end
  end
end
