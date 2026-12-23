defmodule Setlistify.Spotify.Api.ExternalClientTest do
  use Setlistify.DataCase, async: true

  import ExUnit.CaptureLog
  import Hammox

  alias Setlistify.Spotify.API.ExternalClient
  alias Setlistify.Spotify.API.MockClient
  alias Setlistify.Spotify.SessionSupervisor
  alias Setlistify.Spotify.UserSession

  @user_profile_user_id "myusername"

  @search_response fixture_dir()
                   |> Path.join("spotify_track_search_response.json")
                   |> File.read!()

  @create_playlist_response fixture_dir()
                            |> Path.join("spotify_create_playlist_response.json")
                            |> File.read!()

  @add_tracks_response fixture_dir()
                       |> Path.join("spotify_add_tracks_to_playlist_response.json")
                       |> File.read!()

  setup do
    Req.Test.verify_on_exit!()

    user_session = %UserSession{
      access_token: "token",
      refresh_token: "refresh_token",
      expires_at: System.system_time(:second) + 3600,
      user_id: @user_profile_user_id,
      username: "Test User"
    }

    {:ok, user_session: user_session}
  end

  describe "search_for_track/3" do
    test "returns the first matching track", %{user_session: user_session} do
      Req.Test.stub(MySpotifyStub, fn
        %{request_path: "/v1/search", method: "GET"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(JSON.decode!(@search_response)))
      end)

      result = ExternalClient.search_for_track(user_session, "Modest Mouse", "Lace Your Shoes")

      assert result.track_id =~ ~r"spotify:track:\w+"
    end

    test "returns nil if no tracks are found", %{user_session: user_session} do
      Req.Test.stub(MySpotifyStub, fn
        %{request_path: "/v1/search", method: "GET"} = conn ->
          response = %{"tracks" => %{"items" => []}}

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(response))
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert ExternalClient.search_for_track(user_session, "some artist", "some track") == nil
      end)
    end

    test "rejects results whose artist does not match the queried artist",
         %{user_session: user_session} do
      Req.Test.stub(MySpotifyStub, fn
        %{request_path: "/v1/search", method: "GET"} = conn ->
          Req.Test.json(conn, %{
            "tracks" => %{
              "items" => [
                %{
                  "uri" => "spotify:track:xyz",
                  "name" => "Still Don't Know My Name",
                  "artists" => [%{"name" => "Labrinth"}]
                }
              ]
            }
          })
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert ExternalClient.search_for_track(user_session, "Tim Kasher", "From the Hips") == nil
      end)
    end

    test "falls back to cover artist when performing artist returns no usable match",
         %{user_session: user_session} do
      Req.Test.expect(MySpotifyStub, fn %{request_path: "/v1/search", query_string: qs} = conn ->
        assert qs =~ "artist%3ATim+Kasher"
        Req.Test.json(conn, %{"tracks" => %{"items" => []}})
      end)

      Req.Test.expect(MySpotifyStub, fn %{request_path: "/v1/search", query_string: qs} = conn ->
        assert qs =~ "artist%3ACursive"

        Req.Test.json(conn, %{
          "tracks" => %{
            "items" => [
              %{
                "uri" => "spotify:track:cursive1",
                "name" => "Driftwood: A Fairy Tale",
                "artists" => [%{"name" => "Cursive"}]
              }
            ]
          }
        })
      end)

      assert %{track_id: "spotify:track:cursive1"} =
               ExternalClient.search_for_track(
                 user_session,
                 "Tim Kasher",
                 "Driftwood: A Fairy Tale",
                 "Cursive"
               )
    end

    test "returns nil when the cover artist fallback also returns a mismatched artist",
         %{user_session: user_session} do
      # Performing-artist search misses, cover-artist fallback fires but the
      # top-1 result is again from an unrelated artist — verify we don't slip
      # through and return the bad fallback result.
      Req.Test.expect(MySpotifyStub, fn %{request_path: "/v1/search", query_string: qs} = conn ->
        assert qs =~ "artist%3ATim+Kasher"
        Req.Test.json(conn, %{"tracks" => %{"items" => []}})
      end)

      Req.Test.expect(MySpotifyStub, fn %{request_path: "/v1/search", query_string: qs} = conn ->
        assert qs =~ "artist%3ACursive"

        Req.Test.json(conn, %{
          "tracks" => %{
            "items" => [
              %{
                "uri" => "spotify:track:bogus",
                "name" => "Driftwood",
                "artists" => [%{"name" => "Some Other Artist"}]
              }
            ]
          }
        })
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert ExternalClient.search_for_track(
                 user_session,
                 "Tim Kasher",
                 "Driftwood: A Fairy Tale",
                 "Cursive"
               ) == nil
      end)
    end

    test "propagates primary search error without attempting cover artist fallback",
         %{user_session: user_session} do
      # An unexpected non-2xx from the primary search should bubble up. The
      # cover_artist fallback should NOT fire — only one request is expected
      # (Spotify's with_token_refresh only retries on 401 with invalid_token,
      # so a 500 doesn't trigger a retry either) and it should query the
      # primary artist, not the cover artist.
      Req.Test.expect(MySpotifyStub, fn %{request_path: "/v1/search", query_string: qs} = conn ->
        assert qs =~ "artist%3ATim+Kasher"
        refute qs =~ "Cursive"
        Plug.Conn.send_resp(conn, 500, "Internal Server Error")
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unexpected_response} =
                 ExternalClient.search_for_track(
                   user_session,
                   "Tim Kasher",
                   "Driftwood: A Fairy Tale",
                   "Cursive"
                 )
      end)
    end

    test "uses performing artist first when it matches, without calling cover artist",
         %{user_session: user_session} do
      Req.Test.expect(MySpotifyStub, fn %{request_path: "/v1/search", query_string: qs} = conn ->
        assert qs =~ "artist%3ACursive"

        Req.Test.json(conn, %{
          "tracks" => %{
            "items" => [
              %{
                "uri" => "spotify:track:recluse",
                "name" => "The Recluse",
                "artists" => [%{"name" => "Cursive"}]
              }
            ]
          }
        })
      end)

      assert %{track_id: "spotify:track:recluse"} =
               ExternalClient.search_for_track(
                 user_session,
                 "Cursive",
                 "The Recluse",
                 "Some Other Band"
               )
    end
  end

  describe "create_playlist/3" do
    test "creates a new playlist", %{user_session: user_session} do
      # We now use the user_id from the UserSession directly
      Req.Test.stub(MySpotifyStub, fn
        %{request_path: "/v1/users/" <> rest, method: "POST"} = conn ->
          assert rest =~ ~r"^#{@user_profile_user_id}/playlists"

          # Assert the request payload is correct
          {:ok, body, _} = Plug.Conn.read_body(conn)

          assert JSON.decode!(body) == %{
                   "name" => "Test Playlist",
                   "description" => "Test Description",
                   "public" => false
                 }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(201, JSON.encode!(JSON.decode!(@create_playlist_response)))
      end)

      assert {:ok, playlist_response} =
               ExternalClient.create_playlist(user_session, "Test Playlist", "Test Description")

      assert playlist_response.id
      assert playlist_response.external_url =~ "open.spotify"
    end
  end

  describe "add_tracks_to_playlist/3" do
    test "adds tracks to a playlist", %{user_session: user_session} do
      track_uris = ["spotify:track:123", "spotify:track:456"]

      Req.Test.stub(MySpotifyStub, fn
        %{request_path: "/v1/playlists/" <> rest, method: "POST"} = conn ->
          assert rest =~ ~r"^playlist123/tracks"

          # Assert the request payload contains the track URIs
          {:ok, body, _} = Plug.Conn.read_body(conn)

          assert JSON.decode!(body) == %{
                   "uris" => track_uris
                 }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(201, JSON.encode!(JSON.decode!(@add_tracks_response)))
      end)

      assert {:ok, :tracks_added} =
               ExternalClient.add_tracks_to_playlist(user_session, "playlist123", track_uris)
    end

    test "handles empty track list gracefully", %{user_session: user_session} do
      assert {:ok, :no_tracks} =
               ExternalClient.add_tracks_to_playlist(user_session, "playlist123", [])
    end
  end

  describe "get_embed/1" do
    test "returns embedded HTML on successful response" do
      url = "https://open.spotify.com/playlist/123"
      html = "<iframe src='spotify:embed:123'></iframe>"

      Req.Test.stub(MySpotifyStub, fn conn ->
        response = %{"html" => html}
        Req.Test.json(conn, response)
      end)

      assert {:ok, ^html} = ExternalClient.get_embed(url)
    end

    test "returns error on non-200 response" do
      url = "https://open.spotify.com/playlist/123"

      Req.Test.stub(MySpotifyStub, fn conn ->
        Plug.Conn.send_resp(conn, 500, "Internal Server Error")
      end)

      assert {:error, :failed_to_fetch} = ExternalClient.get_embed(url)
    end

    test "returns error on invalid response body" do
      url = "https://open.spotify.com/playlist/123"

      Req.Test.stub(MySpotifyStub, fn conn ->
        response = %{"not_html" => "something else"}
        Req.Test.json(conn, response)
      end)

      assert {:error, :invalid_response} = ExternalClient.get_embed(url)
    end
  end

  # TODO: Pick up here: Working to make tests pass
  # Just got the success case to work, need to clean up logging
  # then need to find other places where manually refreshing or in diff where now
  # using this function, but mocking Req and not the function
  describe "refresh_token/1" do
    test "successfully refreshes token with new refresh token" do
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          # Verify content-type and form params
          assert "application/x-www-form-urlencoded" in Plug.Conn.get_req_header(
                   conn,
                   "content-type"
                 )

          {:ok, body, _} = Plug.Conn.read_body(conn)

          params = URI.decode_query(body)
          assert params["grant_type"] == "refresh_token"
          assert params["refresh_token"] == "old_refresh_token"
          assert params["client_id"]
          assert params["client_secret"]

          response = %{
            "access_token" => "new_access_token",
            "refresh_token" => "new_refresh_token",
            "expires_in" => 3600
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(response))
        end
      )

      assert {:ok, tokens} = ExternalClient.refresh_token("old_refresh_token")
      assert tokens.access_token == "new_access_token"
      assert tokens.refresh_token == "new_refresh_token"
      assert tokens.expires_in == 3600
    end

    test "successfully refreshes token keeping existing refresh token" do
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          # Verify form params
          {:ok, body, _} = Plug.Conn.read_body(conn)

          params = URI.decode_query(body)
          assert params["grant_type"] == "refresh_token"
          assert params["refresh_token"] == "old_refresh_token"
          assert params["client_id"]
          assert params["client_secret"]

          # This does **not** include the refresh token, so we expect to keep
          # using our old refresh token
          response = %{
            "access_token" => "new_access_token",
            "expires_in" => 3600
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(response))
        end
      )

      assert {:ok, tokens} = ExternalClient.refresh_token("old_refresh_token")
      assert tokens.access_token == "new_access_token"
      # Should keep old token when none provided
      assert tokens.refresh_token == "old_refresh_token"
      assert tokens.expires_in == 3600
    end

    @tag :capture_log
    test "returns error on invalid token" do
      Req.Test.expect(MySpotifyStub, fn conn -> Plug.Conn.send_resp(conn, 401, "Unauthorized") end)

      assert {:error, :invalid_token} = ExternalClient.refresh_token("invalid_token")
    end

    @tag :capture_log
    test "returns error on bad request" do
      Req.Test.expect(MySpotifyStub, fn conn -> Plug.Conn.send_resp(conn, 400, "Bad Request") end)

      assert {:error, :invalid_token} = ExternalClient.refresh_token("bad_token")
    end

    @tag :capture_log
    test "returns error on server error" do
      Req.Test.expect(MySpotifyStub, fn conn ->
        Plug.Conn.send_resp(conn, 500, "Internal Server Error")
      end)

      assert {:error, _} = ExternalClient.refresh_token("some_token")
    end

    test "returns an error without logging the token when expires_in is not an integer" do
      for extra <- [%{}, %{"expires_in" => "3600"}] do
        Req.Test.expect(MySpotifyStub, &Req.Test.json(&1, Map.put(extra, "access_token", "leaked_token")))

        log =
          capture_log(fn ->
            assert {:error, :invalid_response} = ExternalClient.refresh_token("some_token")
          end)

        assert log =~ "Token refresh returned an invalid response"
        refute log =~ "leaked_token"
      end
    end
  end

  describe "refresh_to_user_session/2" do
    test "successfully refreshes token and fetches user profile" do
      # Expect token refresh
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          assert conn.request_path == "/api/token"

          response = %{
            "access_token" => "new_access_token",
            "refresh_token" => "new_refresh_token",
            "expires_in" => 3600
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(response))
        end
      )

      # Expect user profile request
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          assert conn.request_path == "/v1/me"

          profile = %{
            "id" => "original_user_id",
            "display_name" => "Test User"
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(profile))
        end
      )

      assert {:ok, user_session} =
               ExternalClient.refresh_to_user_session("valid_refresh")

      assert user_session.access_token == "new_access_token"
      assert user_session.refresh_token == "new_refresh_token"
      assert user_session.user_id == "original_user_id"
      assert user_session.username == "Test User"
      assert user_session.expires_at > System.system_time(:second)
    end

    @tag :capture_log
    test "returns error when token refresh fails" do
      Req.Test.expect(MySpotifyStub, fn conn ->
        Plug.Conn.send_resp(conn, 401, "Unauthorized")
      end)

      assert {:error, :invalid_token} =
               ExternalClient.refresh_to_user_session("bad_token")
    end

    @tag :capture_log
    test "returns error when profile fetch fails" do
      # Expect successful token refresh
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          assert conn.request_path == "/api/token"

          response = %{
            "access_token" => "new_access_token",
            "refresh_token" => "new_refresh_token",
            "expires_in" => 3600
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(response))
        end
      )

      # Expect failed profile request
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          assert conn.request_path == "/v1/me"
          Plug.Conn.send_resp(conn, 500, "Internal Server Error")
        end
      )

      assert {:error, :failed_to_fetch_profile} =
               ExternalClient.refresh_to_user_session("valid_refresh")
    end
  end

  describe "exchange_code/2" do
    test "successfully exchanges code for tokens" do
      # Expect token exchange request
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          # Verify correct content-type and body params
          assert "application/x-www-form-urlencoded" in Plug.Conn.get_req_header(
                   conn,
                   "content-type"
                 )

          {:ok, body, _} = Plug.Conn.read_body(conn)

          params = URI.decode_query(body)
          assert params["grant_type"] == "authorization_code"
          assert params["code"] == "valid_code"
          assert params["redirect_uri"] == "http://localhost:4000/oauth/callbacks/spotify"
          assert params["client_id"]
          assert params["client_secret"]

          response = %{
            "access_token" => "new_access_token",
            "refresh_token" => "new_refresh_token",
            "expires_in" => 3600
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(response))
        end
      )

      # Expect user profile request
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          assert conn.request_path == "/v1/me"

          # Mock user profile response
          profile = %{
            "id" => "test_user_id",
            "display_name" => "Test User",
            "email" => "test@example.com"
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(profile))
        end
      )

      assert {:ok, user_session} =
               ExternalClient.exchange_code(
                 "valid_code",
                 "http://localhost:4000/oauth/callbacks/spotify"
               )

      assert %UserSession{} = user_session
      assert user_session.access_token == "new_access_token"
      assert user_session.refresh_token == "new_refresh_token"
      assert user_session.expires_at > System.system_time(:second)
      assert user_session.user_id == "test_user_id"
      assert user_session.username == "Test User"
    end

    # Note: This is decision is assuming this will generally just work &tm;. If
    # we run into a lot of issues fetching the profile, we may wnt to consider
    # storing the token only and trying to refetch the profile in the
    # background.
    @tag :capture_log
    test "returns an error if user profile cannot be fetched" do
      # Expect token exchange request
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          response = %{
            "access_token" => "new_access_token",
            "refresh_token" => "new_refresh_token",
            "expires_in" => 3600
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(response))
        end
      )

      # Expect user profile request to fail
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          assert conn.request_path == "/v1/me"

          Plug.Conn.send_resp(conn, 500, "Internal Server Error")
        end
      )

      assert {:error, :failed_to_fetch_profile} =
               ExternalClient.exchange_code(
                 "valid_code",
                 "http://localhost:4000/oauth/callbacks/spotify"
               )
    end

    @tag :capture_log
    test "returns error with invalid code" do
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          # Simulate Spotify's response for invalid code
          response = %{
            "error" => "invalid_grant",
            "error_description" => "Authorization code expired"
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(400, JSON.encode!(response))
        end
      )

      assert {:error, :invalid_code} =
               ExternalClient.exchange_code(
                 "expired_code",
                 "http://localhost:4000/oauth/callbacks/spotify"
               )
    end

    @tag :capture_log
    test "returns error with invalid client" do
      Req.Test.expect(
        MySpotifyStub,
        fn conn ->
          # Simulate Spotify's response for invalid client credentials
          response = %{
            "error" => "invalid_client",
            "error_description" => "Invalid client secret"
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(401, JSON.encode!(response))
        end
      )

      assert {:error, :invalid_code} =
               ExternalClient.exchange_code(
                 "valid_code",
                 "http://localhost:4000/oauth/callbacks/spotify"
               )
    end

    @tag :capture_log
    test "returns error on server error" do
      Req.Test.expect(
        MySpotifyStub,
        fn conn -> Plug.Conn.send_resp(conn, 500, "Internal Server Error") end
      )

      assert {:error, {:unexpected_status, 500, _}} =
               ExternalClient.exchange_code(
                 "valid_code",
                 "http://localhost:4000/oauth/callbacks/spotify"
               )
    end
  end

  describe "create_playlist/3 with expired token" do
    test "should handle 401 responses by refreshing token and retrying", %{
      user_session: user_session
    } do
      # Stop any existing manager first
      SessionSupervisor.stop_user_token(@user_profile_user_id)

      # Create a UserSession instance for the test
      test_session = %UserSession{
        access_token: "expired_access_token",
        refresh_token: "refresh_token",
        expires_at: System.system_time(:second) + 10_000,
        user_id: @user_profile_user_id,
        username: "Test User"
      }

      {:ok, pid} =
        SessionSupervisor.start_user_token(
          @user_profile_user_id,
          test_session
        )

      expect(MockClient, :refresh_token, fn _refresh_token ->
        {:ok,
         %{
           access_token: "new_access_token",
           refresh_token: "refresh_token",
           expires_in: 10_000
         }}
      end)

      # Refreshing happens in the SessionManager process, so we need to explicity
      # tell it to use the mock we have above
      allow(MockClient, self(), pid)

      # First request returns 401 for expired token
      Req.Test.expect(
        MySpotifyStub,
        1,
        fn %{request_path: "/v1/users/" <> rest, method: "POST"} = conn ->
          assert rest =~ ~r"^#{@user_profile_user_id}/playlists"
          # Simulate expired token response from Spotify
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.put_resp_header(
            "www-authenticate",
            ~s(Bearer realm="spotify", error="invalid_token", error_description="The access token expired")
          )
          |> Plug.Conn.send_resp(
            401,
            JSON.encode!(%{
              "error" => %{"message" => "The access token expired", "status" => 401}
            })
          )
        end
      )

      # Second request (after token refresh) returns success
      Req.Test.expect(
        MySpotifyStub,
        1,
        fn %{request_path: "/v1/users/" <> rest, method: "POST"} = conn ->
          assert rest =~ ~r"^#{@user_profile_user_id}/playlists"

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(201, JSON.encode!(JSON.decode!(@create_playlist_response)))
        end
      )

      # Run the create playlist - this should handle the 401 by refreshing the token and retrying
      assert {:ok, result} =
               ExternalClient.create_playlist(
                 user_session,
                 "Test Playlist",
                 "Test Description"
               )

      assert result.id
      assert result.external_url =~ "open.spotify"
    end

    @tag :capture_log
    test "returns error when token refresh fails", %{user_session: user_session} do
      # Stop any existing manager first
      SessionSupervisor.stop_user_token(@user_profile_user_id)

      # Create a UserSession instance for the test
      test_session = %UserSession{
        access_token: "expired_access_token",
        refresh_token: "bad_refresh_token",
        expires_at: System.system_time(:second) + 10_000,
        user_id: @user_profile_user_id,
        username: "Test User"
      }

      {:ok, pid} =
        SessionSupervisor.start_user_token(
          @user_profile_user_id,
          test_session
        )

      # Mock failed token refresh
      expect(MockClient, :refresh_token, fn _refresh_token ->
        {:error, :invalid_token}
      end)

      # Refreshing happens in the SessionManager process, so we need to explicity
      # tell it to use the mock we have above
      allow(MockClient, self(), pid)

      # First request returns 401 for expired token
      Req.Test.expect(
        MySpotifyStub,
        1,
        fn %{request_path: "/v1/users/" <> rest, method: "POST"} = conn ->
          assert rest =~ ~r"^#{@user_profile_user_id}/playlists"
          # Simulate expired token response from Spotify
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.put_resp_header(
            "www-authenticate",
            ~s(Bearer realm="spotify", error="invalid_token", error_description="The access token expired")
          )
          |> Plug.Conn.send_resp(
            401,
            JSON.encode!(%{
              "error" => %{"message" => "The access token expired", "status" => 401}
            })
          )
        end
      )

      # Test should return error when refresh fails
      assert {:error, :token_refresh_failed} =
               ExternalClient.create_playlist(
                 user_session,
                 "Test Playlist",
                 "Test Description"
               )
    end
  end

  describe "add_tracks_to_playlist/3 with expired token" do
    test "should handle 401 responses by refreshing token and retrying", %{
      user_session: user_session
    } do
      # Stop any existing manager first
      SessionSupervisor.stop_user_token(@user_profile_user_id)

      # Create a UserSession instance for the test
      test_session = %UserSession{
        access_token: "expired_access_token",
        refresh_token: "refresh_token",
        expires_at: System.system_time(:second) + 10_000,
        user_id: @user_profile_user_id,
        username: "Test User"
      }

      {:ok, pid} =
        SessionSupervisor.start_user_token(
          @user_profile_user_id,
          test_session
        )

      expect(MockClient, :refresh_token, fn _refresh_token ->
        {:ok,
         %{
           access_token: "new_access_token",
           refresh_token: "refresh_token",
           expires_in: 10_000
         }}
      end)

      # Refreshing happens in the SessionManager process, so we need to explicity
      # tell it to use the mock we have above
      allow(MockClient, self(), pid)

      track_uris = ["spotify:track:123", "spotify:track:456"]

      # First request returns 401 for expired token
      Req.Test.expect(
        MySpotifyStub,
        1,
        fn %{request_path: "/v1/playlists/" <> rest, method: "POST"} = conn ->
          assert rest =~ ~r"^playlist123/tracks"
          # Simulate expired token response from Spotify
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.put_resp_header(
            "www-authenticate",
            ~s(Bearer realm="spotify", error="invalid_token", error_description="The access token expired")
          )
          |> Plug.Conn.send_resp(
            401,
            JSON.encode!(%{
              "error" => %{"message" => "The access token expired", "status" => 401}
            })
          )
        end
      )

      # Second request (after token refresh) returns success
      Req.Test.expect(
        MySpotifyStub,
        1,
        fn %{request_path: "/v1/playlists/" <> rest, method: "POST"} = conn ->
          assert rest =~ ~r"^playlist123/tracks"

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(201, JSON.encode!(JSON.decode!(@add_tracks_response)))
        end
      )

      # Run the add tracks - this should handle the 401 by refreshing the token and retrying
      assert {:ok, :tracks_added} =
               ExternalClient.add_tracks_to_playlist(
                 user_session,
                 "playlist123",
                 track_uris
               )
    end

    @tag :capture_log
    test "returns error when token refresh fails", %{user_session: user_session} do
      # Stop any existing manager first
      SessionSupervisor.stop_user_token(@user_profile_user_id)

      # Create a UserSession instance for the test
      test_session = %UserSession{
        access_token: "expired_access_token",
        refresh_token: "bad_refresh_token",
        expires_at: System.system_time(:second) + 10_000,
        user_id: @user_profile_user_id,
        username: "Test User"
      }

      {:ok, pid} =
        SessionSupervisor.start_user_token(
          @user_profile_user_id,
          test_session
        )

      # Mock failed token refresh
      expect(MockClient, :refresh_token, fn _refresh_token ->
        {:error, :invalid_token}
      end)

      # Refreshing happens in the SessionManager process, so we need to explicity
      # tell it to use the mock we have above
      allow(MockClient, self(), pid)

      track_uris = ["spotify:track:123", "spotify:track:456"]

      # First request returns 401 for expired token
      Req.Test.expect(
        MySpotifyStub,
        1,
        fn %{request_path: "/v1/playlists/" <> rest, method: "POST"} = conn ->
          assert rest =~ ~r"^playlist123/tracks"
          # Simulate expired token response from Spotify
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.put_resp_header(
            "www-authenticate",
            ~s(Bearer realm="spotify", error="invalid_token", error_description="The access token expired")
          )
          |> Plug.Conn.send_resp(
            401,
            JSON.encode!(%{
              "error" => %{"message" => "The access token expired", "status" => 401}
            })
          )
        end
      )

      # Test should return error when refresh fails
      assert {:error, :token_refresh_failed} =
               ExternalClient.add_tracks_to_playlist(
                 user_session,
                 "playlist123",
                 track_uris
               )
    end
  end

  describe "search_for_track/4 with expired token" do
    test "should handle 401 responses by refreshing token and retrying", %{
      user_session: user_session
    } do
      # Stop any existing manager first
      SessionSupervisor.stop_user_token(@user_profile_user_id)

      # Create a UserSession instance for the test
      test_session = %UserSession{
        access_token: "expired_access_token",
        refresh_token: "refresh_token",
        expires_at: System.system_time(:second) + 10_000,
        user_id: @user_profile_user_id,
        username: "Test User"
      }

      {:ok, pid} =
        SessionSupervisor.start_user_token(
          @user_profile_user_id,
          test_session
        )

      expect(MockClient, :refresh_token, fn _refresh_token ->
        {:ok,
         %{
           access_token: "new_access_token",
           refresh_token: "refresh_token",
           expires_in: 10_000
         }}
      end)

      # Refreshing happens in the SessionManager process, so we need to explicity
      # tell it to use the mock we have above
      allow(MockClient, self(), pid)

      # First request returns 401 for expired token
      Req.Test.expect(
        MySpotifyStub,
        1,
        fn %{request_path: "/v1/search", method: "GET"} = conn ->
          # Simulate expired token response from Spotify
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.put_resp_header(
            "www-authenticate",
            ~s(Bearer realm="spotify", error="invalid_token", error_description="The access token expired")
          )
          |> Plug.Conn.send_resp(
            401,
            JSON.encode!(%{
              "error" => %{"message" => "The access token expired", "status" => 401}
            })
          )
        end
      )

      # Second request (after token refresh) returns success
      Req.Test.expect(
        MySpotifyStub,
        1,
        fn %{request_path: "/v1/search", method: "GET"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, JSON.encode!(JSON.decode!(@search_response)))
        end
      )

      # Run the search - this should handle the 401 by refreshing the token and retrying
      result =
        ExternalClient.search_for_track(
          user_session,
          "Modest Mouse",
          "Lace Your Shoes"
        )

      # The implementation should:
      # 1. Detect the 401 response
      # 2. Refresh the token using the provided user_id
      # 3. Retry with the new token
      # 4. Successfully complete the search
      assert result
      assert result.track_id =~ ~r"spotify:track:\w+"
    end
  end
end
