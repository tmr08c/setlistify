defmodule Setlistify.Spotify.Api.ExternalClientLimitsTest do
  use Setlistify.DataCase, async: false

  import ExUnit.CaptureLog

  alias Setlistify.Spotify.API.ExternalClient

  setup do
    original = Application.get_env(:setlistify, :spotify_req_options)
    on_exit(fn -> Application.put_env(:setlistify, :spotify_req_options, original) end)
  end

  test "session request options bound the request and are accepted by the real HTTP adapter" do
    opts = ExternalClient.session_request_opts()

    assert opts[:finch][:pool_timeout] + opts[:finch][:conn_opts][:transport_opts][:timeout] + opts[:receive_timeout] <
             5000

    assert opts[:retry] == false

    # A closed port: a bad option shape would raise instead of returning a transport error
    assert {:error, %Req.TransportError{}} = Req.get(Req.merge(Req.new(), [url: "http://localhost:1"] ++ opts))
  end

  test "doesn't retry when restoring a session" do
    Application.put_env(:setlistify, :spotify_req_options, plug: {Req.Test, MySpotifyStub}, retry_delay: 0)
    Req.Test.expect(MySpotifyStub, &Plug.Conn.send_resp(&1, 503, ""))

    capture_log(fn ->
      assert {:error, _reason} = ExternalClient.refresh_to_user_session("refresh")
    end)

    # A retry would need a second expectation, and fail on the unexpected request
    Req.Test.verify!()
  end

  test "keeps retries when signing in" do
    Application.put_env(:setlistify, :spotify_req_options, plug: {Req.Test, MySpotifyStub}, retry_delay: 0)

    tokens = %{"access_token" => "a", "refresh_token" => "r", "expires_in" => 3600}
    Req.Test.expect(MySpotifyStub, &Req.Test.json(&1, tokens))
    Req.Test.expect(MySpotifyStub, &Plug.Conn.send_resp(&1, 503, ""))
    Req.Test.expect(MySpotifyStub, &Req.Test.json(&1, %{"id" => "user_1", "display_name" => "Test User"}))

    capture_log(fn ->
      assert {:ok, %{user_id: "user_1"}} = ExternalClient.exchange_code("code", "http://localhost/callback")
    end)

    Req.Test.verify!()
  end
end
