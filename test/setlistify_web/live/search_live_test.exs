defmodule SetlistifyWeb.SearchLiveTest do
  use SetlistifyWeb.ConnCase, async: false

  import Hammox
  import Phoenix.LiveViewTest

  # Cache fetching happens in another process, managed by Cachex. The process we
  # start in our application tree is a supervisor, so explictly `allow`ing with
  # that PID does not work. This will enable "global" mode which means  any
  # process will respect our `expect` at the cost of not being able to run with
  # `async: true`
  alias Setlistify.SetlistFm.API.MockClient

  setup :set_mox_from_context
  setup :verify_on_exit!

  setup do
    on_exit(fn ->
      Cachex.clear!(:setlist_fm_search_cache)
    end)
  end

  test "goes home when there is nothing to search for", %{conn: conn} do
    for path <- [
          "/setlists",
          "/setlists?q=beatles&page=1",
          "/setlists?query=",
          "/setlists?query=%20%09%0A",
          "/setlists?query[]=beatles"
        ] do
      assert match?({:error, {:live_redirect, %{to: "/"}}}, live(conn, path)), "#{path} did not go home"
    end
  end

  test "searching for setlists", %{conn: conn} do
    setlist_id = Ecto.UUID.generate()

    expect(MockClient, :search, 1, fn "The Beatles", 1 ->
      {:ok,
       %{
         setlists: [
           %{
             artist: "The Beatles",
             venue: %{
               name: "Compaq Center",
               location: %{city: "Houston", state: "TX", country: "United States"}
             },
             date: Date.new!(2023, 01, 01),
             id: setlist_id,
             song_count: 12,
             artist_id: nil,
             songs: []
           }
         ],
         pagination: %{page: 1, total: 1, items_per_page: 20}
       }}
    end)

    {:ok, view, _html} = live(conn, "/setlists?query=%20The%20Beatles%20")

    # One show is too few for a likely setlist
    refute has_element?(view, "#likely-setlist-card")
    assert has_element?(view, "h2", "Search Results")

    # Check that search results are displayed using element selectors
    assert has_element?(view, tid("setlist-#{setlist_id}") <> " h3", "The Beatles")
    assert has_element?(view, tid("setlist-#{setlist_id}"), "Compaq Center")
    assert has_element?(view, tid("setlist-#{setlist_id}"), "Houston, TX, United States")
    assert has_element?(view, tid("setlist-#{setlist_id}"), "12 songs")
    assert has_element?(view, "time[datetime='2023-01-01']")
    refute has_element?(view, "nav[aria-label='Pagination Navigation']")

    view |> element(tid("setlist-#{setlist_id}")) |> render_click()
    assert_redirected(view, ~p"/setlist/#{setlist_id}")
  end

  test "displays 'No results found' when search returns empty list", %{conn: conn} do
    expect(MockClient, :search, 1, fn "nonexistent", 1 ->
      {:error, :not_found}
    end)

    {:ok, view, _html} = live(conn, ~p"/setlists?query=nonexistent")

    assert has_element?(view, "p", "No results found")
  end

  @tag :capture_log
  test "says when the search fails", %{conn: conn} do
    # Failures are not cached, so both the static and the connected render search
    expect(MockClient, :search, 2, fn "beatles", 1 -> {:error, {:api_error, "HTTP 500"}} end)

    {:ok, view, _html} = live(conn, ~p"/setlists?query=beatles")

    assert has_element?(view, "#flash-error", "Unable to search at this time. Please try again later.")
    assert has_element?(view, "#search-query-results[value='beatles']")
  end

  test "uses the given page and links to the others", %{conn: conn} do
    expect(MockClient, :search, 1, fn "AC/DC & Björk", 3 ->
      {:ok,
       %{
         setlists: [
           %{
             artist: "Some Band",
             venue: %{name: "Venue", location: %{city: "City", state: nil, country: "Country"}},
             date: ~D[2023-01-01],
             id: "id",
             song_count: 12,
             artist_id: nil,
             songs: []
           }
         ],
         pagination: %{page: 3, total: 190, items_per_page: 20}
       }}
    end)

    {:ok, view, _html} = live(conn, ~p"/setlists?#{%{query: "AC/DC & Björk", page: 3}}")

    pagination = "nav[aria-label='Pagination Navigation']"
    assert has_element?(view, pagination, ~r/1\s+2\s+3\s+4\s+5\s+•••\s+10/)

    for {label, page} <- [{"← Prev", 2}, {"5", 5}, {"10", 10}, {"Next →", 4}] do
      link = "#{pagination} a[href='/setlists?page=#{page}&query=AC%2FDC+%26+Bj%C3%B6rk']"
      assert has_element?(view, link, label), "#{label} does not link to page #{page}"
    end
  end

  test "reads the page number from the URL, or uses page 1", %{conn: conn} do
    test_pid = self()

    stub(MockClient, :search, fn "artist", page ->
      send(test_pid, {:searched_page, page})
      {:error, :not_found}
    end)

    for {param, page} <- [
          {"page=2.5", 2},
          {"page=999999", 999_999},
          {"page=", 1},
          {"page=abc", 1},
          {"page=2a", 1},
          {"page=0", 1},
          {"page=-1", 1},
          {"page[]=2", 1}
        ] do
      Cachex.clear!(:setlist_fm_search_cache)
      {:ok, _view, _html} = live(conn, "/setlists?query=artist&#{param}")
      assert_received {:searched_page, ^page}, "#{param} did not search page #{page}"
    end
  end

  describe "likely setlist card" do
    defp expect_band_shows(newest_date, page \\ 1) do
      setlists =
        for {artist, count} <- [{"Other", 4}, {"The Band", 3}], days_before <- 0..(count - 1) do
          %{
            artist: artist,
            artist_id: artist,
            id: Ecto.UUID.generate(),
            date: Date.add(newest_date, -days_before),
            venue: %{name: "V", location: %{city: "C", state: nil, country: "US"}},
            song_count: 5,
            songs: Enum.map(~w(a b c d e), &%{title: &1})
          }
        end

      expect(MockClient, :search, 1, fn "the band", ^page ->
        {:ok, %{setlists: setlists, pagination: %{page: page, total: 40, items_per_page: 20}}}
      end)
    end

    test "is above the results on page 1 and opens the list without searching again", %{conn: conn} do
      expect_band_shows(Date.utc_today())

      {:ok, view, _html} = live(conn, ~p"/setlists?query=the+band")

      assert has_element?(view, "#likely-setlist-card h2", "Seeing The Band soon?")

      assert has_element?(
               view,
               "#likely-setlist-card p",
               "Learn the songs they've played most at their last 3 shows."
             )

      assert has_element?(view, "h2", "Or pick one night")
      refute has_element?(view, "h2", "Search Results")

      {:ok, likely_view, _html} =
        view
        |> element("#likely-setlist-card a", "See the likely setlist")
        |> render_click()
        |> follow_redirect(conn, "/likely-setlist?query=the+band")

      assert has_element?(likely_view, "h1", "The Band")
    end

    test "has the usual setlist heading when the last show is over a year old", %{conn: conn} do
      expect_band_shows(Date.shift(Date.utc_today(), year: -2))

      {:ok, view, _html} = live(conn, ~p"/setlists?query=the+band")

      assert has_element?(view, "#likely-setlist-card h2", "The Band's usual setlist")
    end

    test "is not shown on page 2", %{conn: conn} do
      expect_band_shows(Date.utc_today(), 2)

      {:ok, view, _html} = live(conn, ~p"/setlists?query=the+band&page=2")

      refute has_element?(view, "#likely-setlist-card")
      assert has_element?(view, "h2", "Search Results")
    end
  end
end
