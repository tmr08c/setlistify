defmodule SetlistifyWeb.Auth.LiveHooks do
  @moduledoc """
  LiveView authentication hooks for mounting protected views.
  """

  alias Setlistify.Scope
  alias Setlistify.UserSessionManager

  def on_mount(:default, _params, session, socket) do
    case fetch_user_session(session) do
      {:ok, user_id, user_session} ->
        assign_authenticated_user(socket, user_id, user_session)

      :error ->
        assign_unauthenticated_user(socket)
    end
  end

  def on_mount(:ensure_authenticated, _params, session, socket) do
    case fetch_user_session(session) do
      {:ok, user_id, user_session} ->
        assign_authenticated_user(socket, user_id, user_session)

      :error ->
        redirect_socket_with_return_to(socket)
    end
  end

  defp fetch_user_session(session) do
    with {:ok, user_id} <- Map.fetch(session, "user_id"),
         {:ok, auth_provider} <- Map.fetch(session, "auth_provider"),
         {:ok, key} <- to_provider_key(auth_provider, user_id),
         {:ok, user_session} <- UserSessionManager.get_session(key) do
      {:ok, user_id, user_session}
    else
      _ -> :error
    end
  end

  defp to_provider_key("spotify", user_id), do: {:ok, {:spotify, user_id}}
  defp to_provider_key("apple_music", user_id), do: {:ok, {:apple_music, user_id}}
  defp to_provider_key(_, _), do: {:error, :unknown_provider}

  # Helper to assign authenticated user data to socket
  defp assign_authenticated_user(socket, user_id, user_session) do
    # Subscribe to token refresh events for this user
    Phoenix.PubSub.subscribe(Setlistify.PubSub, "user:#{user_id}")

    socket =
      socket
      |> Phoenix.Component.assign_new(:current_scope, fn -> Scope.for_user_session(user_session) end)
      |> Phoenix.Component.assign(:redirect_to, nil)
      |> assign_apple_music_defaults()

    {:cont, socket}
  end

  # Helper to handle unauthenticated users
  defp assign_unauthenticated_user(socket) do
    # Only attach the hook if we're in a real LiveView context
    if_result =
      if Map.has_key?(socket.private, :root_view) do
        socket
        |> Phoenix.LiveView.attach_hook(
          :track_redirect_to,
          :handle_params,
          &track_redirect_to/3
        )
        |> Phoenix.LiveView.attach_hook(
          :apple_music_auth_failed,
          :handle_event,
          &handle_apple_music_auth_failed/3
        )
        |> Phoenix.LiveView.attach_hook(
          :apple_music_authorized,
          :handle_event,
          &handle_apple_music_authorized/3
        )
      else
        socket
      end

    socket =
      if_result
      |> Phoenix.Component.assign(:current_scope, Scope.for_user_session(nil))
      |> assign_apple_music_defaults()

    {:cont, socket}
  end

  defp assign_apple_music_defaults(socket) do
    socket
    |> Phoenix.Component.assign(:apple_music_trigger, false)
    |> Phoenix.Component.assign(:apple_music_user_token, nil)
    |> Phoenix.Component.assign(:apple_music_storefront, nil)
  end

  # If the user is not logged in, we want to track the current URL so, if they
  # log in, we can redirect them back to where they came from.
  defp track_redirect_to(_params, uri, socket) do
    {:cont, Phoenix.Component.assign(socket, :redirect_to, uri)}
  end

  defp handle_apple_music_authorized(
         "apple_music_authorized",
         %{"user_token" => token, "storefront" => storefront},
         socket
       ) do
    {:halt,
     socket
     |> Phoenix.Component.assign(:apple_music_trigger, true)
     |> Phoenix.Component.assign(:apple_music_user_token, token)
     |> Phoenix.Component.assign(:apple_music_storefront, storefront)}
  end

  defp handle_apple_music_authorized("apple_music_authorized", _params, socket) do
    handle_apple_music_auth_failed("apple_music_auth_failed", %{}, socket)
  end

  defp handle_apple_music_authorized(_event, _params, socket), do: {:cont, socket}

  defp handle_apple_music_auth_failed("apple_music_auth_failed", _params, socket) do
    {:halt, Phoenix.LiveView.put_flash(socket, :error, "Apple Music sign-in failed. Please try again.")}
  end

  defp handle_apple_music_auth_failed(_event, _params, socket) do
    {:cont, socket}
  end

  defp redirect_socket_with_return_to(socket) do
    # In LiveViews, the current URL is available through socket connect_info
    current_path = get_current_path(socket)

    redirect_url =
      if current_path do
        "/?redirect_to=#{current_path}"
      else
        "/"
      end

    socket =
      socket
      |> Phoenix.LiveView.put_flash(:error, "You must log in to access this page.")
      |> Phoenix.LiveView.push_navigate(to: redirect_url)

    {:halt, socket}
  end

  defp get_current_path(socket) do
    case socket.private[:connect_info] do
      %{request_path: path} -> path
      _ -> nil
    end
  end
end
