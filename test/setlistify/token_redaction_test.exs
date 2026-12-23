defmodule Setlistify.TokenRedactionTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Hammox

  alias Elixir.Spotify.API.Types.TokenResponse
  alias Setlistify.AppleMusic
  alias Setlistify.Spotify
  alias Setlistify.Spotify.API.ExternalClient
  alias Setlistify.Spotify.API.MockClient

  @secrets ["FAKE-ACCESS", "FAKE-REFRESH", "FAKE-APPLE"]

  setup :set_mox_global

  defp spotify_session(user_id) do
    %Spotify.UserSession{
      access_token: "FAKE-ACCESS",
      refresh_token: "FAKE-REFRESH",
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: "Test User"
    }
  end

  defp apple_session(user_id) do
    %AppleMusic.UserSession{user_token: "FAKE-APPLE", user_id: user_id, storefront: "us"}
  end

  defp refute_secrets(output) do
    for secret <- @secrets, do: refute(output =~ secret)
  end

  describe "inspect/1" do
    test "hides tokens in session structs and the token response" do
      for session <- [spotify_session("user-inspect"), apple_session("user-inspect")] do
        output = inspect(session)

        refute_secrets(output)
        assert output =~ "user-inspect"
      end

      response = %TokenResponse{access_token: "FAKE-ACCESS", refresh_token: "FAKE-REFRESH", expires_in: 3600}

      refute_secrets(inspect(response))
    end

    test "a token response missing a field does not report the other fields" do
      error =
        assert_raise KeyError, fn ->
          TokenResponse.from_json!(%{"access_token" => "FAKE-ACCESS", "refresh_token" => "FAKE-REFRESH"})
        end

      message = Exception.message(error)
      refute_secrets(message)
      assert message =~ "expires_in"
    end
  end

  describe "session manager state" do
    test "hides Spotify tokens after a refresh" do
      user_id = "user-refresh"

      stub(MockClient, :refresh_token, fn _ ->
        {:ok, %{access_token: "FAKE-ACCESS-2", refresh_token: "FAKE-REFRESH-2", expires_in: 3600}}
      end)

      {:ok, pid} = Spotify.SessionManager.start_link({user_id, spotify_session(user_id)})
      {:ok, _session} = Spotify.SessionManager.refresh_session(user_id)

      state = inspect(:sys.get_state(pid))

      refute_secrets(state)
      assert state =~ user_id
    end
  end

  describe "Spotify API client" do
    test "does not log the access token" do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      Req.Test.stub(MySpotifyStub, fn conn -> Req.Test.json(conn, %{"tracks" => %{"items" => []}}) end)

      log = capture_log(fn -> ExternalClient.search_for_track(spotify_session("u"), "artist", "song") end)

      refute_secrets(log)
    end
  end
end
