defmodule SetlistifyWeb.Setlists.ShowLive do
  @moduledoc false
  use SetlistifyWeb, :live_view

  alias Phoenix.LiveView.AsyncResult
  alias Setlistify.AppleMusic
  alias Setlistify.MusicService
  alias Setlistify.Scope
  alias Setlistify.SetlistFm
  alias Setlistify.Spotify

  require OpenTelemetry.Tracer
  require OpentelemetryPhoenixLiveViewProcessPropagator.LiveView

  @search_timeout to_timeout(second: 20)

  def mount(%{"id" => id}, _session, socket) do
    case SetlistFm.API.get_setlist(id) do
      {:ok, setlist} ->
        current_scope = socket.assigns[:current_scope]

        socket =
          assign(socket,
            sets: setlist.sets,
            artist: setlist.artist,
            venue_name: setlist.venue.name,
            venue_location: setlist.venue.location,
            date: setlist.date,
            redirect_to: "/setlist/#{id}"
          )

        socket = maybe_start_song_searches(socket, setlist, current_scope)

        {:ok, socket}

      {:error, :not_found} ->
        {:ok,
         socket
         |> put_flash(:error, "Setlist not found")
         |> push_navigate(to: ~p"/")}

      {:error, _reason} ->
        {:ok,
         socket
         |> put_flash(:error, "Failed to load setlist. Please try again.")
         |> push_navigate(to: ~p"/")}
    end
  end

  def handle_event("create_playlist", _params, socket) do
    current_scope = socket.assigns.current_scope

    cond do
      !Scope.authenticated?(current_scope) ->
        {:noreply, put_flash(socket, :error, "Unable to access your music session. Please log in again.")}

      searching_songs?(socket.assigns) ->
        {:noreply, put_flash(socket, :error, "Still searching for songs. Please try again in a moment.")}

      true ->
        create_and_populate_playlist(socket, current_scope.user_session)
    end
  end

  def handle_info(:stop_searches, socket) do
    socket =
      socket.assigns.sets
      |> songs_with_keys()
      |> Enum.reduce(socket, fn {key, _, _, _}, socket -> cancel_async(socket, socket.assigns[key]) end)

    {:noreply, socket}
  end

  def render(assigns) do
    assigns = assign(assigns, :searching?, searching_songs?(assigns))

    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      redirect_to={@redirect_to}
      apple_music_trigger={@apple_music_trigger}
      apple_music_user_token={@apple_music_user_token}
      apple_music_storefront={@apple_music_storefront}
    >
      <.section_container class="py-6 sm:py-10">
        <div class="max-w-4xl mx-auto px-4">
          <div class="text-center mb-6 sm:mb-8">
            <h1 class="text-2xl sm:text-3xl md:text-4xl font-bold mb-2">
              <span class="text-emerald-400">{@artist}</span>
            </h1>
            <p id="venue-name" class="text-lg sm:text-xl text-gray-400">
              {@venue_name}
            </p>
            <p id="venue-location" class="text-gray-400">
              {format_location(@venue_location)} • {@date}
            </p>
          </div>

          <div
            id="setlist-sets"
            class="bg-black/50 border border-gray-800 rounded-xl p-4 sm:p-6 md:p-8 mb-6 sm:mb-8"
          >
            <div class="space-y-8">
              <%= for {set, set_index} <- Enum.with_index(@sets) do %>
                <article id={"set-#{set_index}"}>
                  <h2 class="text-xl font-semibold mb-4 text-emerald-400">
                    {set_name(set)}
                  </h2>

                  <ol class="list-decimal list-inside space-y-2 ml-6">
                    <%= for {song, song_index} <- Enum.with_index(set.songs) do %>
                      <% set_index = Enum.find_index(@sets, &(&1 == set))
                      async_key = String.to_atom("song_#{set_index}_#{song_index}")
                      async_result = Map.get(assigns, async_key) %>
                      <li>
                        <span class="inline-flex items-center gap-2">
                          <%= if Scope.authenticated?(@current_scope) && async_result do %>
                            <.async_result :let={result} assign={async_result}>
                              <:loading>
                                <.icon
                                  name="hero-arrow-path-mini"
                                  id={"loading-spinner-#{set_index}-#{song_index}"}
                                  class="h-4 w-4 text-gray-400 animate-spin opacity-0"
                                  aria-label="searching for song"
                                  phx-hook="DelayedShow"
                                  phx-update="ignore"
                                  data-delay="250"
                                />
                              </:loading>
                              <:failed :let={_failure}>
                                <.icon
                                  name="hero-exclamation-triangle-mini"
                                  class="h-4 w-4 text-amber-500"
                                  aria-label="search failed"
                                />
                              </:failed>
                              <%= if result[:track_info] do %>
                                <.icon
                                  name="hero-check-mini"
                                  class="h-4 w-4 text-emerald-500"
                                  aria-label="found matching song"
                                />
                              <% else %>
                                <.icon
                                  name="hero-x-mark-mini"
                                  class="h-4 w-4 text-red-500"
                                  aria-label="no matching song found"
                                />
                              <% end %>
                            </.async_result>
                          <% end %>
                          <span class={[
                            Scope.authenticated?(@current_scope) && async_result && async_result.ok? &&
                              !async_result.result[:track_info] && "text-gray-500",
                            "inline"
                          ]}>
                            {song.title}
                          </span>
                        </span>
                      </li>
                    <% end %>
                  </ol>
                </article>
              <% end %>
            </div>
          </div>

          <div class="bg-gray-900 rounded-xl p-4 sm:p-6 border border-gray-800">
            <div class="text-center">
              <%= if Scope.authenticated?(@current_scope) do %>
                <div class="space-y-4">
                  <p id="create-playlist-status" class="text-gray-400 mb-4">
                    <%= if @searching? do %>
                      You can create your playlist once the search finishes.
                    <% else %>
                      Ready to create your playlist? We'll add all available tracks to your music library.
                    <% end %>
                  </p>
                  <.button
                    id="create-playlist"
                    type="button"
                    phx-click="create_playlist"
                    class="w-full sm:w-auto disabled:opacity-50 disabled:cursor-not-allowed disabled:hover:bg-emerald-500"
                    disabled={@searching?}
                  >
                    <%= if @searching? do %>
                      <.icon name="hero-arrow-path" class="mr-2 animate-spin" />
                      Searching for songs...
                    <% else %>
                      <span class="phx-click-loading:hidden">
                        <.icon name="hero-musical-note" class="mr-2" /> Create Playlist
                      </span>
                      <span class="hidden phx-click-loading:inline">
                        <.icon name="hero-arrow-path" class="mr-2 animate-spin" />
                        Creating playlist...
                      </span>
                    <% end %>
                  </.button>
                </div>
              <% else %>
                <p class="text-gray-400">
                  Sign in to create a playlist from this setlist
                </p>
              <% end %>
            </div>
          </div>
        </div>
      </.section_container>
    </Layouts.app>
    """
  end

  defp maybe_start_song_searches(socket, setlist, current_scope) do
    if Scope.authenticated?(current_scope) do
      if connected?(socket), do: Process.send_after(self(), :stop_searches, @search_timeout)
      start_song_searches(socket, setlist, current_scope.user_session)
    else
      socket
    end
  end

  defp start_song_searches(socket, setlist, user_session) do
    setlist.sets
    |> songs_with_keys()
    |> Enum.reduce(socket, fn {atom_key, set_index, song_index, song}, acc_socket ->
      OpentelemetryPhoenixLiveViewProcessPropagator.LiveView.assign_async(
        acc_socket,
        atom_key,
        fn ->
          OpenTelemetry.Tracer.with_span "SetlistifyWeb.Setlists.ShowLive.search_song_async" do
            cover_artist = Map.get(song, :cover_artist)

            OpenTelemetry.Tracer.set_attributes([
              {"music.service", provider(user_session)},
              {"music.track", song.title},
              {"music.artist", setlist.artist},
              {"music.cover_artist", cover_artist || ""},
              {"song.set_index", set_index},
              {"song.song_index", song_index}
            ])

            result =
              MusicService.API.search_for_track(
                user_session,
                setlist.artist,
                song.title,
                cover_artist
              )

            search_result(atom_key, result)
          end
        end
      )
    end)
  end

  defp songs_with_keys(sets) do
    for {set, set_index} <- Enum.with_index(sets),
        {song, song_index} <- Enum.with_index(set.songs) do
      {String.to_atom("song_#{set_index}_#{song_index}"), set_index, song_index, song}
    end
  end

  defp searching_songs?(assigns) do
    assigns.sets
    |> songs_with_keys()
    |> Enum.any?(fn {key, _, _, _} -> match?(%AsyncResult{loading: loading} when loading != nil, assigns[key]) end)
  end

  defp search_result(_key, {:error, _} = error), do: error
  defp search_result(key, track_info), do: {:ok, %{key => %{track_info: track_info}}}

  defp create_and_populate_playlist(socket, user_session) do
    case collect_track_ids(socket.assigns) do
      [] -> {:noreply, put_flash(socket, :error, "No songs were found, so no playlist was created.")}
      track_ids -> create_and_populate_playlist(socket, user_session, track_ids)
    end
  end

  defp create_and_populate_playlist(socket, user_session, track_ids) do
    name = "#{socket.assigns.artist} @ #{socket.assigns.venue_name} (#{socket.assigns.date})"

    description =
      "Created by Setlistify: #{socket.assigns.artist} at #{socket.assigns.venue_name} on #{socket.assigns.date}"

    case MusicService.API.create_playlist(user_session, name, description, track_ids) do
      {:ok, %{external_url: external_url}} ->
        {:noreply, push_navigate(socket, to: ~p"/playlists?provider=#{provider(user_session)}&url=#{external_url}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, playlist_error(reason))}
    end
  end

  defp playlist_error(:tracks_addition_failed) do
    "Your playlist was created, but we couldn't add the songs. Delete the empty playlist before you try again."
  end

  defp playlist_error(:playlist_unconfirmed) do
    "Your playlist may have been created. Check your library before you try again."
  end

  defp playlist_error(_reason), do: "We couldn't create your playlist. Please try again."

  defp collect_track_ids(assigns) do
    assigns.sets
    |> songs_with_keys()
    |> Enum.flat_map(fn {async_key, _, _, _} ->
      case async_track_id(Map.get(assigns, async_key)) do
        nil -> []
        track_id -> [track_id]
      end
    end)
  end

  defp async_track_id(%AsyncResult{ok?: true, result: result}) do
    case result[:track_info] do
      nil -> nil
      track_info -> track_info.track_id
    end
  end

  defp async_track_id(_), do: nil

  defp set_name(%{encore: encore}) when is_number(encore), do: "Encore #{encore}"
  defp set_name(%{name: nil}), do: "Unnamed Setlist"

  defp set_name(%{name: name}) do
    # Remove trailing colon if present for consistency with encore format
    String.trim_trailing(name, ":")
  end

  defp provider(%Spotify.UserSession{}), do: "spotify"
  defp provider(%AppleMusic.UserSession{}), do: "apple_music"

  defp format_location(%{city: city, state: state, country: country}) do
    [city, state, country]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end
end
