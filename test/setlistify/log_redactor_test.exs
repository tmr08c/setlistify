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
end
