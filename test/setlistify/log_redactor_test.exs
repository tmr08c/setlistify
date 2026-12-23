defmodule Setlistify.LogRedactorTest do
  use ExUnit.Case, async: true

  alias Setlistify.LogRedactor
  alias Setlistify.Spotify.UserSession

  test "filter/2 redacts tokens and query strings in a report" do
    session = %UserSession{
      access_token: "FAKE-ACCESS",
      refresh_token: "FAKE-REFRESH",
      expires_at: 0,
      user_id: "user-1",
      username: "Test User"
    }

    conn = %Plug.Conn{query_string: "code=FAKE-CODE&state=FAKE-STATE"}

    report = %{
      session: session,
      pairs: [{"user_token", "FAKE-PAIR"}],
      iodata: ["a" | "b"],
      args: [{:reason, {Endpoint, :call, [conn, []]}}]
    }

    assert %{msg: {:report, redacted}} = LogRedactor.filter(%{msg: {:report, report}}, [])

    assert %UserSession{access_token: "[FILTERED]", user_id: "user-1"} = redacted.session
    assert redacted.pairs == [{"user_token", "[FILTERED]"}]
    assert redacted.iodata == ["a" | "b"]
    assert [{:reason, {Endpoint, :call, [%Plug.Conn{query_string: "[FILTERED]"}, []]}}] = redacted.args
  end

  test "redact/1 hides tokens in request headers" do
    headers = [{"Authorization", "Bearer FAKE-DEVELOPER"}, {"Music-User-Token", "FAKE-USER"}]

    assert LogRedactor.redact(headers) == [
             {"Authorization", "Bearer [FILTERED]"},
             {"Music-User-Token", "[FILTERED]"}
           ]

    output = [headers: headers] |> Req.new() |> LogRedactor.redact() |> inspect()

    refute output =~ "FAKE"
    refute output =~ "Inspect.Error"
    assert output =~ ~s("music-user-token" => ["[FILTERED]"])
  end

  test "redact/1 hides a conn's cookies and OAuth code" do
    conn =
      :get
      |> Plug.Test.conn("/oauth/callbacks/spotify?code=FAKE-CODE&page=kept")
      |> Plug.Conn.put_req_header("cookie", "_setlistify_key=FAKE-REQUEST")
      |> Plug.Conn.put_resp_cookie("_setlistify_key", "FAKE-RESPONSE")
      |> Plug.Conn.fetch_cookies()
      |> Plug.Conn.fetch_query_params()

    output = conn |> LogRedactor.redact() |> inspect(limit: 1000)

    refute output =~ "FAKE"
    assert output =~ "kept"
  end

  test "redact/1 keeps stacktraces under an error named after a token" do
    reason = {:invalid_token, [{Module, :call, 2, [file: ~c"lib/module.ex", line: 1]}]}

    assert LogRedactor.redact(reason) == reason
  end
end
