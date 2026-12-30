defmodule SetlistifyWeb.Setlists.LikelyLive do
  @moduledoc false
  use SetlistifyWeb, :live_view

  alias Setlistify.LikelySetlist
  alias Setlistify.Scope
  alias Setlistify.SetlistFm
  alias SetlistifyWeb.Setlists.PlaylistBuilder

  require Logger

  def mount(params, _session, socket) do
    query = parse_query(params)
    socket = assign(socket, likely: nil, message: nil)

    case load(query) do
      {:ok, likely} ->
        {:ok, socket |> assign(:likely, likely) |> PlaylistBuilder.start(likely.artist, likely.sets)}

      {:error, :no_query} ->
        {:ok, assign(socket, :message, "Search for an artist to see what they'll probably play.")}

      {:error, reason} when reason in [:not_found, :not_enough_shows] ->
        {:ok, assign(socket, :message, "We couldn't find enough recent setlists to say what they'll probably play.")}

      {:error, reason} ->
        Logger.warning("Failed to search setlists: #{inspect(reason)}")
        {:ok, assign(socket, :message, "Unable to search at this time. Please try again later.")}
    end
  end

  def handle_async({_set_index, _song_index} = key, result, socket) do
    {:noreply, PlaylistBuilder.put_song_result(socket, key, result)}
  end

  # The event can arrive without a list to make a playlist from
  def handle_event("create_playlist", _params, %{assigns: %{likely: nil}} = socket), do: {:noreply, socket}

  def handle_event("create_playlist", _params, socket) do
    likely = socket.assigns.likely
    name = "#{likely.artist}: likely setlist"

    description =
      "Created by Setlistify: the songs #{likely.artist} are most likely to play, going by their last #{likely.show_count} shows, #{format_dates(likely)}"

    {:noreply, PlaylistBuilder.create_playlist(socket, name, description)}
  end

  def handle_info(:stop_searches, socket), do: {:noreply, PlaylistBuilder.stop_searches(socket)}

  def render(assigns) do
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
        <div :if={@message} id="likely-setlist-message" class="max-w-lg mx-auto text-center">
          <p class="text-lg text-gray-400 mb-6">{@message}</p>
          <.link
            navigate={~p"/"}
            class="font-semibold text-emerald-400 hover:text-emerald-300 transition-colors"
          >
            Back to search
          </.link>
        </div>

        <div :if={@likely} class="max-w-2xl mx-auto">
          <div class="text-center mb-6">
            <h1 class="text-2xl sm:text-3xl font-bold text-emerald-400 mb-1">{@likely.artist}</h1>
            <p class="text-lg text-gray-400">What they'll probably play</p>
          </div>

          <div class="text-center mb-6">
            <%= if Scope.authenticated?(@current_scope) do %>
              <PlaylistBuilder.create_playlist_button searching?={
                PlaylistBuilder.searching?(@sets, @song_results)
              }>
                {button_label(@sets, @song_results)}
              </PlaylistBuilder.create_playlist_button>
            <% else %>
              <p id="sign-in-prompt" class="text-gray-400">Sign in to create a playlist</p>
            <% end %>
            <div class="mt-3 space-y-1 text-sm text-gray-400">
              <p id="likely-setlist-shows">
                From their last {@likely.show_count} shows, {format_dates(@likely)}
              </p>
              <p :if={@likely.expected_count * 2 < @likely.song_count} id="likely-setlist-expected">
                They change their set a lot, so expect about {@likely.expected_count} of these {@likely.song_count}.
              </p>
              <p
                :if={LikelySetlist.out_of_date?(@likely, Date.utc_today())}
                id="likely-setlist-out-of-date"
              >
                Their last setlist is from {Calendar.strftime(@likely.last_show, "%B %Y")}, so this may be out of date.
              </p>
            </div>
          </div>

          <div
            id="likely-setlist-sets"
            class="bg-black/50 border border-gray-800 rounded-xl px-4 py-5 sm:p-6 space-y-7"
          >
            <section :for={{set, set_index} <- Enum.with_index(@sets)} id={"set-#{set_index}"}>
              <h2 class="text-xl font-semibold text-emerald-400">{set.name}</h2>
              <p class="text-sm text-gray-400 mb-3">{set.subtitle}</p>
              <ol class="space-y-2">
                <li :for={{song, song_index} <- Enum.with_index(set.songs)} class="flex gap-3">
                  <span class="w-6 shrink-0 text-right tabular-nums text-gray-400">
                    {first_number(@sets, set_index) + song_index}
                  </span>
                  <div class="flex grow">
                    <PlaylistBuilder.song_title
                      current_scope={@current_scope}
                      song={song}
                      song_results={@song_results}
                      set_index={set_index}
                      song_index={song_index}
                    >
                      <span :if={song[:cover_artist]} class="block text-sm text-gray-400">
                        {song.cover_artist} cover
                      </span>
                    </PlaylistBuilder.song_title>
                  </div>
                  <span
                    :if={song.times_played < @likely.show_count}
                    class="shrink-0 text-sm leading-6 tabular-nums text-gray-400"
                  >
                    {song.times_played} of {@likely.show_count}
                  </span>
                </li>
              </ol>
            </section>
          </div>
        </div>
      </.section_container>
    </Layouts.app>
    """
  end

  defp parse_query(%{"query" => query}) when is_binary(query), do: String.trim(query)
  defp parse_query(_params), do: ""

  defp load(""), do: {:error, :no_query}

  defp load(query) do
    with {:ok, %{setlists: setlists}} <- SetlistFm.API.search(query, 1) do
      LikelySetlist.build(setlists, query)
    end
  end

  defp button_label(sets, song_results) do
    case sets |> PlaylistBuilder.track_ids(song_results) |> length() do
      0 -> "Create Playlist"
      count -> "Create Playlist with " <> ngettext("1 song", "%{count} songs", count)
    end
  end

  defp first_number(sets, set_index) do
    1 + (sets |> Enum.take(set_index) |> Enum.sum_by(&length(&1.songs)))
  end

  defp format_dates(%{first_show: %{year: year, month: month} = first, last_show: %{year: year, month: month} = last}) do
    Calendar.strftime(first, "%B %-d") <> Calendar.strftime(last, " to %-d, %Y")
  end

  defp format_dates(%{first_show: first, last_show: last}) do
    first_format = if first.year == last.year, do: "%B %-d", else: "%B %-d, %Y"
    Calendar.strftime(first, first_format) <> Calendar.strftime(last, " to %B %-d, %Y")
  end
end
