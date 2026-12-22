defmodule Setlistify.Spotify.Api.ExternalClientLimitsTest do
  # Not async: replaces the Req options for the whole application.
  use Setlistify.DataCase, async: false

  import ExUnit.CaptureLog

  alias Setlistify.Spotify.API.ExternalClient

  setup do
    original = Application.get_env(:setlistify, :spotify_req_options)
    on_exit(fn -> Application.put_env(:setlistify, :spotify_req_options, original) end)
  end

  # Records each request. Without the test config's `retry: false`, only the
  # client's own options stop Req from retrying.
  defp record_requests(extra_opts \\ []) do
    test_pid = self()

    adapter = fn request ->
      send(test_pid, {:request, request})

      response =
        if request.url.path == "/v1/me",
          do: Req.Response.new(status: 503),
          else: Req.Response.new(status: 200, body: %{"access_token" => "a", "expires_in" => 3600})

      {request, response}
    end

    Application.put_env(:setlistify, :spotify_req_options, [adapter: adapter] ++ extra_opts)
  end

  test "bounds the requests made while restoring a session" do
    record_requests()

    capture_log(fn ->
      assert {:error, :failed_to_fetch_profile} = ExternalClient.refresh_to_user_session("refresh")
    end)

    for path <- ["/api/token", "/v1/me"] do
      assert_received {:request, %{url: %{path: ^path}, options: options}}
      assert options.receive_timeout == 5000
      assert options.connect_options == [timeout: 5000]
      assert options.retry == false
    end

    refute_received {:request, _}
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

  test "configured options take precedence" do
    record_requests(receive_timeout: 10)

    assert {:ok, _} = ExternalClient.refresh_token("refresh")
    assert_received {:request, %{options: %{receive_timeout: 10}}}
  end
end
