defmodule SetlistifyWeb.Plugs.RestoreSpotifyToken do
  @moduledoc """
  A plug that restores Spotify token processes from encrypted session tokens.

  This plug checks if a session process exists for the user_id stored in the session.
  If not, it attempts to use the stored refresh token to create a new session process.
  """
  import Plug.Conn

  alias Setlistify.Auth.TokenSalts
  alias Setlistify.Spotify.API
  alias Setlistify.Spotify.SessionManager
  alias Setlistify.Spotify.SessionSupervisor

  def init(opts), do: opts

  def call(conn, _opts) do
    auth_provider = get_session(conn, :auth_provider)

    if auth_provider == "spotify" do
      do_call(conn)
    else
      conn
    end
  end

  defp do_call(conn) do
    user_id = get_session(conn, :user_id)
    encrypted_token = get_session(conn, :refresh_token)

    with "spotify" <- get_session(conn, :auth_provider),
         user_id when not is_nil(user_id) <- user_id,
         {:error, :not_found} <- SessionManager.get_session(user_id),
         {:ok, refresh_token} <- decrypt_token(encrypted_token) do
      case API.refresh_to_user_session(refresh_token) do
        {:ok, user_session} ->
          {:ok, _pid} = SessionSupervisor.start_user_token(user_id, user_session)
          conn

        {:error, reason} when reason != :invalid_token ->
          put_unreachable_flash(conn)

        {:error, :invalid_token} ->
          conn
          |> clear_session()
          |> Phoenix.Controller.put_flash(
            :error,
            "Your Spotify session has expired. Please log in again."
          )
      end
    else
      {:error, :timeout} -> put_unreachable_flash(conn)
      _ -> conn
    end
  end

  defp put_unreachable_flash(conn) do
    Phoenix.Controller.put_flash(conn, :error, "We couldn't reach Spotify. Please reload the page to try again.")
  end

  defp decrypt_token(nil), do: {:error, :missing}

  defp decrypt_token(encrypted) do
    Phoenix.Token.verify(SetlistifyWeb.Endpoint, TokenSalts.spotify_refresh_token(), encrypted, max_age: 86_400 * 30)
  end
end
