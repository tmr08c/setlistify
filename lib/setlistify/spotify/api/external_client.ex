defmodule Setlistify.Spotify.API.ExternalClient do
  @moduledoc false
  @behaviour Setlistify.Spotify.API

  alias Setlistify.Spotify.SessionManager
  alias Setlistify.Spotify.UserSession

  require Logger
  require OpenTelemetry.Tracer

  @session_request_opts [
    # `:connect_options` can't be combined with `:finch`, so the connect timeout is set on the pool
    finch: [pool_timeout: 500, conn_opts: [transport_opts: [timeout: 1500]]],
    receive_timeout: 2500,
    retry: false
  ]

  # Versions of a recording on different albums run within about a second of each other; live versions and remixes don't
  @same_recording_ms 3_000

  @doc false
  def session_request_opts, do: @session_request_opts

  defp client(%UserSession{access_token: token}, endpoint \\ "https://api.spotify.com/v1/") do
    default_opts = [base_url: endpoint, auth: {:bearer, token}]
    config_opts = Application.get_env(:setlistify, :spotify_req_options, [])

    Req.new()
    |> OpentelemetryReq.attach(propagate_trace_headers: true)
    |> Req.merge(Keyword.merge(default_opts, config_opts))
  end

  defp with_token_refresh(user_session, request_fn, context) do
    req = client(user_session)

    case request_fn.(req) do
      {:ok, %{status: 401} = response} ->
        if token_expired?(response) do
          refresh_and_retry(user_session, request_fn, context)
        else
          {:ok, response}
        end

      other ->
        other
    end
  end

  defp token_expired?(response) do
    authenticate_header =
      Enum.find_value(response.headers, fn {header, value} ->
        if String.downcase(header) == "www-authenticate", do: value
      end)

    authenticate_value =
      case authenticate_header do
        nil -> ""
        header when is_binary(header) -> header
        [header | _] when is_binary(header) -> header
        _ -> ""
      end

    authenticate_header && String.contains?(authenticate_value, "invalid_token")
  end

  defp refresh_and_retry(user_session, request_fn, context) do
    Logger.debug("Token expired during #{context}, attempting to refresh for user_id: #{user_session.user_id}")

    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.API.ExternalClient.with_token_refresh" do
      case SessionManager.refresh_session(user_session.user_id) do
        {:ok, new_session} ->
          Logger.debug("Successfully refreshed token during #{context}, retrying request")
          new_req = client(new_session)
          result = request_fn.(new_req)
          OpenTelemetry.Tracer.set_status(:ok, "")
          result

        {:error, reason} ->
          Logger.error(
            "Failed to refresh token during #{context} for user_id #{user_session.user_id}: #{inspect(reason)}"
          )

          OpenTelemetry.Tracer.set_status(
            :error,
            "Token refresh failed: #{inspect(reason)}"
          )

          {:error, :token_refresh_failed}
      end
    end
  end

  def search_for_track(user_session, artist, track, cover_artist \\ nil) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.API.ExternalClient.search_for_track" do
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
      Logger.error("Exception during Spotify search: #{inspect(error)}")
      OpenTelemetry.Tracer.record_exception(error)
      OpenTelemetry.Tracer.set_status(:error, "Exception: #{Exception.message(error)}")
      nil
  end

  defp do_search_for_track(user_session, artist, track) do
    request_fn = fn req ->
      Req.get(req,
        url: "/search",
        params: %{q: "artist:#{artist} track:#{track}", type: "track", limit: 10}
      )
    end

    case with_token_refresh(user_session, request_fn, "track search") do
      {:ok, %{status: 200} = resp} ->
        items = resp.body |> Map.get("tracks", %{}) |> Map.get("items", [])
        evaluate_search_result(items, artist, track)

      {:error, _} = error ->
        error

      {:ok, %{status: 401} = response} ->
        Logger.error("Unauthorized search request with user_id #{user_session.user_id}: #{inspect(response)}")

        {:error, :unauthorized}

      {:ok, response} ->
        Logger.error("Unexpected response from Spotify search: #{inspect(response)}")
        {:error, :unexpected_response}
    end
  end

  # Spotify can rank a clean version first, so swap it for the explicit version of the same recording
  defp best_version([top | _] = tracks),
    do: Enum.find(tracks, top, &(&1["explicit"] == true and same_recording?(top, &1)))

  defp same_recording?(%{"artists" => [artist_a | _]} = a, %{"artists" => [artist_b | _]} = b) do
    String.downcase(a["name"]) == String.downcase(b["name"]) and artist_match?(artist_a["name"], artist_b["name"]) and
      (a["album"]["name"] == b["album"]["name"] or abs(a["duration_ms"] - b["duration_ms"]) <= @same_recording_ms)
  end

  defp evaluate_search_result([], artist, track) do
    Logger.warning("No search results", %{artist: artist, track: track})

    OpenTelemetry.Tracer.set_attributes([{"search.outcome", "no_results"}])
    {:ok, :no_match}
  end

  defp evaluate_search_result([top | _] = tracks, artist, track) do
    track_info = best_version(tracks)
    result_artists = track_info |> Map.get("artists", []) |> Enum.map(& &1["name"])

    if Enum.any?(result_artists, &artist_match?(artist, &1)) do
      Logger.info("Found match", %{artist: artist, track: track})

      OpenTelemetry.Tracer.set_attributes([
        {"track.id", track_info["uri"]},
        {"search.outcome", "match"}
      ])

      if track_info != top, do: OpenTelemetry.Tracer.set_attributes([{"search.swapped_from", top["uri"]}])

      {:ok, %{track_id: track_info["uri"]}}
    else
      returned_artists = Enum.join(result_artists, ", ")

      Logger.warning("Rejected search result: artist mismatch", %{
        queried_artist: artist,
        returned_artists: returned_artists,
        track: track
      })

      OpenTelemetry.Tracer.set_attributes([{"search.outcome", "rejected_artist_mismatch"}])

      OpenTelemetry.Tracer.add_event("search.result_rejected", [
        {"reason", "artist_mismatch"},
        {"queried_artist", artist},
        {"returned_artists", returned_artists},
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
    with {:ok, playlist} <- create_empty_playlist(user_session, name, description),
         :ok <- add_tracks(user_session, playlist.id, track_ids) do
      {:ok, playlist}
    end
  end

  defp create_empty_playlist(user_session, name, description) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.API.ExternalClient.create_playlist" do
      Logger.info("Creating playlist", %{name: name, user_id: user_session.user_id})

      request_fn = &Req.post(&1, url: "/me/playlists", json: %{name: name, description: description, public: false})

      case with_token_refresh(user_session, request_fn, "playlist creation") do
        {:ok, %{status: status, body: %{"id" => playlist_id, "external_urls" => %{"spotify" => external_url}}}}
        when status in [200, 201] ->
          OpenTelemetry.Tracer.set_attributes([{"playlist.id", playlist_id}, {"playlist.url", external_url}])
          OpenTelemetry.Tracer.set_status(:ok, "")
          Logger.info("Playlist created successfully", %{playlist_id: playlist_id, name: name})
          {:ok, %{id: playlist_id, external_url: external_url}}

        {:ok, %{status: status}} when status in [200, 201] ->
          Logger.error("Unreadable response creating playlist")
          OpenTelemetry.Tracer.set_status(:error, "Unreadable response")
          {:error, :playlist_unconfirmed}

        {:ok, response} ->
          Logger.error("Unexpected response creating playlist: #{inspect(response)}")
          OpenTelemetry.Tracer.set_status(:error, "Unexpected response: status #{response.status}")
          {:error, :playlist_creation_failed}

        {:error, reason} when is_atom(reason) ->
          OpenTelemetry.Tracer.set_status(:error, inspect(reason))
          {:error, reason}

        {:error, exception} ->
          Logger.error("Request failed creating playlist: #{inspect(exception)}")
          OpenTelemetry.Tracer.set_status(:error, inspect(exception))
          {:error, :playlist_unconfirmed}
      end
    end
  end

  defp add_tracks(user_session, playlist_id, track_ids) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.API.ExternalClient.add_tracks_to_playlist" do
      metadata = %{playlist_id: playlist_id, track_count: length(track_ids), user_id: user_session.user_id}
      Logger.info("Adding tracks to playlist", metadata)
      request_fn = &Req.post(&1, url: "/playlists/#{playlist_id}/items", json: %{uris: track_ids})

      case with_token_refresh(user_session, request_fn, "adding tracks to playlist") do
        {:ok, %{status: status}} when status in [200, 201] ->
          Logger.info("Tracks added successfully", metadata)
          OpenTelemetry.Tracer.set_status(:ok, "")
          :ok

        {_, failure} ->
          Logger.error("Failed to add tracks to playlist: #{inspect(failure)}", metadata)
          OpenTelemetry.Tracer.set_status(:error, "Failed to add tracks")
          {:error, :tracks_addition_failed}
      end
    end
  end

  def get_embed(url) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.API.ExternalClient.get_embed" do
      OpenTelemetry.Tracer.set_attributes([
        {"embed.url", url}
      ])

      default_opts = [
        base_url: Application.get_env(:setlistify, :oembed_endpoint, "https://open.spotify.com")
      ]

      config_opts = Application.get_env(:setlistify, :spotify_req_options, [])

      req =
        Req.new()
        |> OpentelemetryReq.attach()
        |> Req.merge(Keyword.merge(default_opts, config_opts))

      resp = Req.get(req, url: "/oembed?url=#{URI.encode_www_form(url)}")

      case resp do
        {:ok, %{status: 200} = resp} ->
          case resp.body do
            %{"html" => html} ->
              OpenTelemetry.Tracer.set_status(:ok, "")
              {:ok, html}

            _ ->
              OpenTelemetry.Tracer.set_status(:error, "Invalid response format")
              {:error, :invalid_response}
          end

        {:ok, %{status: status}} ->
          OpenTelemetry.Tracer.set_status(:error, "HTTP #{status}")
          {:error, :failed_to_fetch}

        {:error, reason} ->
          OpenTelemetry.Tracer.set_status(:error, "Request failed: #{inspect(reason)}")
          {:error, :failed_to_fetch}
      end
    end
  end

  def refresh_token(refresh_token) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.API.ExternalClient.refresh_token" do
      OpenTelemetry.Tracer.set_attributes([
        {"oauth.provider", "spotify"},
        {"oauth.grant_type", "refresh_token"}
      ])

      client_id = Application.fetch_env!(:setlistify, :spotify_client_id)
      client_secret = Application.fetch_env!(:setlistify, :spotify_client_secret)

      default_opts = [base_url: "https://accounts.spotify.com/api/token"] ++ @session_request_opts
      config_opts = Application.get_env(:setlistify, :spotify_req_options, [])

      req =
        Req.new()
        |> OpentelemetryReq.attach()
        |> Req.merge(Keyword.merge(default_opts, config_opts))

      result =
        Req.post(
          req,
          form: %{
            grant_type: "refresh_token",
            refresh_token: refresh_token,
            client_id: client_id,
            client_secret: client_secret
          }
        )

      case result do
        {:ok, %{status: 200, body: %{"access_token" => access_token, "expires_in" => expires_in} = body}}
        when is_binary(access_token) and is_integer(expires_in) ->
          Logger.info("Successfully refreshed token")
          OpenTelemetry.Tracer.set_status(:ok, "")

          {:ok,
           %{
             access_token: access_token,
             refresh_token: body["refresh_token"] || refresh_token,
             expires_in: expires_in
           }}

        {:ok, %{status: 200}} ->
          Logger.error("Token refresh returned an invalid response")
          OpenTelemetry.Tracer.set_status(:error, "Invalid response format")
          {:error, :invalid_response}

        {:ok, %{status: status}} when status in [400, 401] ->
          Logger.error("Token refresh failed with status #{status}")
          OpenTelemetry.Tracer.set_status(:error, "Invalid token: status #{status}")
          {:error, :invalid_token}

        error ->
          Logger.error("Token refresh error: #{inspect(error)}")
          OpenTelemetry.Tracer.set_status(:error, "Refresh failed: #{inspect(error)}")
          {:error, error}
      end
    end
  end

  def refresh_to_user_session(refresh_token) do
    case refresh_token(refresh_token) do
      {:ok, tokens} ->
        build_user_session_from_tokens(tokens, @session_request_opts)

      {:error, reason} ->
        Logger.error("Failed to refresh token: #{inspect(reason)}")
        {:error, reason}
    end
  end

  def exchange_code(code, redirect_uri) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.API.ExternalClient.exchange_code" do
      OpenTelemetry.Tracer.set_attributes([
        {"oauth.provider", "spotify"},
        {"oauth.redirect_uri", redirect_uri}
      ])

      client_id = Application.fetch_env!(:setlistify, :spotify_client_id)
      client_secret = Application.fetch_env!(:setlistify, :spotify_client_secret)

      # Instead of using auth header, include credentials in the request body as recommended by Spotify
      default_opts = [base_url: "https://accounts.spotify.com/api/token"]
      config_opts = Application.get_env(:setlistify, :spotify_req_options, [])

      req =
        Req.new()
        |> OpentelemetryReq.attach()
        |> Req.merge(Keyword.merge(default_opts, config_opts))

      Logger.debug("Spotify token exchange request for URI: #{redirect_uri}")

      result =
        Req.post(
          req,
          form: %{
            grant_type: "authorization_code",
            code: code,
            redirect_uri: redirect_uri,
            client_id: client_id,
            client_secret: client_secret
          }
        )

      case result do
        {:ok, %{status: 200, body: body}} ->
          Logger.info("Successfully exchanged code for Spotify tokens")
          OpenTelemetry.Tracer.set_status(:ok, "")

          body |> Spotify.API.Types.TokenResponse.from_json!() |> build_user_session_from_tokens()

        {:ok, %{status: status, body: body}} when status in [400, 401] ->
          Logger.error("Failed to exchange code: Invalid code. Status: #{status}, Error: #{inspect(body)}")

          OpenTelemetry.Tracer.set_status(:error, "Invalid code: status #{status}")

          {:error, :invalid_code}

        {:ok, %{status: status, body: body}} ->
          Logger.error("Failed to exchange code. Status: #{status}, Error: #{inspect(body)}")
          OpenTelemetry.Tracer.set_status(:error, "Unexpected status: #{status}")
          {:error, {:unexpected_status, status, body}}

        {:error, error} ->
          Logger.error("Error exchanging code: #{inspect(error)}")
          OpenTelemetry.Tracer.set_status(:error, "Exchange failed: #{inspect(error)}")
          OpenTelemetry.Tracer.record_exception(error)
          {:error, error}
      end
    end
  end

  # Helper function to fetch user profile and create UserSession from tokens
  defp build_user_session_from_tokens(tokens, request_opts \\ []) do
    OpenTelemetry.Tracer.with_span "Setlistify.Spotify.API.ExternalClient.build_user_session_from_tokens" do
      OpenTelemetry.Tracer.set_attributes([
        {"peer.service", "spotify"}
      ])

      default_opts = [base_url: "https://api.spotify.com/v1/", auth: {:bearer, tokens.access_token}] ++ request_opts

      config_opts = Application.get_env(:setlistify, :spotify_req_options, [])

      req =
        Req.new()
        |> OpentelemetryReq.attach()
        |> Req.merge(Keyword.merge(default_opts, config_opts))

      profile_result = Req.get(req, url: "/me")

      case profile_result do
        {:ok, %{status: 200, body: profile}} ->
          user_id = profile["id"]
          username = profile["display_name"]

          OpenTelemetry.Tracer.set_attributes([
            {"user.id", user_id},
            {"user.name", username || ""},
            {"enduser.id", user_id}
          ])

          # Create and return UserSession struct
          user_session = %UserSession{
            access_token: tokens.access_token,
            refresh_token: tokens.refresh_token,
            expires_at: System.system_time(:second) + tokens.expires_in,
            user_id: user_id,
            username: username
          }

          Logger.info("User profile fetched successfully", %{user_id: user_id})
          OpenTelemetry.Tracer.set_status(:ok, "")
          {:ok, user_session}

        {:ok, %{status: status, body: body}} ->
          Logger.error("Error fetching user profile. Received code #{status}. Response: #{inspect(body)}")

          OpenTelemetry.Tracer.set_status(:error, "Profile fetch failed: status #{status}")
          {:error, :failed_to_fetch_profile}

        {:error, error} ->
          Logger.error("Error fetching user profile: #{inspect(error)}")
          OpenTelemetry.Tracer.set_status(:error, "Profile fetch error: #{inspect(error)}")
          OpenTelemetry.Tracer.record_exception(error)
          {:error, :failed_to_fetch_profile}
      end
    end
  end
end
