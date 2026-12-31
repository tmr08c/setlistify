defmodule Setlistify.AppleMusic.API.ExternalClient do
  @moduledoc false
  @behaviour Setlistify.AppleMusic.API

  alias Setlistify.AppleMusic.DeveloperTokenManager
  alias Setlistify.AppleMusic.UserSession

  require Logger
  require OpenTelemetry.Tracer

  # Versions of a recording on different albums run within about a second of each other; live versions and remixes don't
  @same_recording_ms 3_000

  # Apple has no field for this. It only adds "[Mixed]" or "(Mixed)" to the title of a cut from a DJ mix
  @dj_mix_label ~r/ [\[(]mixed[\])]$/i

  defp client(%UserSession{user_token: user_token}) do
    developer_token = DeveloperTokenManager.get_token()

    default_opts = [
      base_url: "https://api.music.apple.com",
      headers: [
        {"Authorization", "Bearer #{developer_token}"},
        {"Music-User-Token", user_token}
      ]
    ]

    config_opts = Application.get_env(:setlistify, :apple_music_req_options, [])

    Req.new()
    |> OpentelemetryReq.attach(propagate_trace_headers: true)
    |> Req.merge(Keyword.merge(default_opts, config_opts))
  end

  defp with_developer_token_refresh(user_session, request_fn, context) do
    req = client(user_session)

    case request_fn.(req) do
      {:ok, %{status: 401}} ->
        Logger.warning("401 during #{context}, regenerating developer token and retrying")

        OpenTelemetry.Tracer.with_span "Setlistify.AppleMusic.API.ExternalClient.with_developer_token_refresh" do
          DeveloperTokenManager.regenerate_token()
          new_req = client(user_session)

          case request_fn.(new_req) do
            {:ok, %{status: 401}} ->
              Logger.error(
                "Received 401 after developer token regeneration during #{context} — will not retry",
                %{user_id: user_session.user_id}
              )

              OpenTelemetry.Tracer.set_status(:error, "Unauthorized after token regeneration")
              {:error, :unauthorized}

            other ->
              OpenTelemetry.Tracer.set_status(:ok, "")
              other
          end
        end

      other ->
        other
    end
  end

  def build_user_session(user_token, storefront, user_id) do
    {:ok, %UserSession{user_token: user_token, storefront: storefront, user_id: user_id}}
  end

  def search_for_track(user_session, artist, track, cover_artist \\ nil) do
    OpenTelemetry.Tracer.with_span "Setlistify.AppleMusic.API.ExternalClient.search_for_track" do
      case do_search_for_track(user_session, artist, track) do
        {:ok, %{track_id: _} = result} ->
          result

        {:ok, :no_match} when is_binary(cover_artist) ->
          OpenTelemetry.Tracer.set_attributes([{"search.fallback", "cover_artist"}])

          case do_search_for_track(user_session, cover_artist, track) do
            {:ok, %{track_id: _} = result} -> result
            {:ok, :no_match} -> nil
            {:error, _} = error -> error
          end

        {:ok, :no_match} ->
          nil

        {:error, _} = error ->
          error
      end
    end
  rescue
    error ->
      Logger.error("Exception during Apple Music search: #{inspect(error)}")
      OpenTelemetry.Tracer.record_exception(error)
      OpenTelemetry.Tracer.set_status(:error, "Exception: #{Exception.message(error)}")
      nil
  end

  defp do_search_for_track(user_session, artist, track) do
    request_fn = fn req ->
      Req.get(req,
        url: "/v1/catalog/#{user_session.storefront}/search",
        params: %{
          term: "#{artist} #{track}",
          types: "songs",
          limit: 10,
          "include[songs]": "artists"
        }
      )
    end

    case with_developer_token_refresh(user_session, request_fn, "track search") do
      {:ok, %{status: 200} = resp} ->
        songs =
          resp.body |> Map.get("results", %{}) |> Map.get("songs", %{}) |> Map.get("data", [])

        evaluate_search_result(songs, artist, track)

      {:error, _} = error ->
        error

      {:ok, response} ->
        Logger.error("Unexpected response from Apple Music search: #{inspect(response)}")
        {:error, :unexpected_response}
    end
  end

  # Apple often ranks a clean version or a DJ-mix cut first, so swap it for the version people expect
  defp best_version([top | _] = songs) do
    full_songs = Enum.reject(songs, &(&1["attributes"]["name"] =~ @dj_mix_label))
    top = Enum.find(full_songs, top, &same_song?(top, &1))

    Enum.find(full_songs, top, &(&1["attributes"]["contentRating"] == "explicit" and same_recording?(top, &1)))
  end

  defp same_song?(%{"attributes" => a}, %{"attributes" => b}) do
    base_title(a["name"]) == base_title(b["name"]) and artist_match?(a["artistName"], b["artistName"])
  end

  defp base_title(name), do: name |> String.replace(@dj_mix_label, "") |> String.downcase()

  defp same_recording?(%{"attributes" => a} = song_a, %{"attributes" => b} = song_b) do
    same_song?(song_a, song_b) and
      (a["albumName"] == b["albumName"] or abs(a["durationInMillis"] - b["durationInMillis"]) <= @same_recording_ms)
  end

  defp evaluate_search_result([], artist, track) do
    Logger.warning("No search results", %{artist: artist, track: track})

    OpenTelemetry.Tracer.set_attributes([{"search.outcome", "no_results"}])
    {:ok, :no_match}
  end

  defp evaluate_search_result([top | _] = songs, artist, track) do
    song = best_version(songs)
    result_artist = get_in(song, ["attributes", "artistName"])

    credited_artists =
      for %{"attributes" => %{"name" => name}} <- get_in(song, ["relationships", "artists", "data"]) || [],
          do: name

    if Enum.any?([result_artist | credited_artists], &artist_match?(artist, &1)) do
      OpenTelemetry.Tracer.set_attributes([
        {"track.id", song["id"]},
        {"search.outcome", "match"}
      ])

      if song != top, do: OpenTelemetry.Tracer.set_attributes([{"search.swapped_from", top["id"]}])

      {:ok, %{track_id: song["id"]}}
    else
      returned_artists = Enum.join(credited_artists, ", ")
      returned_track = get_in(song, ["attributes", "name"])

      Logger.warning("Rejected search result: artist mismatch", %{
        queried_artist: artist,
        returned_artist: result_artist,
        returned_artists: returned_artists,
        returned_track: returned_track,
        track: track
      })

      OpenTelemetry.Tracer.set_attributes([{"search.outcome", "rejected_artist_mismatch"}])

      OpenTelemetry.Tracer.add_event("search.result_rejected", [
        {"reason", "artist_mismatch"},
        {"queried_artist", artist},
        {"returned_artist", result_artist || ""},
        {"returned_artists", returned_artists},
        {"returned_track", returned_track || ""},
        {"track", track}
      ])

      {:ok, :no_match}
    end
  end

  defp artist_match?(_queried, nil), do: false

  defp artist_match?(queried, returned) do
    String.equivalent?(normalize_artist(queried), normalize_artist(returned))
  end

  defp normalize_artist(name), do: name |> String.downcase() |> String.trim()

  def create_playlist(user_session, name, description, track_ids) do
    OpenTelemetry.Tracer.with_span "Setlistify.AppleMusic.API.ExternalClient.create_playlist" do
      Logger.info("Creating playlist", %{name: name, user_id: user_session.user_id})

      request_fn = fn req ->
        Req.post(req,
          url: "/v1/me/library/playlists",
          json: %{
            attributes: %{name: name, description: description},
            relationships: %{tracks: %{data: Enum.map(track_ids, &%{id: &1, type: "songs"})}}
          }
        )
      end

      case with_developer_token_refresh(user_session, request_fn, "playlist creation") do
        {:ok, %{status: 201, body: %{"data" => [%{"id" => playlist_id} | _]}}} ->
          external_url = "https://music.apple.com/library/playlist/#{playlist_id}"

          OpenTelemetry.Tracer.set_attributes([
            {"playlist.id", playlist_id},
            {"playlist.url", external_url}
          ])

          OpenTelemetry.Tracer.set_status(:ok, "")

          Logger.info("Playlist created successfully", %{
            playlist_id: playlist_id,
            name: name
          })

          {:ok, %{id: playlist_id, external_url: external_url}}

        {:ok, %{status: 201}} ->
          Logger.error("Unreadable response creating playlist")
          OpenTelemetry.Tracer.set_status(:error, "Unreadable response")
          {:error, :playlist_unconfirmed}

        {:error, reason} when is_atom(reason) ->
          OpenTelemetry.Tracer.set_status(:error, inspect(reason))
          {:error, reason}

        {:error, exception} ->
          Logger.error("Request failed creating playlist: #{inspect(exception)}")
          OpenTelemetry.Tracer.set_status(:error, inspect(exception))
          {:error, :playlist_unconfirmed}

        {:ok, response} ->
          Logger.error("Unexpected response creating playlist: #{inspect(response)}")

          OpenTelemetry.Tracer.set_status(
            :error,
            "Unexpected response: status #{response.status}"
          )

          {:error, :playlist_creation_failed}
      end
    end
  end
end
