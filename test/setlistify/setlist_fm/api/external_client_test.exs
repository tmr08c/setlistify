defmodule Setlistify.SetlistFm.API.ExternalClientTest do
  use Setlistify.DataCase, async: true

  alias Setlistify.SetlistFm.API.ExternalClient

  setup do
    Req.Test.verify_on_exit!()
    :ok
  end

  @search_response fixture_dir() |> Path.join("setlist_fm_search_response.json") |> File.read!()
  test "search/2" do
    Req.Test.expect(MySetlistFmStub, fn
      %{request_path: "/rest/1.0/search/setlists", method: "GET"} = conn ->
        assert conn.params["artistName"] == "modest mouse"
        assert conn.params["p"] == "1"

        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(JSON.decode!(@search_response)))
    end)

    assert {:ok, %{setlists: setlists, pagination: pagination}} =
             ExternalClient.search("modest mouse", 1)

    [event | _] = setlists

    assert length(setlists) == 20
    assert event.artist == "Modest Mouse"
    assert event.venue.name == "9:30 Club"
    assert event.date == Date.new!(2022, 12, 20)
    assert event.id

    # Check total song count - the first setlist has 15 + 5 = 20 songs total
    assert event.song_count == 20

    # Check venue location
    assert event.venue.location.city == "Washington"
    assert event.venue.location.state == "DC"
    assert event.venue.location.country == "United States"

    assert event.artist_id == "a96ac800-bfcb-412a-8a63-0a98df600700"

    # Intro tapes are still counted, but are not songs the band played
    with_tape = Enum.find(setlists, &(&1.id == "23bc88af"))
    assert with_tape.song_count == 23
    assert length(with_tape.songs) == 22

    # Check pagination metadata
    assert pagination.page == 1
    assert pagination.total == 1419
    assert pagination.items_per_page == 20
  end

  test "search/2 on a later page, with the details setlist.fm leaves out" do
    show = fn id, city, sets ->
      %{
        "artist" => %{"name" => "Test Artist"},
        "eventDate" => "01-02-2023",
        "id" => id,
        "venue" => %{"name" => "Test Venue", "city" => city},
        "sets" => %{"set" => sets}
      }
    end

    response = %{
      "setlist" => [
        # Only some countries have a state code
        show.("no-state", %{"name" => "London", "country" => %{"name" => "United Kingdom"}}, []),
        show.("no-city", %{}, []),
        show.("empty-sets", %{"name" => "Austin"}, [
          %{"name" => "No songs", "song" => []},
          %{"name" => "No song key"},
          %{"name" => "Songs", "song" => [%{"name" => "Song 1"}, %{"name" => "Song 2"}]}
        ])
      ],
      "page" => 3,
      "total" => 50,
      "itemsPerPage" => 20
    }

    Req.Test.expect(MySetlistFmStub, fn
      %{request_path: "/rest/1.0/search/setlists", method: "GET"} = conn ->
        assert conn.params["p"] == "3"
        Req.Test.json(conn, response)
    end)

    assert {:ok, %{setlists: [no_state, no_city, empty_sets], pagination: pagination}} =
             ExternalClient.search("test artist", 3)

    assert pagination == %{page: 3, total: 50, items_per_page: 20}

    assert no_state.artist_id == nil
    assert no_state.venue.location == %{city: "London", state: nil, country: "United Kingdom"}

    assert no_city.venue.location == %{city: "Unknown", state: nil, country: "Unknown"}
    assert no_city.song_count == 0

    assert empty_sets.song_count == 2
    assert empty_sets.songs == [%{title: "Song 1"}, %{title: "Song 2"}]
  end

  @not_found_response fixture_dir()
                      |> Path.join("setlist_fm_search_404_response.json")
                      |> File.read!()
  test "search/2 returns not found when there are no results, or no such page (404)" do
    Req.Test.expect(MySetlistFmStub, fn
      %{request_path: "/rest/1.0/search/setlists", method: "GET"} = conn ->
        assert conn.params["artistName"] == "nonexistent"
        assert conn.params["p"] == "2000"

        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.send_resp(404, @not_found_response)
    end)

    assert {:error, :not_found} = ExternalClient.search("nonexistent", 2000)
  end

  @get_response fixture_dir() |> Path.join("setlist_fm_setlist_response.json") |> File.read!()
  test "get_setlist/1" do
    id = Ecto.UUID.generate()

    Req.Test.expect(MySetlistFmStub, fn %{
                                          request_path: "/rest/1.0/setlist/" <> rest,
                                          method: "GET"
                                        } =
                                          conn ->
      assert rest == id

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(JSON.decode!(@get_response)))
    end)

    assert {:ok, result} = ExternalClient.get_setlist(id)

    assert result.artist == "Modest Mouse"
    assert result.venue.name == "Terminal 5"
    assert result.venue.location.city == "New York"
    assert result.venue.location.state == "NY"
    assert result.venue.location.country == "United States"
    assert result.date == Date.new!(2022, 12, 19)
    assert length(result.sets) == 3
    assert Enum.count(result.sets, & &1.encore) == 1

    for %{songs: songs} <- result.sets do
      assert length(songs) > 0
    end
  end

  @get_with_cover_response fixture_dir()
                           |> Path.join("setlist_fm_setlist_with_cover_response.json")
                           |> File.read!()
  test "get_setlist/1 surfaces cover_artist on songs originally performed by another band" do
    id = "4375bf0b"

    Req.Test.expect(
      MySetlistFmStub,
      fn %{request_path: "/rest/1.0/setlist/" <> rest, method: "GET"} = conn ->
        assert rest == id

        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.send_resp(200, @get_with_cover_response)
      end
    )

    assert {:ok, result} = ExternalClient.get_setlist(id)
    assert result.artist == "Tim Kasher"

    songs = result.sets |> Enum.flat_map(& &1.songs) |> Map.new(&{&1.title, &1})

    assert songs["Anonymity"] == %{title: "Anonymity"}
    assert songs["Strays"] == %{title: "Strays"}
    assert songs["Needy"] == %{title: "Needy", cover_artist: "The Good Life"}

    assert songs["Driftwood: A Fairy Tale"] == %{
             title: "Driftwood: A Fairy Tale",
             cover_artist: "Cursive"
           }
  end

  describe "error handling" do
    test "search/2 returns error tuple on unexpected status" do
      Req.Test.expect(MySetlistFmStub, fn
        %{request_path: "/rest/1.0/search/setlists", method: "GET"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(429, JSON.encode!(%{error: "Rate Limited"}))
      end)

      assert {:error, {:api_error, "HTTP 429"}} = ExternalClient.search("test artist", 1)
    end

    @tag :capture_log
    test "search/2 returns error tuple on network failure" do
      Req.Test.expect(MySetlistFmStub, fn
        %{request_path: "/rest/1.0/search/setlists", method: "GET"} = _conn ->
          raise "network failure"
      end)

      assert {:error, {:api_error, _}} = ExternalClient.search("test artist", 1)
    end

    test "get_setlist/1 returns error tuple on 404" do
      id = Ecto.UUID.generate()

      Req.Test.expect(MySetlistFmStub, fn
        %{request_path: "/rest/1.0/setlist/" <> ^id, method: "GET"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(404, JSON.encode!(%{error: "Not Found"}))
      end)

      assert {:error, :not_found} = ExternalClient.get_setlist(id)
    end

    test "get_setlist/1 returns error tuple on server error" do
      id = Ecto.UUID.generate()

      Req.Test.expect(MySetlistFmStub, fn
        %{request_path: "/rest/1.0/setlist/" <> ^id, method: "GET"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(503, JSON.encode!(%{error: "Service Unavailable"}))
      end)

      assert {:error, :network_error} = ExternalClient.get_setlist(id)
    end
  end
end
