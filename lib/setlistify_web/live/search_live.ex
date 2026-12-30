defmodule SetlistifyWeb.SearchLive do
  @moduledoc false
  use SetlistifyWeb, :live_view

  alias Setlistify.LikelySetlist
  alias SetlistifyWeb.Components.SearchFormComponent

  require Logger
  require OpenTelemetry.Tracer

  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       setlists: [],
       likely: nil,
       query_params: %{},
       pagination: nil
     )}
  end

  def handle_params(%{"query" => query} = params, _uri, socket) when is_binary(query) and byte_size(query) > 0 do
    case String.trim(query) do
      "" ->
        {:noreply, push_navigate(socket, to: ~p"/")}

      trimmed_query ->
        page = parse_page(params["page"])

        OpenTelemetry.Tracer.with_span "SetlistifyWeb.SearchLive.handle_params" do
          OpenTelemetry.Tracer.set_attributes([
            {"query", trimmed_query},
            {"page", page}
          ])

          case Setlistify.SetlistFm.API.search(trimmed_query, page) do
            {:ok, %{setlists: setlists, pagination: pagination}} ->
              {:noreply,
               assign(socket,
                 setlists: setlists,
                 likely: likely_setlist(setlists, trimmed_query, page),
                 pagination: pagination,
                 query_params: params
               )}

            {:error, :not_found} ->
              {:noreply,
               assign(socket,
                 setlists: [],
                 likely: nil,
                 pagination: nil,
                 query_params: params
               )}

            {:error, {:api_error, reason}} ->
              Logger.warning("Failed to search setlists: #{inspect(reason)}")

              {:noreply,
               socket
               |> put_flash(:error, "Unable to search at this time. Please try again later.")
               |> assign(
                 setlists: [],
                 likely: nil,
                 pagination: nil,
                 query_params: params
               )}
          end
        end
    end
  end

  # Catch-all: any other params structure redirects home
  def handle_params(_params, _uri, socket) do
    {:noreply, push_navigate(socket, to: ~p"/")}
  end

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
      <.section_container class="py-10">
        <div class="max-w-lg mx-auto mb-10">
          <.live_component
            module={SearchFormComponent}
            id="results-search-form"
            input_id="search-query-results"
            query_params={@query_params}
          />
        </div>

        <%= if @likely do %>
          <.likely_setlist_card likely={@likely} query={@query_params["query"]} />
          <h2 class="text-xl font-bold mb-6">Or pick one night</h2>
        <% else %>
          <h2 class="text-3xl font-bold text-center mb-12">Search Results</h2>
        <% end %>

        <%= if @setlists == [] do %>
          <p class="text-center text-gray-400 text-lg">No results found</p>
        <% else %>
          <ol class="grid gap-6 md:grid-cols-2 lg:grid-cols-3">
            <%= for setlist <- @setlists do %>
              <.link navigate={~p"/setlist/#{setlist.id}"} {tid(["setlist", setlist.id])}>
                <li class="bg-black/50 border border-gray-800 rounded-xl p-6 hover:border-emerald-500 transition-colors">
                  <time datetime={setlist.date} class="inline-block mb-3">
                    <span class="text-sm text-gray-400">
                      {Calendar.strftime(setlist.date, "%B %d, %Y")}
                    </span>
                  </time>

                  <h3 class="text-lg font-semibold mb-1">{setlist.artist}</h3>
                  <p class="text-gray-400">{setlist.venue.name}</p>
                  <p class="text-gray-400 text-sm">{format_location(setlist.venue.location)}</p>
                  <p class="text-emerald-400 text-sm mt-2">
                    {format_song_count(setlist.song_count)}
                  </p>
                </li>
              </.link>
            <% end %>
          </ol>

          <%= if should_show_pagination?(@pagination) do %>
            <.pagination
              page={@pagination.page}
              total_pages={total_pages(@pagination)}
              query={@query_params["query"]}
            />
          <% end %>
        <% end %>
      </.section_container>
    </Layouts.app>
    """
  end

  # The rule needs the newest shows, which are on page 1
  defp likely_setlist(setlists, query, 1) do
    case LikelySetlist.build(setlists, query) do
      {:ok, likely} -> likely
      {:error, :not_enough_shows} -> nil
    end
  end

  defp likely_setlist(_setlists, _query, _page), do: nil

  attr :likely, :map, required: true
  attr :query, :string, required: true

  defp likely_setlist_card(assigns) do
    ~H"""
    <section id="likely-setlist-card" class="max-w-lg mx-auto mb-10 rounded-xl bg-emerald-800 p-5">
      <h2 class="text-2xl font-bold mb-2">
        <%= if LikelySetlist.out_of_date?(@likely, Date.utc_today()) do %>
          {@likely.artist}'s usual setlist
        <% else %>
          Seeing {@likely.artist} soon?
        <% end %>
      </h2>
      <p class="text-emerald-100 mb-5">
        Learn the {@likely.song_count} songs they're most likely to play, going by their last {@likely.show_count} shows.
      </p>
      <.link
        navigate={~p"/likely-setlist?#{%{"query" => @query}}"}
        class="flex min-h-12 items-center justify-center rounded-full bg-emerald-400 hover:bg-emerald-300 px-6 font-semibold text-black transition-colors"
      >
        See the likely setlist
      </.link>
    </section>
    """
  end

  defp format_location(%{city: city, state: state, country: country}) do
    [city, state, country]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  defp format_song_count(count) do
    ngettext("1 song", "%{count} songs", count)
  end

  defp parse_page(page_string) when is_binary(page_string) do
    case Integer.parse(page_string) do
      {page, remainder} when page > 0 ->
        # Accept the parse if remainder is empty or starts with a decimal point
        if remainder == "" or String.starts_with?(remainder, ".") do
          page
        else
          1
        end

      _ ->
        1
    end
  end

  defp parse_page(_), do: 1

  defp should_show_pagination?(nil), do: false

  defp should_show_pagination?(%{total: total, items_per_page: items_per_page}) when total > items_per_page, do: true

  defp should_show_pagination?(_), do: false

  defp total_pages(%{total: total, items_per_page: items_per_page}) when items_per_page > 0 do
    ceil(total / items_per_page)
  end

  defp total_pages(_), do: 1

  attr :page, :integer, required: true
  attr :total_pages, :integer, required: true
  attr :query, :string, required: true

  defp pagination(assigns) do
    ~H"""
    <nav class="flex justify-center mt-8" aria-label="Pagination Navigation">
      <div class="flex items-center gap-6">
        <%!-- Previous --%>
        <%= if @page > 1 do %>
          <.link
            navigate={build_pagination_url(@query, @page - 1)}
            class="nav-btn font-light text-sm inline-flex items-center gap-2 text-gray-600 hover:text-emerald-500 transition-colors"
          >
            ← Prev
          </.link>
        <% else %>
          <span class="nav-btn disabled font-light text-sm inline-flex items-center gap-2 text-gray-700 cursor-not-allowed">
            ← Prev
          </span>
        <% end %>

        <%!-- Page Numbers --%>
        <div class="flex items-center gap-4">
          {render_page_numbers(assigns)}
        </div>

        <%!-- Next --%>
        <%= if @page < @total_pages do %>
          <.link
            navigate={build_pagination_url(@query, @page + 1)}
            class="nav-btn font-light text-sm inline-flex items-center gap-2 text-gray-600 hover:text-emerald-500 transition-colors"
          >
            Next →
          </.link>
        <% else %>
          <span class="nav-btn disabled font-light text-sm inline-flex items-center gap-2 text-gray-700 cursor-not-allowed">
            Next →
          </span>
        <% end %>
      </div>
    </nav>
    """
  end

  defp render_page_numbers(assigns) do
    page_range = calculate_page_range(assigns.page, assigns.total_pages)

    assigns = assign(assigns, :page_range, page_range)

    ~H"""
    <%= for item <- @page_range do %>
      <%= case item do %>
        <% :ellipsis -> %>
          <span class="text-gray-500 font-light">•••</span>
        <% page_num -> %>
          <%= if page_num == @page do %>
            <span class="pagination-button active font-light inline-flex items-center justify-center w-8 h-10 text-emerald-500 border-b-2 border-emerald-500">
              {page_num}
            </span>
          <% else %>
            <.link
              navigate={build_pagination_url(@query, page_num)}
              class="pagination-button font-light inline-flex items-center justify-center w-8 h-10 text-gray-600 hover:text-white transition-colors"
            >
              {page_num}
            </.link>
          <% end %>
      <% end %>
    <% end %>
    """
  end

  defp calculate_page_range(_current_page, total_pages) when total_pages <= 7 do
    Enum.to_list(1..total_pages)
  end

  defp calculate_page_range(current_page, total_pages) do
    cond do
      current_page <= 4 ->
        [1, 2, 3, 4, 5, :ellipsis, total_pages]

      current_page >= total_pages - 3 ->
        [1, :ellipsis] ++ Enum.to_list((total_pages - 4)..total_pages)

      true ->
        [1, :ellipsis, current_page - 1, current_page, current_page + 1, :ellipsis, total_pages]
    end
  end

  defp build_pagination_url(query, page) do
    ~p"/setlists?#{%{"query" => query, "page" => page}}"
  end
end
