defmodule Setlistify.LikelySetlistTest do
  use Setlistify.DataCase, async: true

  alias Setlistify.LikelySetlist
  alias Setlistify.SetlistFm.API.ExternalClient

  @fixture fixture_dir() |> Path.join("setlist_fm_search_response.json") |> File.read!()
  @songs ~w(a b c d e)

  defp show(date, titles, attrs \\ []) do
    Enum.into(attrs, %{
      artist: "The Band",
      artist_id: "band",
      id: Ecto.UUID.generate(),
      date: date,
      venue: %{name: "V", location: %{city: "C", state: nil, country: "US"}},
      song_count: length(titles),
      songs: Enum.map(titles, &%{title: &1})
    })
  end

  # One show a day from January 1, 2024
  defp shows(count, titles \\ @songs, attrs \\ []) do
    for day <- 1..count, do: show(Date.add(~D[2023-12-31], day), titles, attrs)
  end

  defp build!(setlists, query \\ "the band") do
    assert {:ok, likely} = LikelySetlist.build(setlists, query)
    likely
  end

  defp titles(likely), do: Enum.map(likely.sets, fn set -> {set.name, Enum.map(set.songs, & &1.title)} end)

  test "the Modest Mouse fixture gives 15, 2 and 3 songs from 10 shows" do
    Req.Test.expect(MySetlistFmStub, &Req.Test.json(&1, JSON.decode!(@fixture)))
    {:ok, %{setlists: setlists}} = ExternalClient.search("modest mouse", 1)

    likely = build!(setlists, "modest mouse")

    assert %{
             artist: "Modest Mouse",
             show_count: 10,
             song_count: 20,
             expected_count: 18,
             first_show: ~D[2022-12-09],
             last_show: ~D[2022-12-20]
           } = likely

    assert titles(likely) == [
             {"Every night",
              [
                "Teeth Like God's Shoeshine",
                "Heart Cooks Brain",
                "Convenient Parking",
                "Lounge (Closing Time)",
                "Jesus Christ Was an Only Child",
                "Doin' the Cockroach",
                "Cowboy Dan",
                "Trailer Trash",
                "Out of Gas",
                "Long Distance Drunk",
                "Shit Luck",
                "Trucker's Atlas",
                "Polar Opposites",
                "Bankrupt on Selling",
                "Styrofoam Boots/It's All Nice on Ice, Alright"
              ]},
             {"Most nights",
              ["Whenever You Breathe Out, I Breathe In (Positive Negative)", "Five Stop Mother Superior Rain"]},
             {"Some nights", ["Edit the Sad Parts", "Night on the Sun", "Breakthrough"]}
           ]

    assert [_, %{songs: [%{times_played: 5}, five_stop]}, %{subtitle: "Expect about 1 of these"}] = likely.sets
    assert %{times_played: 8, cover_artist: "The Flaming Lips"} = five_stop
  end

  test "needs 3 shows with at least 5 named songs" do
    short = [
      show(~D[2024-02-01], ~w(a b c d)),
      show(~D[2024-02-02], ["a", "b", "c", "d", "", nil]),
      show(~D[2024-02-03], [])
    ]

    for setlists <- [[], shows(2), shows(2) ++ short] do
      assert LikelySetlist.build(setlists, "the band") == {:error, :not_enough_shows}
    end

    assert %{show_count: 3, first_show: ~D[2024-01-01], last_show: ~D[2024-01-03]} = build!(short ++ shows(3))
  end

  test "uses only the 10 newest shows, whatever order they arrive in" do
    old = for day <- 1..2, do: show(Date.new!(2023, 12, day), ~w(v w x y z))
    likely = build!(Enum.take_every(shows(10), 2) ++ old ++ Enum.drop_every(shows(10), 2))

    assert %{show_count: 10, first_show: ~D[2024-01-01], last_show: ~D[2024-01-10]} = likely
    assert titles(likely) == [{"Every night", @songs}]
  end

  # The dates are picked so that comparing the Date structs themselves, in either direction, picks the wrong songs
  test "songs tied at the cut-off go by most recently played, then by position in the set" do
    setlists = [
      show(~D[2024-02-01], ~w(f g a b c)),
      show(~D[2024-02-15], ~w(z y x a b c)),
      show(~D[2024-01-31], ~w(d e a b c))
    ]

    assert titles(build!(setlists)) == [{"Every night", ~w(a b c)}, {"Some nights", ~w(z y)}]
  end

  test "the list is as long as the median show, rounded down" do
    lengths = fn counts ->
      setlists =
        for {count, day} <- Enum.with_index(counts, 1), do: show(Date.new!(2024, 1, day), Enum.map(1..count, &"#{&1}"))

      build!(setlists).song_count
    end

    # The mean of these is 10
    assert lengths.([20, 5, 5]) == 5
    assert lengths.([5, 5, 6, 6]) == 5
  end

  test "a song counts once per show, ignoring case, and takes its newest spelling and cover" do
    newest = %{
      show(~D[2024-03-01], [])
      | songs: [%{title: "A", cover_artist: "Them"} | Enum.map(~w(b c d e), &%{title: &1})]
    }

    likely = build!([newest | shows(2, ["a", "A" | ~w(b c d e)])])

    assert [%{songs: [first | _] = songs}] = likely.sets
    assert first == %{title: "A", cover_artist: "Them", times_played: 3}
    assert length(songs) == 5
  end

  test "prefers the artist whose name matches the search, ignoring case, to one with more shows" do
    tribute = shows(4, @songs, artist: "The Band Tribute", artist_id: "tribute")

    assert %{artist: "The Band", show_count: 3} = build!(tribute ++ shows(3), "THE BAND")
  end

  test "otherwise takes the artist with the most shows, also between two with the same name" do
    namesake = shows(3, @songs, artist_id: "namesake")

    assert build!(namesake ++ shows(4), "the band").show_count == 4
    assert build!(shows(3, @songs, artist: "Other", artist_id: "other") ++ shows(4), "band").artist == "The Band"
  end

  test "keeps different artists without an id apart" do
    setlists = shows(2, @songs, artist_id: nil) ++ shows(2, @songs, artist: "Other", artist_id: nil)

    assert LikelySetlist.build(setlists, "band") == {:error, :not_enough_shows}
  end

  test "a band that never repeats a song still gets a list, with a low expected count" do
    setlists = for day <- 1..10, do: show(Date.new!(2024, 1, day), Enum.map(1..6, &"#{day}-#{&1}"))

    likely = build!(setlists)

    assert %{song_count: 6, expected_count: 1} = likely
    assert titles(likely) == [{"Some nights", Enum.map(1..6, &"10-#{&1}")}]
  end

  test "expects at least 1 song from a group, however rarely its songs are played" do
    likely =
      build!(for {extra, day} <- Enum.with_index(~w(x y z), 1), do: show(Date.new!(2024, 1, day), ~w(a b c d) ++ [extra]))

    # One song, played at 1 of 3 shows
    assert [_every, %{name: "Some nights", subtitle: "Expect about 1 of these"}] = likely.sets
  end

  test "out_of_date?/2 is false at exactly one year and true a day later" do
    refute LikelySetlist.out_of_date?(%{last_show: ~D[2023-06-01]}, ~D[2024-06-01])
    assert LikelySetlist.out_of_date?(%{last_show: ~D[2023-05-31]}, ~D[2024-06-01])
  end
end
