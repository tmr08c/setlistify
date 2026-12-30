defmodule SetlistifyWeb.Setlists.LikelyLiveTest do
  use SetlistifyWeb.ConnCase, async: false

  import Hammox
  import Phoenix.LiveViewTest
  import Setlistify.Test.RegistryHelpers
  import SetlistifyWeb.AuthHelpers

  alias Setlistify.SetlistFm.API.ExternalClient
  alias Setlistify.SetlistFm.API.MockClient
  alias Setlistify.Spotify
  alias Setlistify.Spotify.SessionManager
  alias Setlistify.Spotify.UserSession

  setup :set_mox_from_context
  setup :verify_on_exit!

  setup do
    on_exit(fn ->
      Cachex.clear!(:setlist_fm_search_cache)
      Cachex.clear!(:spotify_track_cache)
    end)
  end

  @fixture Setlistify.DataCase.fixture_dir() |> Path.join("setlist_fm_search_response.json") |> File.read!()
  @fixture_path "/likely-setlist?query=modest+mouse"
  @band_path "/likely-setlist?query=the+band"

  defp expect_fixture do
    Req.Test.expect(MySetlistFmStub, &Req.Test.json(&1, JSON.decode!(@fixture)))
    result = ExternalClient.search("modest mouse", 1)
    expect(MockClient, :search, fn "modest mouse", 1 -> result end)
  end

  # One show for each {date, titles}
  defp expect_shows(shows) do
    setlists =
      for {date, titles} <- shows do
        %{
          artist: "The Band",
          artist_id: "band",
          id: Ecto.UUID.generate(),
          date: date,
          venue: %{name: "V", location: %{city: "C", state: nil, country: "US"}},
          song_count: length(titles),
          songs: Enum.map(titles, &%{title: &1})
        }
      end

    expect(MockClient, :search, fn "the band", 1 ->
      {:ok, %{setlists: setlists, pagination: %{page: 1, total: length(setlists), items_per_page: 20}}}
    end)
  end

  defp recent_shows(songs_by_show) do
    for {titles, days_ago} <- Enum.with_index(songs_by_show, 1), do: {Date.add(Date.utc_today(), -days_ago), titles}
  end

  defp log_in_spotify_user(conn) do
    user_id = unique_user_id()

    user_session = %UserSession{
      access_token: "token",
      refresh_token: "refresh_token",
      expires_at: System.system_time(:second) + 3600,
      user_id: user_id,
      username: "username"
    }

    {:ok, _pid} = SessionManager.start_link({user_id, user_session})

    {log_in_user(conn, %{id: user_id}), user_session}
  end

  test "signed out: shows the grouped list and a sign-in prompt that returns here", %{conn: conn} do
    expect_fixture()

    {:ok, view, _html} = live(conn, @fixture_path)

    assert has_element?(view, "h1", "Modest Mouse")
    assert has_element?(view, "#set-0 h2", "Every night")
    assert has_element?(view, "#set-0 li:nth-child(15)", "Styrofoam Boots")
    refute has_element?(view, "#set-0", "of 10")
    assert has_element?(view, "#set-1 li:nth-child(1) > span:first-child", "16")
    assert has_element?(view, "#set-1 li:nth-child(2)", "8 of 10")
    assert has_element?(view, "#set-1 li:nth-child(2)", "The Flaming Lips cover")
    assert has_element?(view, "#set-2 p", "Expect about 1 of these")
    assert has_element?(view, "#set-2 li:nth-child(1) > span:first-child", "18")

    assert has_element?(view, "#likely-setlist-shows", "From their last 10 shows, December 9 to 20, 2022")

    assert has_element?(
             view,
             "#likely-setlist-out-of-date",
             "Their last setlist is from December 2022, so this may be out of date."
           )

    refute has_element?(view, "#likely-setlist-expected")
    refute has_element?(view, "#create-playlist")
    assert has_element?(view, "#sign-in-prompt", "Sign in to create a playlist")

    assert has_element?(view, ~s(#apple-music-auth-form input[name=redirect_to][value$="#{@fixture_path}"]))
  end

  test "signed in: shows a status for each song and creates a playlist of the found ones", %{conn: conn} do
    expect_fixture()
    {conn, user_session} = log_in_spotify_user(conn)

    expect(Spotify.API.MockClient, :search_for_track, 20, fn _, "Modest Mouse", title, _ ->
      if title != "Breakthrough", do: %{track_id: title}
    end)

    {:ok, view, _html} = live(conn, @fixture_path)
    render_async(view)

    assert has_element?(view, "#set-2 li:nth-child(3) [aria-label='no matching song found']")
    assert has_element?(view, "#set-1 li:nth-child(2) [aria-label='found matching song']")
    refute has_element?(view, "#sign-in-prompt")
    assert has_element?(view, "#create-playlist:not([disabled])", "Create Playlist with 19 songs")

    expect(Spotify.API.MockClient, :create_playlist, fn ^user_session, name, description, tracks ->
      assert name == "Modest Mouse: likely setlist"

      assert description ==
               "Created by Setlistify: the songs Modest Mouse will probably play, going by their last 10 shows, December 9 to 20, 2022"

      assert length(tracks) == 19
      assert ["Teeth Like God's Shoeshine" | _] = tracks
      assert Enum.take(tracks, -2) == ["Edit the Sad Parts", "Night on the Sun"]
      {:ok, %{id: "id", external_url: "https://open.spotify.com/playlist/1"}}
    end)

    assert {:error, {:live_redirect, %{to: "/playlists?" <> _}}} =
             view |> element("#create-playlist") |> render_click()
  end

  test "with no song found, the button gives no count and nothing is created", %{conn: conn} do
    {conn, _user_session} = log_in_spotify_user(conn)
    expect_shows(recent_shows(List.duplicate(~w(a b c d e), 3)))
    expect(Spotify.API.MockClient, :search_for_track, 5, fn _, _, _, _ -> nil end)
    expect(Spotify.API.MockClient, :create_playlist, 0, fn _, _, _, _ -> flunk("created a playlist") end)

    {:ok, view, _html} = live(conn, @band_path)
    render_async(view)

    assert has_element?(view, "#create-playlist:not([disabled])", "Create Playlist")
    refute has_element?(view, "#create-playlist", "with")

    view |> element("#create-playlist") |> render_click()

    assert has_element?(view, "#flash-error", "No songs were found, so no playlist was created.")
  end

  test "one found song is counted in the singular", %{conn: conn} do
    {conn, _user_session} = log_in_spotify_user(conn)
    expect_shows(recent_shows(List.duplicate(~w(a b c d e), 3)))

    expect(Spotify.API.MockClient, :search_for_track, 5, fn _, _, title, _ ->
      if title == "a", do: %{track_id: "spotify:track:1"}
    end)

    {:ok, view, _html} = live(conn, @band_path)
    render_async(view)

    assert has_element?(view, "#create-playlist", ~r/Create Playlist with 1 song\b/)
  end

  test "searches that hang are stopped", %{conn: conn} do
    {conn, _user_session} = log_in_spotify_user(conn)
    # A hung search holds its cache key, so no other test may search for these titles
    expect_shows(recent_shows(List.duplicate(Enum.map(1..5, &"hang #{&1}"), 3)))
    test_pid = self()

    expect(Spotify.API.MockClient, :search_for_track, 5, fn _, _, _, _ ->
      send(test_pid, {:searching, self()})

      receive do
        :release -> nil
      end
    end)

    {:ok, view, _html} = live(conn, @band_path)

    searches =
      for _ <- 1..5 do
        assert_receive {:searching, pid}
        pid
      end

    send(view.pid, :stop_searches)
    render_async(view)

    assert has_element?(view, "#set-0 li:nth-child(1) [aria-label='search failed']")
    assert has_element?(view, "#create-playlist:not([disabled])")

    Enum.each(searches, &send(&1, :release))
  end

  test "a recent list from an act that changes its set says how many songs to expect", %{conn: conn} do
    expect_shows(recent_shows(for show <- 1..3, do: Enum.map(1..6, &"#{show}-#{&1}")))

    {:ok, view, _html} = live(conn, @band_path)

    assert has_element?(
             view,
             "#likely-setlist-expected",
             "They change their set a lot, so expect about 2 of these 6."
           )

    refute has_element?(view, "#likely-setlist-out-of-date")
  end

  test "says nothing about expected songs when half of them are expected", %{conn: conn} do
    first = ~w(a b c d e f)
    second = ~w(u v w x y z)
    expect_shows(recent_shows([first, second, first, second]))

    {:ok, view, _html} = live(conn, @band_path)

    assert has_element?(view, "#set-0 h2", "Most nights")
    refute has_element?(view, "#likely-setlist-expected")
  end

  for {span, first, last, dates} <- [
        {"within a month", ~D[2024-03-01], ~D[2024-03-20], "March 1 to 20, 2024"},
        {"across months", ~D[2024-11-28], ~D[2024-12-09], "November 28 to December 9, 2024"},
        {"across years", ~D[2022-12-28], ~D[2023-01-04], "December 28, 2022 to January 4, 2023"}
      ] do
    test "shows the dates of shows #{span}", %{conn: conn} do
      songs = ~w(a b c d e)

      expect_shows([
        {unquote(Macro.escape(first)), songs},
        {unquote(Macro.escape(first)), songs},
        {unquote(Macro.escape(last)), songs}
      ])

      {:ok, view, _html} = live(conn, @band_path)

      assert has_element?(view, "#likely-setlist-shows", "From their last 3 shows, #{unquote(dates)}")
    end
  end

  defp assert_message_only(view, message) do
    assert has_element?(view, "#likely-setlist-message p", message)
    assert has_element?(view, "#likely-setlist-message a[href='/']", "Back to search")
    refute has_element?(view, "#likely-setlist-message form")
    refute has_element?(view, "#likely-setlist-sets")

    # There is no list to make a playlist from
    render_click(view, "create_playlist")
    assert has_element?(view, "#likely-setlist-message")
  end

  test "without a usable query, points back to search", %{conn: conn} do
    for query <- ["", "?query=%20", "?query[]=a"] do
      {:ok, view, _html} = live(conn, "/likely-setlist" <> query)

      assert_message_only(view, "Search for an artist to see what they'll probably play.")
    end
  end

  test "says when there are not enough recent setlists", %{conn: conn} do
    message = "We couldn't find enough recent setlists to say what they'll probably play."

    expect_shows(recent_shows(List.duplicate(~w(a b c d e), 2)))
    {:ok, view, _html} = live(conn, @band_path)
    assert_message_only(view, message)

    expect(MockClient, :search, fn "nobody", 1 -> {:error, :not_found} end)
    {:ok, view, _html} = live(conn, "/likely-setlist?query=nobody")
    assert_message_only(view, message)
  end

  @tag :capture_log
  test "says when the search fails", %{conn: conn} do
    # Failures are not cached, so both the static and the connected mount search
    expect(MockClient, :search, 2, fn "the band", 1 -> {:error, {:api_error, "HTTP 500"}} end)

    {:ok, view, _html} = live(conn, @band_path)

    assert_message_only(view, "Unable to search at this time. Please try again later.")
  end
end
