defmodule SetlistifyWeb.SessionCookieTest do
  # Uses real Set-Cookie / Cookie headers: init_test_session/2 bypasses the cookie store
  use SetlistifyWeb.ConnCase, async: false

  import Hammox
  import Setlistify.Test.RegistryHelpers

  alias Setlistify.AppleMusic
  alias Setlistify.Spotify.API.MockClient
  alias Setlistify.Spotify.SessionSupervisor
  alias Setlistify.Spotify.UserSession

  @refresh_token "fake-spotify-refresh-token"
  @user_token "fake-apple-music-user-token"

  setup :verify_on_exit!

  describe "cookie issued by the Spotify callback" do
    setup %{conn: conn} do
      user_id = unique_user_id()
      on_exit(fn -> SessionSupervisor.stop_user_token(user_id) end)

      conn = get(conn, ~p"/signin/spotify")
      state = get_session(conn, :oauth_state)

      expect(MockClient, :exchange_code, fn _code, _redirect_uri -> {:ok, user_session(user_id)} end)

      conn = get(conn, ~p"/oauth/callbacks/spotify?code=code&state=#{state}")

      %{conn: conn, user_id: user_id}
    end

    test "does not reveal the refresh token", %{conn: conn} do
      refute_reveals(conn.resp_cookies["_setlistify_key"].value, @refresh_token)
    end

    test "restores the session once the token process is gone", %{conn: conn, user_id: user_id} do
      SessionSupervisor.stop_user_token(user_id)
      refute_in_registry({:spotify, user_id}, max_attempts: 100, sleep_ms: 10)

      expect(MockClient, :refresh_to_user_session, fn @refresh_token -> {:ok, user_session(user_id)} end)

      assert conn |> get(~p"/") |> html_response(200) =~ "Signed in as #{user_id}"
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
      refute_reveals(conn.resp_cookies["_setlistify_key"].value, @user_token)
    end

    test "restores the session once the token process is gone", %{conn: conn, user_id: user_id} do
      AppleMusic.SessionSupervisor.stop_user_token(user_id)
      refute_in_registry({:apple_music, user_id}, max_attempts: 100, sleep_ms: 10)

      conn = get(conn, ~p"/")

      assert html_response(conn, 200) =~ "Signed in with Apple Music"
      assert {:ok, %{user_token: @user_token}} = AppleMusic.SessionManager.get_session(user_id)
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

  # Decodes every base64 segment, recursively, so nested signed tokens are inspected too
  defp refute_reveals(data, secret) do
    refute data =~ secret, "found the secret in: #{inspect(data)}"

    for part <- String.split(data, "."), {:ok, decoded} <- [Base.url_decode64(part, padding: false)] do
      refute_reveals(decoded, secret)
    end
  end
end
