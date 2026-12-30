defmodule SetlistifyWeb.Setlists.ShowLive do
  @moduledoc false
  use SetlistifyWeb, :live_view

  alias Setlistify.Scope
  alias Setlistify.SetlistFm
  alias SetlistifyWeb.Setlists.PlaylistBuilder

  def mount(%{"id" => id}, _session, socket) do
    case SetlistFm.API.get_setlist(id) do
      {:ok, setlist} ->
        {:ok,
         socket
         |> assign(
           artist: setlist.artist,
           venue_name: setlist.venue.name,
           venue_location: setlist.venue.location,
           date: setlist.date,
           redirect_to: "/setlist/#{id}"
         )
         |> PlaylistBuilder.start(setlist.artist, setlist.sets)}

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

  def handle_async({_set_index, _song_index} = key, result, socket) do
    {:noreply, PlaylistBuilder.put_song_result(socket, key, result)}
  end

  def handle_event("create_playlist", _params, socket) do
    %{artist: artist, venue_name: venue_name, date: date} = socket.assigns
    name = "#{artist} @ #{venue_name} (#{date})"
    description = "Created by Setlistify: #{artist} at #{venue_name} on #{date}"

    {:noreply, PlaylistBuilder.create_playlist(socket, name, description)}
  end

  def handle_info(:stop_searches, socket), do: {:noreply, PlaylistBuilder.stop_searches(socket)}

  def render(assigns) do
    assigns = assign(assigns, :searching?, PlaylistBuilder.searching?(assigns.sets, assigns.song_results))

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
                      <li>
                        <PlaylistBuilder.song_title
                          current_scope={@current_scope}
                          song={song}
                          song_results={@song_results}
                          set_index={set_index}
                          song_index={song_index}
                        />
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
                  <PlaylistBuilder.create_playlist_button searching?={@searching?}>
                    Create Playlist
                  </PlaylistBuilder.create_playlist_button>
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

  defp set_name(%{encore: encore}) when is_number(encore), do: "Encore #{encore}"
  defp set_name(%{name: nil}), do: "Unnamed Setlist"

  defp set_name(%{name: name}) do
    # Remove trailing colon if present for consistency with encore format
    String.trim_trailing(name, ":")
  end

  defp format_location(%{city: city, state: state, country: country}) do
    [city, state, country]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end
end
