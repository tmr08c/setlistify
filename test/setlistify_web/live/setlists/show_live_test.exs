defmodule SetlistifyWeb.Setlists.ShowLiveTest do
  use SetlistifyWeb.ConnCase, async: false

  import Hammox
  import Phoenix.LiveViewTest
  import Setlistify.Test.RegistryHelpers
  import SetlistifyWeb.AuthHelpers

  alias Setlistify.AppleMusic
  alias Setlistify.AppleMusic.SessionManager, as: AppleMusicSessionManager
  alias Setlistify.AppleMusic.UserSession, as: AppleMusicUserSession
  alias Setlistify.SetlistFm.API.MockClient
  alias Setlistify.Spotify
  alias Setlistify.Spotify.SessionManager
  alias Setlistify.Spotify.UserSession

  # Cache fetching happens in another process, managed by Cachex. The process we
  # start in our application tree is a supervisor, so explictly `allow`ing with
  # that PID does not work. This will enable "global" mode which means  any
  # process will respect our `expect` at the cost of not being able to run with
  # `async: true`
  setup :set_mox_from_context
  setup :verify_on_exit!

  setup do
    on_exit(:clear_cache, fn ->
      Cachex.clear!(:spotify_track_cache)
      Cachex.clear!(:apple_music_track_cache)
    end)
  end

  test "viewing a setlist when logged out shows list of songs", %{conn: conn} do
    setlist_id = Ecto.UUID.generate()

    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: "The Beatles",
         venue: %{
           name: "Compaq Center",
           location: %{
             city: "Houston",
             state: "TX",
             country: "United States"
           }
         },
         date: Date.new!(2023, 01, 01),
         sets: [
           %{name: "Warm up", songs: [%{title: "a warm up song"}]},
           %{
             name: nil,
             songs: [%{title: "main set song1"}, %{title: "main set song2"}]
           },
           %{
             name: nil,
             encore: 1,
             songs: [%{title: "encore song1"}, %{title: "encore song2"}]
           }
         ]
       }}
    end)

    {:ok, view, _html} = live(conn, ~p"/setlist/#{setlist_id}")

    # First set: "Warm up" label and song
    assert has_element?(view, "#set-0 h2", "Warm up")
    assert has_element?(view, "#set-0", "a warm up song")

    # Second set: songs present (unnamed set)
    assert has_element?(view, "#set-1", "main set song1")
    assert has_element?(view, "#set-1", "main set song2")

    # Third set: encore label and songs
    assert has_element?(view, "#set-2 h2", "Encore 1")
    assert has_element?(view, "#set-2", "encore song1")
    assert has_element?(view, "#set-2", "encore song2")
  end

  for {reason, message} <- [
        {:not_found, "Setlist not found"},
        {:network_error, "Failed to load setlist. Please try again."}
      ] do
    test "goes home with a message when loading a setlist fails with #{reason}", %{conn: conn} do
      expect(MockClient, :get_setlist, fn _id -> {:error, unquote(reason)} end)

      assert {:error, {:live_redirect, %{to: "/", flash: %{"error" => unquote(message)}}}} =
               live(conn, ~p"/setlist/#{Ecto.UUID.generate()}")
    end
  end

  test "displays venue location when viewing a setlist", %{conn: conn} do
    setlist_id = Ecto.UUID.generate()

    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: "The Beatles",
         venue: %{
           name: "Compaq Center",
           location: %{
             city: "Houston",
             state: "TX",
             country: "United States"
           }
         },
         date: Date.new!(2023, 01, 01),
         sets: [
           %{name: "Main", songs: [%{title: "Hey Jude"}]}
         ]
       }}
    end)

    {:ok, view, _html} = live(conn, ~p"/setlist/#{setlist_id}")

    assert has_element?(view, "#venue-name", "Compaq Center")
    assert has_element?(view, "#venue-location", "Houston, TX, United States")
  end

  test "viewing a setlist when authenticated with Spotify searches for songs", %{conn: conn} do
    user_id = unique_user_id()
    setlist_id = Ecto.UUID.generate()
    artist = "some artist"

    # Create a UserSession for the test
    user_session = %UserSession{
      access_token: "token",
      refresh_token: "refresh_token",
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: "username"
    }

    # Start a SessionManager for the test user
    {:ok, _pid} = SessionManager.start_link({user_id, user_session})

    # Log in the user
    conn = log_in_user(conn, %{id: user_id})

    # Mock setlist reponse
    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: artist,
         venue: %{
           name: "Compaq Center",
           location: %{
             city: "Houston",
             state: "TX",
             country: "United States"
           }
         },
         date: Date.utc_today(),
         sets: [%{name: nil, songs: [%{title: "song1"}, %{title: "song2"}]}]
       }}
    end)

    expect(Spotify.API.MockClient, :search_for_track, 2, fn _user_session, _artist, title, _cover ->
      case title do
        "song1" ->
          # We have a match for song
          %{track_id: "spotify:track:123"}

        "song2" ->
          # We cannot find a match for the song
          nil
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/setlist/#{setlist_id}")

    assert has_element?(view, "#setlist-sets", "song1")
    assert has_element?(view, "#setlist-sets", "song2")

    # Wait for async Spotify searches to complete
    final_html = render_async(view)

    assert_has_element(final_html, "[aria-label='found matching song']", count: 1)
    assert_has_element(final_html, "[aria-label='no matching song found']", count: 1)
  end

  test "creating a playlist redirects to playlist page", %{conn: conn} do
    user_id = unique_user_id()
    setlist_id = Ecto.UUID.generate()
    artist = "some artist"
    venue = "some venue"
    external_url = "https://www.open.spotify.com/playlist/playlist_123"

    # Create a UserSession for the test
    user_session = %UserSession{
      access_token: "token",
      refresh_token: "refresh_token",
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: "username"
    }

    # Start a SessionManager for the test user
    {:ok, _pid} = SessionManager.start_link({user_id, user_session})

    # Log in the user
    conn = log_in_user(conn, %{id: user_id})

    # Mock setlist reponse
    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: artist,
         venue: %{
           name: venue,
           location: %{
             city: "Houston",
             state: "TX",
             country: "United States"
           }
         },
         date: Date.utc_today(),
         sets: [%{name: nil, songs: [%{title: "song1"}, %{title: "song2"}]}]
       }}
    end)

    expect(Spotify.API.MockClient, :search_for_track, 2, fn _user_session, _artist, title, _cover ->
      case title do
        "song1" ->
          # We have a match for song
          %{track_id: "spotify:track:123"}

        "song2" ->
          # We cannot find a match for the song
          nil
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/setlist/#{setlist_id}")

    # Wait for async Spotify searches to complete before creating playlist
    render_async(view)

    # Mock playlist creation
    expect(Spotify.API.MockClient, :create_playlist, fn ^user_session, name, description, tracks ->
      assert tracks == ["spotify:track:123"]
      formatted_date = Date.to_iso8601(Date.utc_today())
      assert name =~ artist
      assert name =~ venue
      assert name =~ formatted_date

      assert description =~ "Setlistify"
      assert description =~ artist
      assert description =~ venue
      assert description =~ formatted_date

      {:ok, %{id: "playlist_id_123", external_url: external_url}}
    end)

    result = view |> element("button", "Create Playlist") |> render_click()
    {:error, {:live_redirect, %{kind: :push, to: redirect_to}}} = result

    assert redirect_to == "/playlists?provider=spotify&url=" <> URI.encode_www_form(external_url)
  end

  test "a failed song search is shown as failed and left out of the playlist", %{conn: conn} do
    user_id = unique_user_id()
    setlist_id = Ecto.UUID.generate()

    user_session = %UserSession{
      access_token: "token",
      refresh_token: "refresh_token",
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: "username"
    }

    {:ok, _pid} = SessionManager.start_link({user_id, user_session})
    conn = log_in_user(conn, %{id: user_id})

    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: "some artist",
         venue: %{name: "some venue", location: %{city: "Houston", state: "TX", country: "United States"}},
         date: ~D[2024-01-01],
         sets: [%{name: nil, songs: [%{title: "found"}, %{title: "errored"}]}]
       }}
    end)

    expect(Spotify.API.MockClient, :search_for_track, 2, fn
      _user_session, _artist, "found", _cover -> %{track_id: "spotify:track:123"}
      _user_session, _artist, "errored", _cover -> {:error, :unauthorized}
    end)

    {:ok, view, _html} = live(conn, ~p"/setlist/#{setlist_id}")
    render_async(view)

    assert has_element?(view, "#set-0 li:nth-child(1) [aria-label='found matching song']")
    assert has_element?(view, "#set-0 li:nth-child(2) .hero-exclamation-triangle-mini[aria-label='search failed']")

    expect(Spotify.API.MockClient, :create_playlist, fn ^user_session, _name, _description, ["spotify:track:123"] ->
      {:ok, %{id: "playlist_id", external_url: "https://open.spotify.com/playlist/1"}}
    end)

    assert {:error, {:live_redirect, %{to: "/playlists?" <> _}}} =
             view |> element("button", "Create Playlist") |> render_click()
  end

  defp log_in_spotify_user_viewing(conn, songs, encore \\ []) do
    user_id = unique_user_id()
    setlist_id = Ecto.UUID.generate()
    # Searches are cached by artist and title, so a shared artist would leak between tests
    artist = "artist #{setlist_id}"

    user_session = %UserSession{
      access_token: "token",
      refresh_token: "refresh_token",
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: "username"
    }

    {:ok, _pid} = SessionManager.start_link({user_id, user_session})

    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: artist,
         venue: %{name: "some venue", location: %{city: "Houston", state: "TX", country: "United States"}},
         date: ~D[2024-01-01],
         sets:
           [%{name: nil, songs: Enum.map(songs, &%{title: &1})}] ++
             if(encore == [], do: [], else: [%{name: nil, encore: 1, songs: Enum.map(encore, &%{title: &1})}])
       }}
    end)

    {log_in_user(conn, %{id: user_id}), user_session, ~p"/setlist/#{setlist_id}"}
  end

  defp expect_held_searches(count) do
    test_pid = self()

    expect(Spotify.API.MockClient, :search_for_track, count, fn _user_session, _artist, title, _cover ->
      send(test_pid, {:searching, title, self()})

      receive do
        {:release, result} -> result
      end
    end)
  end

  defp held_search(title) do
    assert_receive {:searching, ^title, pid}
    pid
  end

  # The search runs in a cache process, so wait for the LiveView's own task instead
  defp release_search(view, key, search_pid, result) do
    {_ref, task, _kind} = :sys.get_state(view.pid).socket.private.live_async[key]
    ref = Process.monitor(task)
    send(search_pid, {:release, result})
    assert_receive {:DOWN, ^ref, :process, ^task, _reason}
    render(view)
  end

  test "the playlist cannot be created from the button until every search finishes", %{conn: conn} do
    {conn, _user_session, path} = log_in_spotify_user_viewing(conn, ["first"], ["second", "third"])
    expect_held_searches(3)

    {:ok, view, _html} = live(conn, path)
    first = held_search("first")
    second = held_search("second")
    third = held_search("third")

    assert has_element?(view, "#create-playlist[disabled]", "Searching for songs...")
    assert has_element?(view, "#create-playlist .hero-arrow-path.animate-spin")

    release_search(view, {1, 1}, third, %{track_id: "spotify:track:3"})

    assert has_element?(view, "#set-1 li:nth-child(2) [aria-label='found matching song']")
    assert has_element?(view, "#create-playlist[disabled]")

    release_search(view, {0, 0}, first, %{track_id: "spotify:track:1"})

    assert has_element?(view, "#set-0 li:nth-child(1) [aria-label='found matching song']")
    assert has_element?(view, "#create-playlist[disabled]")

    send(second, {:release, %{track_id: "spotify:track:2"}})
    render_async(view)

    assert has_element?(view, "#create-playlist:not([disabled])", "Create Playlist")
    assert has_element?(view, "#create-playlist .hero-musical-note")
    assert has_element?(view, "#create-playlist span", "Creating playlist...")
  end

  test "searches that take too long are stopped and the found songs can be used", %{conn: conn} do
    {conn, user_session, path} = log_in_spotify_user_viewing(conn, ["found", "stuck"])
    expect_held_searches(2)

    {:ok, view, _html} = live(conn, path)
    found = held_search("found")
    held_search("stuck")
    release_search(view, {0, 0}, found, %{track_id: "spotify:track:1"})

    send(view.pid, :stop_searches)

    assert has_element?(view, "#set-0 li:nth-child(1) [aria-label='found matching song']")
    assert has_element?(view, "#set-0 li:nth-child(2) [aria-label='search failed']")
    assert has_element?(view, "#create-playlist:not([disabled])")

    expect(Spotify.API.MockClient, :create_playlist, fn ^user_session, _name, _description, ["spotify:track:1"] ->
      {:ok, %{id: "playlist_id", external_url: "https://open.spotify.com/playlist/1"}}
    end)

    assert {:error, {:live_redirect, %{to: "/playlists?" <> _}}} =
             view |> element("#create-playlist") |> render_click()
  end

  test "a create_playlist event sent during searches is refused", %{conn: conn} do
    {conn, user_session, path} = log_in_spotify_user_viewing(conn, ["first", "second"])
    expect_held_searches(2)

    {:ok, view, _html} = live(conn, path)
    first = held_search("first")
    second = held_search("second")
    release_search(view, {0, 0}, first, %{track_id: "spotify:track:1"})

    render_click(view, "create_playlist")

    assert has_element?(view, "#flash-error", "Still searching for songs")

    send(second, {:release, %{track_id: "spotify:track:2"}})
    render_async(view)

    expect(Spotify.API.MockClient, :create_playlist, fn ^user_session, _name, _description, tracks ->
      assert tracks == ["spotify:track:1", "spotify:track:2"]
      {:ok, %{id: "playlist_id", external_url: "https://open.spotify.com/playlist/1"}}
    end)

    assert {:error, {:live_redirect, %{to: "/playlists?" <> _}}} =
             view |> element("#create-playlist") |> render_click()
  end

  test "an open page creates its playlist with the refreshed token", %{conn: conn} do
    {conn, user_session, path} = log_in_spotify_user_viewing(conn, ["found"])
    expect(Spotify.API.MockClient, :search_for_track, fn _, _, _, _ -> %{track_id: "spotify:track:1"} end)

    {:ok, view, _html} = live(conn, path)
    render_async(view)

    expect(Spotify.API.MockClient, :refresh_token, fn "refresh_token" ->
      {:ok, %{access_token: "new_token", refresh_token: "new_refresh_token", expires_in: 3600}}
    end)

    {:ok, refreshed_session} = SessionManager.refresh_session(user_session.user_id)

    expect(Spotify.API.MockClient, :create_playlist, fn ^refreshed_session, _name, _description, _tracks ->
      {:ok, %{id: "playlist_id", external_url: "https://open.spotify.com/playlist/1"}}
    end)

    assert {:error, {:live_redirect, %{to: "/playlists?" <> _}}} =
             view |> element("#create-playlist") |> render_click()
  end

  for {reason, message} <- [
        tracks_addition_failed: "Delete the empty playlist before you try again",
        playlist_unconfirmed: "Check your library before you try again",
        playlist_creation_failed: "We couldn't create your playlist"
      ] do
    test "shows what to do when creating a playlist fails with #{reason}", %{conn: conn} do
      {conn, _user_session, path} = log_in_spotify_user_viewing(conn, ["found"])
      expect(Spotify.API.MockClient, :search_for_track, fn _, _, _, _ -> %{track_id: "spotify:track:1"} end)

      {:ok, view, _html} = live(conn, path)
      render_async(view)

      expect(Spotify.API.MockClient, :create_playlist, fn _, _, _, _ -> {:error, unquote(reason)} end)
      view |> element("#create-playlist") |> render_click()

      assert has_element?(view, "#flash-error", unquote(message))
      assert has_element?(view, "#create-playlist:not([disabled])")
    end
  end

  @tag :capture_log
  test "failed, crashed and unmatched searches do not block the playlist button", %{conn: conn} do
    {conn, _user_session, path} = log_in_spotify_user_viewing(conn, ["errored", "crashed", "unmatched"])

    expect(Spotify.API.MockClient, :search_for_track, 3, fn
      _user_session, _artist, "errored", _cover -> {:error, :unauthorized}
      _user_session, _artist, "crashed", _cover -> raise "search crashed"
      _user_session, _artist, "unmatched", _cover -> nil
    end)

    {:ok, view, _html} = live(conn, path)
    render_async(view)

    assert has_element?(view, "#set-0 li:nth-child(2) [aria-label='search failed']")
    assert has_element?(view, "#create-playlist:not([disabled])")
  end

  test "a setlist without songs does not block the playlist button", %{conn: conn} do
    {conn, _user_session, path} = log_in_spotify_user_viewing(conn, [])

    {:ok, view, _html} = live(conn, path)

    assert has_element?(view, "#create-playlist:not([disabled])")
  end

  test "no playlist is created when no song was found", %{conn: conn} do
    user_id = unique_user_id()
    setlist_id = Ecto.UUID.generate()

    user_session = %UserSession{
      access_token: "token",
      refresh_token: "refresh_token",
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: "username"
    }

    {:ok, _pid} = SessionManager.start_link({user_id, user_session})
    conn = log_in_user(conn, %{id: user_id})

    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: "some artist",
         venue: %{name: "some venue", location: %{city: "Houston", state: "TX", country: "United States"}},
         date: ~D[2024-01-01],
         sets: [%{name: nil, songs: [%{title: "unmatched"}, %{title: "errored"}]}]
       }}
    end)

    expect(Spotify.API.MockClient, :search_for_track, 2, fn
      _user_session, _artist, "unmatched", _cover -> nil
      _user_session, _artist, "errored", _cover -> {:error, :unauthorized}
    end)

    {:ok, view, _html} = live(conn, ~p"/setlist/#{setlist_id}")
    render_async(view)

    assert has_element?(view, "#set-0 li:nth-child(1) .hero-x-mark-mini[aria-label='no matching song found']")

    expect(Spotify.API.MockClient, :create_playlist, 0, fn _, _, _, _ -> flunk("created a playlist") end)

    view |> element("button", "Create Playlist") |> render_click()

    assert has_element?(view, "#flash-error", "No songs were found, so no playlist was created.")
  end

  defp log_in_apple_music_user(conn, user_id) do
    Plug.Test.init_test_session(conn, user_id: user_id, auth_provider: "apple_music")
  end

  test "viewing a setlist when authenticated with Apple Music searches for songs", %{conn: conn} do
    user_id = unique_user_id()
    setlist_id = Ecto.UUID.generate()
    artist = "some artist"

    user_session = %AppleMusicUserSession{
      user_token: "test-user-token",
      user_id: user_id,
      storefront: "us"
    }

    {:ok, _pid} = AppleMusicSessionManager.start_link({user_id, user_session})

    conn = log_in_apple_music_user(conn, user_id)

    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: artist,
         venue: %{
           name: "Madison Square Garden",
           location: %{
             city: "New York",
             state: "NY",
             country: "United States"
           }
         },
         date: Date.utc_today(),
         sets: [%{name: nil, songs: [%{title: "song1"}, %{title: "song2"}]}]
       }}
    end)

    expect(AppleMusic.API.MockClient, :search_for_track, 2, fn _user_session, _artist, title, _cover ->
      case title do
        "song1" ->
          %{track_id: "apple_music:track:456"}

        "song2" ->
          nil
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/setlist/#{setlist_id}")

    assert has_element?(view, "#setlist-sets", "song1")
    assert has_element?(view, "#setlist-sets", "song2")

    final_html = render_async(view)

    assert_has_element(final_html, "[aria-label='found matching song']", count: 1)
    assert_has_element(final_html, "[aria-label='no matching song found']", count: 1)
  end

  test "creating a playlist via Apple Music redirects to playlist page", %{conn: conn} do
    user_id = unique_user_id()
    setlist_id = Ecto.UUID.generate()
    artist = "some artist"
    venue = "some venue"
    external_url = "https://music.apple.com/library/playlist/p.abc123"

    user_session = %AppleMusicUserSession{
      user_token: "test-user-token",
      user_id: user_id,
      storefront: "us"
    }

    {:ok, _pid} = AppleMusicSessionManager.start_link({user_id, user_session})

    conn = log_in_apple_music_user(conn, user_id)

    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: artist,
         venue: %{
           name: venue,
           location: %{
             city: "New York",
             state: "NY",
             country: "United States"
           }
         },
         date: Date.utc_today(),
         sets: [%{name: nil, songs: [%{title: "song1"}, %{title: "song2"}]}]
       }}
    end)

    expect(AppleMusic.API.MockClient, :search_for_track, 2, fn _user_session, _artist, title, _cover ->
      case title do
        "song1" ->
          %{track_id: "apple_music:track:456"}

        "song2" ->
          nil
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/setlist/#{setlist_id}")

    render_async(view)

    expect(AppleMusic.API.MockClient, :create_playlist, fn ^user_session, name, description, tracks ->
      assert tracks == ["apple_music:track:456"]
      formatted_date = Date.to_iso8601(Date.utc_today())
      assert name =~ artist
      assert name =~ venue
      assert name =~ formatted_date

      assert description =~ "Setlistify"
      assert description =~ artist
      assert description =~ venue
      assert description =~ formatted_date

      {:ok, %{id: "playlist_id_456", external_url: external_url}}
    end)

    result = view |> element("button", "Create Playlist") |> render_click()
    {:error, {:live_redirect, %{kind: :push, to: redirect_to}}} = result

    assert redirect_to ==
             "/playlists?provider=apple_music&url=" <> URI.encode_www_form(external_url)
  end

  test "create playlist button is visible when logged in with Apple Music", %{conn: conn} do
    user_id = unique_user_id()
    setlist_id = Ecto.UUID.generate()

    user_session = %AppleMusicUserSession{
      user_token: "test-user-token",
      user_id: user_id,
      storefront: "us"
    }

    {:ok, _pid} = AppleMusicSessionManager.start_link({user_id, user_session})

    conn = log_in_apple_music_user(conn, user_id)

    expect(MockClient, :get_setlist, 1, fn ^setlist_id ->
      {:ok,
       %{
         artist: "The Beatles",
         venue: %{
           name: "Compaq Center",
           location: %{
             city: "Houston",
             state: "TX",
             country: "United States"
           }
         },
         date: Date.utc_today(),
         sets: [%{name: nil, songs: [%{title: "Hey Jude"}]}]
       }}
    end)

    expect(AppleMusic.API.MockClient, :search_for_track, 1, fn _user_session, _artist, _title, _cover ->
      %{track_id: "apple_music:track:789"}
    end)

    {:ok, view, _html} = live(conn, ~p"/setlist/#{setlist_id}")

    render_async(view)

    assert has_element?(view, "button", "Create Playlist")
  end
end
