defmodule Setlistify.LikelySetlist do
  @moduledoc """
  Works out what an artist will probably play next from the shows on a page of search results.
  """

  alias Setlistify.SetlistFm

  @max_shows 10
  @min_shows 3
  # Shows with fewer songs have no setlist yet, or are VIP soundchecks
  @min_songs 5

  @type song() :: %{
          :title => String.t(),
          :times_played => pos_integer(),
          optional(:cover_artist) => String.t()
        }

  @type t() :: %{
          artist: String.t(),
          show_count: pos_integer(),
          first_show: Date.t(),
          last_show: Date.t(),
          varied?: boolean(),
          sets: [%{name: String.t(), subtitle: String.t(), songs: [song()]}]
        }

  @doc """
  Builds the likely setlist of one artist in the results: the one whose name matches `query`, ignoring case, or else
  the one with the most shows. Returns `{:error, :not_enough_shows}` when that artist has fewer than
  #{@min_shows} shows with at least #{@min_songs} named songs.
  """
  @spec build([SetlistFm.API.search_result()], String.t()) :: {:ok, t()} | {:error, :not_enough_shows}
  def build(setlists, query) do
    shows =
      setlists
      |> by_one_artist(query)
      |> Enum.map(&%{&1 | songs: playable_songs(&1.songs)})
      |> Enum.reject(&(length(&1.songs) < @min_songs))
      |> Enum.sort_by(& &1.date, {:desc, Date})
      |> Enum.take(@max_shows)

    if length(shows) < @min_shows, do: {:error, :not_enough_shows}, else: {:ok, from_shows(shows)}
  end

  @spec out_of_date?(t(), Date.t()) :: boolean()
  def out_of_date?(%{last_show: last_show}, today), do: Date.before?(last_show, Date.shift(today, year: -1))

  # Artists are told apart by name too, because artist_id can be nil. The newest show, listed first, settles a tie.
  defp by_one_artist(setlists, query) do
    name = String.downcase(query)

    setlists
    |> Enum.group_by(&{&1.artist_id, &1.artist})
    |> Map.values()
    |> Enum.max_by(
      fn [newest | _] = shows ->
        {String.downcase(newest.artist) == name, length(shows), Date.to_gregorian_days(newest.date)}
      end,
      fn -> [] end
    )
  end

  # setlist.fm lists songs nobody recognised without a name
  defp playable_songs(songs) do
    songs
    |> Enum.reject(&(&1.title == ""))
    |> Enum.uniq_by(&song_key/1)
  end

  defp song_key(song), do: String.downcase(song.title)

  defp from_shows([newest | _] = shows) do
    show_count = length(shows)
    song_count = shows |> Enum.map(&length(&1.songs)) |> median()
    songs = shows |> rank_songs() |> Enum.take(song_count)

    %{
      artist: newest.artist,
      show_count: show_count,
      first_show: List.last(shows).date,
      last_show: newest.date,
      # An average show has fewer than half of these songs
      varied?: Enum.sum_by(songs, & &1.times_played) * 2 < song_count * show_count,
      sets: group_songs(songs, show_count)
    }
  end

  defp median(counts) do
    sorted = Enum.sort(counts)
    size = length(sorted)
    div(Enum.at(sorted, div(size - 1, 2)) + Enum.at(sorted, div(size, 2)), 2)
  end

  defp rank_songs(shows) do
    plays =
      for show <- shows, {song, index} <- Enum.with_index(show.songs) do
        %{song: song, date: show.date, position: index / length(show.songs)}
      end

    plays
    |> Enum.group_by(&song_key(&1.song))
    |> Enum.map(fn {_key, [latest | _] = plays} ->
      times_played = length(plays)

      %{
        song: Map.put(latest.song, :times_played, times_played),
        times_played: times_played,
        last_played: latest.date,
        position: Enum.sum_by(plays, & &1.position) / times_played
      }
    end)
    |> Enum.sort_by(&{-&1.times_played, -Date.to_gregorian_days(&1.last_played), &1.position, &1.song.title})
  end

  defp group_songs(songs, show_count) do
    {every, rest} = Enum.split_with(songs, &(&1.times_played == show_count))
    {most, some} = Enum.split_with(rest, &(&1.times_played * 2 >= show_count))

    for {name, subtitle, [_ | _] = songs} <- [
          {"Every night", "In the order they usually play them", every},
          {"Most nights", "At half their shows or more", most},
          {"Some nights", "At fewer than half their shows", some}
        ] do
      %{name: name, subtitle: subtitle, songs: songs |> Enum.sort_by(& &1.position) |> Enum.map(& &1.song)}
    end
  end
end
