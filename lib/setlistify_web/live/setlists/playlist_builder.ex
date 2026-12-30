defmodule SetlistifyWeb.Setlists.PlaylistBuilder do
  @moduledoc """
  Finds the songs of a setlist on the user's music service and turns them into a playlist.

  A LiveView calls `start/3` from `mount/3`, which assigns `:artist`, `:sets` and `:song_results`, and passes
  these callbacks on:

    * `handle_async({set_index, song_index}, result, socket)` to `put_song_result/3`
    * `handle_info(:stop_searches, socket)` to `stop_searches/1`
    * `handle_event("create_playlist", params, socket)` to `create_playlist/3`
  """
  use SetlistifyWeb, :html

  import Phoenix.LiveView

  alias Setlistify.AppleMusic
  alias Setlistify.MusicService
  alias Setlistify.Scope
  alias Setlistify.Spotify

  require OpenTelemetry.Tracer
  require OpentelemetryPhoenixLiveViewProcessPropagator.LiveView

  @search_timeout to_timeout(second: 20)

  def start(socket, artist, sets) do
    socket = assign(socket, artist: artist, sets: sets, song_results: %{})
    current_scope = socket.assigns[:current_scope]

    if Scope.authenticated?(current_scope) do
      if connected?(socket), do: Process.send_after(self(), :stop_searches, @search_timeout)
      start_song_searches(socket, artist, sets, current_scope.user_session)
    else
      socket
    end
  end

  def put_song_result(socket, key, result) do
    assign(socket, :song_results, Map.put(socket.assigns.song_results, key, song_result(result)))
  end

  def stop_searches(socket) do
    socket.assigns.sets
    |> songs_with_keys()
    |> Enum.reduce(socket, fn {key, _song}, socket -> cancel_async(socket, key) end)
  end

  def create_playlist(socket, name, description) do
    %{current_scope: current_scope, sets: sets, song_results: song_results} = socket.assigns

    cond do
      !Scope.authenticated?(current_scope) ->
        put_flash(socket, :error, "Unable to access your music session. Please log in again.")

      searching?(sets, song_results) ->
        put_flash(socket, :error, "Still searching for songs. Please try again in a moment.")

      true ->
        track_ids = track_ids(sets, song_results)
        create_and_populate_playlist(socket, current_scope.user_session, name, description, track_ids)
    end
  end

  def searching?(sets, song_results) do
    sets |> songs_with_keys() |> Enum.any?(fn {key, _song} -> !is_map_key(song_results, key) end)
  end

  def track_ids(sets, song_results) do
    sets
    |> songs_with_keys()
    |> Enum.flat_map(fn {key, _song} ->
      case song_results do
        %{^key => {:ok, %{track_id: track_id}}} -> [track_id]
        _ -> []
      end
    end)
  end

  attr :current_scope, Scope, required: true
  attr :song, :map, required: true
  attr :song_results, :map, required: true
  attr :set_index, :integer, required: true
  attr :song_index, :integer, required: true
  slot :inner_block, doc: "shown under the title"

  def song_title(assigns) do
    assigns = assign(assigns, :result, assigns.song_results[{assigns.set_index, assigns.song_index}])

    ~H"""
    <span class="inline-flex items-start gap-2">
      <%= if Scope.authenticated?(@current_scope) do %>
        <%= case @result do %>
          <% nil -> %>
            <.icon
              name="hero-arrow-path-mini"
              id={"loading-spinner-#{@set_index}-#{@song_index}"}
              class="mt-1 h-4 w-4 shrink-0 text-gray-400 animate-spin opacity-0"
              aria-label="searching for song"
              phx-hook="DelayedShow"
              phx-update="ignore"
              data-delay="250"
            />
          <% {:ok, nil} -> %>
            <.icon
              name="hero-x-mark-mini"
              class="mt-1 h-4 w-4 shrink-0 text-red-500"
              aria-label="no matching song found"
            />
          <% {:ok, _track_info} -> %>
            <.icon
              name="hero-check-mini"
              class="mt-1 h-4 w-4 shrink-0 text-emerald-500"
              aria-label="found matching song"
            />
          <% {:error, _reason} -> %>
            <.icon
              name="hero-exclamation-triangle-mini"
              class="mt-1 h-4 w-4 shrink-0 text-amber-500"
              aria-label="search failed"
            />
        <% end %>
      <% end %>
      <span class={["inline", @result == {:ok, nil} && "text-gray-500"]}>
        {@song.title}
        {render_slot(@inner_block)}
      </span>
    </span>
    """
  end

  attr :searching?, :boolean, required: true
  slot :inner_block, required: true

  def create_playlist_button(assigns) do
    ~H"""
    <.button
      id="create-playlist"
      type="button"
      phx-click="create_playlist"
      class="w-full sm:w-auto disabled:opacity-50 disabled:cursor-not-allowed disabled:hover:bg-emerald-500"
      disabled={@searching?}
    >
      <%= if @searching? do %>
        <.icon name="hero-arrow-path" class="mr-2 animate-spin" /> Searching for songs...
      <% else %>
        <span class="phx-click-loading:hidden">
          <.icon name="hero-musical-note" class="mr-2" /> {render_slot(@inner_block)}
        </span>
        <span class="hidden phx-click-loading:inline">
          <.icon name="hero-arrow-path" class="mr-2 animate-spin" /> Creating playlist...
        </span>
      <% end %>
    </.button>
    """
  end

  defp start_song_searches(socket, artist, sets, user_session) do
    sets
    |> songs_with_keys()
    |> Enum.reduce(socket, fn {{set_index, song_index} = key, song}, acc_socket ->
      OpentelemetryPhoenixLiveViewProcessPropagator.LiveView.start_async(
        acc_socket,
        key,
        fn ->
          OpenTelemetry.Tracer.with_span "SetlistifyWeb.Setlists.PlaylistBuilder.search_song_async" do
            cover_artist = Map.get(song, :cover_artist)

            OpenTelemetry.Tracer.set_attributes([
              {"music.service", provider(user_session)},
              {"music.track", song.title},
              {"music.artist", artist},
              {"music.cover_artist", cover_artist || ""},
              {"song.set_index", set_index},
              {"song.song_index", song_index}
            ])

            MusicService.API.search_for_track(user_session, artist, song.title, cover_artist)
          end
        end
      )
    end)
  end

  defp songs_with_keys(sets) do
    for {set, set_index} <- Enum.with_index(sets),
        {song, song_index} <- Enum.with_index(set.songs) do
      {{set_index, song_index}, song}
    end
  end

  defp song_result({:ok, {:error, reason}}), do: {:error, reason}
  defp song_result({:ok, track_info}), do: {:ok, track_info}
  defp song_result({:exit, reason}), do: {:error, reason}

  defp create_and_populate_playlist(socket, _user_session, _name, _description, []) do
    put_flash(socket, :error, "No songs were found, so no playlist was created.")
  end

  defp create_and_populate_playlist(socket, user_session, name, description, track_ids) do
    case MusicService.API.create_playlist(user_session, name, description, track_ids) do
      {:ok, %{external_url: external_url}} ->
        push_navigate(socket, to: ~p"/playlists?provider=#{provider(user_session)}&url=#{external_url}")

      {:error, reason} ->
        put_flash(socket, :error, playlist_error(reason))
    end
  end

  defp playlist_error(:tracks_addition_failed) do
    "Your playlist was created, but we couldn't add the songs. Delete the empty playlist before you try again."
  end

  defp playlist_error(:playlist_unconfirmed) do
    "Your playlist may have been created. Check your library before you try again."
  end

  defp playlist_error(_reason), do: "We couldn't create your playlist. Please try again."

  defp provider(%Spotify.UserSession{}), do: "spotify"
  defp provider(%AppleMusic.UserSession{}), do: "apple_music"
end
