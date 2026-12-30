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
             varied?: false,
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

    assert [_, %{songs: [%{times_played: 5}, five_stop]}, %{subtitle: "At fewer than half their shows"}] = likely.sets
    assert %{times_played: 8, cover_artist: "The Flaming Lips"} = five_stop
  end

  test "needs 3 shows with at least 5 named songs" do
    short = [
      show(~D[2024-02-01], ~w(a b c d)),
      show(~D[2024-02-02], ["a", "b", "c", "d", ""]),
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
      show(~D[2024-01-31], ~w(d e a b h))
    ]

    assert titles(build!(setlists)) == [{"Every night", ~w(a b)}, {"Most nights", ["c"]}, {"Some nights", ~w(z y)}]
  end

  test "a tie in plays goes to the song played last, not the one first played last" do
    setlists =
      for {song, day} <- Enum.with_index(~w(a b b a), 1), do: show(Date.new!(2024, 1, day), ~w(c d e f) ++ [song])

    assert titles(build!(setlists)) == [{"Every night", ~w(c d e f)}, {"Most nights", ["a"]}]
  end

  test "the list is as long as the median show, rounded down" do
    lengths = fn counts ->
      setlists =
        for {count, day} <- Enum.with_index(counts, 1), do: show(Date.new!(2024, 1, day), Enum.map(1..count, &"#{&1}"))

      Enum.sum_by(build!(setlists).sets, &length(&1.songs))
    end

    # The mean of these is 10
    assert lengths.([20, 5, 5]) == 5
    assert lengths.([5, 5, 8, 8]) == 6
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

  test "picks the artist whose name matches the search, or else the one with the most shows" do
    other = &shows(&1, @songs, artist: "Other", artist_id: nil)
    move = fn shows, days -> Enum.map(shows, &%{&1 | date: Date.add(&1.date, days)}) end
    namesake = 3 |> shows(@songs, artist_id: "namesake") |> move.(7)

    assert %{artist: "The Band", show_count: 4} = build!(other.(5) ++ namesake ++ shows(4), "THE BAND")
    assert %{artist: "Other"} = build!(move.(shows(3), 7) ++ other.(4), "band")

    # A tie goes to the artist who played last
    assert %{artist: "Other"} = build!(move.(other.(3), 7) ++ shows(3), "band")
    assert %{artist: "The Band"} = build!(move.(shows(3), 7) ++ other.(3), "band")
  end

  test "keeps different artists without an id apart" do
    setlists = shows(2, @songs, artist_id: nil) ++ shows(2, @songs, artist: "Other", artist_id: nil)

    assert LikelySetlist.build(setlists, "band") == {:error, :not_enough_shows}
  end

  test "out_of_date?/2 is false at exactly one year and true a day later" do
    refute LikelySetlist.out_of_date?(%{last_show: ~D[2023-06-01]}, ~D[2024-06-01])
    assert LikelySetlist.out_of_date?(%{last_show: ~D[2023-05-31]}, ~D[2024-06-01])
  end
end
