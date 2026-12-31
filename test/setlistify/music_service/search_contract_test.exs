defmodule Setlistify.MusicService.SearchContractTest do
  @moduledoc """
  What every music provider must do with the songs a search returns, whatever its API looks like.

  The tests run for each module that implements `Setlistify.MusicService.API`, so a new provider fails here
  until it has an `adapter/1` clause. An adapter turns the songs below into the provider's JSON. It can repeat a
  wrong guess about the real API, so each provider also needs a test against a recorded response.
  """
  # async: false because DeveloperTokenManager is a named process
  use ExUnit.Case, async: false

  alias Setlistify.AppleMusic
  alias Setlistify.MusicService
  alias Setlistify.Spotify

  # The test environment has no Apple Music key, so DeveloperTokenManager logs that it is disabled
  @moduletag :capture_log

  {:ok, modules} = :application.get_key(:setlistify, :modules)

  providers =
    for module <- modules,
        behaviours = :attributes |> module.module_info() |> Keyword.get_values(:behaviour) |> List.flatten(),
        MusicService.API in behaviours,
        do: module

  # Guards against the lookup above silently finding nothing
  test "finds the providers" do
    assert AppleMusic.API in unquote(providers)
  end

  for provider <- providers do
    describe inspect(provider) do
      @describetag provider: provider

      test "picks the explicit version over a clean one", %{provider: provider} do
        assert pick(provider, [
                 song("clean", explicit: false),
                 song("another clean copy", explicit: false),
                 song("short cut", ms: 73_000, album: "Party Mix"),
                 song("other song", title: "A Milli"),
                 song("explicit", ms: 193_000, album: "Deluxe")
               ]) == "explicit"
      end

      test "picks an explicit version of a different length from the same album", %{provider: provider} do
        assert pick(provider, [song("clean", explicit: false, ms: 247_000), song("explicit", ms: 299_000)]) == "explicit"
      end

      test "finds an explicit version that is tenth in the results", %{provider: provider} do
        others = for n <- 2..9, do: song("other #{n}", title: "Other #{n}")
        assert pick(provider, [song("clean", explicit: false)] ++ others ++ [song("explicit")]) == "explicit"
      end

      test "keeps the top result when nothing explicit is the same recording", %{provider: provider} do
        assert pick(provider, [
                 song("top", explicit: false),
                 song("other song", title: "A Milli"),
                 song("live version", ms: 198_000, album: "Live")
               ]) == "top"
      end

      test "never swaps in another artist's song", %{provider: provider} do
        assert pick(provider, [song("top", explicit: false), song("namesake", artist: "Someone Else")]) == "top"
      end
    end
  end

  defp song(id, attrs) do
    Enum.into(attrs, %{id: id, title: "Uproar", artist: "Lil Wayne", album: "Tha Carter V", explicit: true, ms: 194_000})
  end

  defp song(id), do: song(id, [])

  defp pick(provider, songs) do
    adapter = adapter(provider)
    Req.Test.stub(adapter.stub, &Req.Test.json(&1, adapter.response.(songs, &1.query_params)))

    %{track_id: id} = Module.concat(provider, ExternalClient).search_for_track(adapter.session, "Lil Wayne", "Uproar")
    id
  end

  # `response` returns only as many songs as the request asks for, as the real API does
  defp adapter(AppleMusic.API) do
    start_supervised!(AppleMusic.DeveloperTokenManager)

    %{
      stub: MyAppleMusicStub,
      session: %AppleMusic.UserSession{user_token: "token", user_id: "user", storefront: "us"},
      response: fn songs, params ->
        data =
          for song <- take(songs, params["limit"], 5) do
            attributes = %{"name" => song.title, "artistName" => song.artist, "albumName" => song.album}
            rating = if song.explicit, do: "explicit", else: "clean"

            %{
              "id" => song.id,
              "attributes" => Map.merge(attributes, %{"contentRating" => rating, "durationInMillis" => song.ms})
            }
          end

        %{"results" => %{"songs" => %{"data" => data}}}
      end
    }
  end

  defp adapter(Spotify.API) do
    %{
      stub: MySpotifyStub,
      session: %Spotify.UserSession{
        access_token: "token",
        refresh_token: "refresh",
        expires_at: 0,
        user_id: "user",
        username: "User"
      },
      response: fn songs, params ->
        items =
          for song <- take(songs, params["limit"], 5) do
            %{
              "uri" => song.id,
              "name" => song.title,
              "artists" => [%{"name" => song.artist}],
              "album" => %{"name" => song.album},
              "explicit" => song.explicit,
              "duration_ms" => song.ms
            }
          end

        %{"tracks" => %{"items" => items}}
      end
    }
  end

  defp adapter(provider),
    do: flunk("#{inspect(provider)} has no search contract adapter. Add an adapter/1 clause for it.")

  defp take(songs, nil, default), do: Enum.take(songs, default)
  defp take(songs, limit, _default), do: Enum.take(songs, String.to_integer(limit))
end
