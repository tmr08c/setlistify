defmodule SetlistifyWeb.TokenRedactionTest do
  use SetlistifyWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Hammox
  import Phoenix.LiveViewTest

  alias Setlistify.Spotify

  require OpenTelemetry.Tracer
  require Record

  @moduletag :capture_log

  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  setup :set_mox_global

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  defp crash_log(fun) do
    capture_log(fn ->
      catch_exit(fun.())
      Process.sleep(100)
      Logger.flush()
    end)
  end

  defp exception_attributes(span_name) do
    assert_receive {:span, span(name: ^span_name, events: events)}
    [{:event, _time, :exception, attributes}] = :otel_events.list(events)
    :otel_attributes.map(attributes)
  end

  describe "LiveView exception spans" do
    setup do
      :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
      on_exit(fn -> capture_log(fn -> :otel_simple_processor.set_exporter(:none) end) end)
    end

    test "leave out the arguments of the failing call", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      render_hook(view, "apple_music_authorized", %{"user_token" => "FAKE-ASSIGNED", "storefront" => "us"})
      crash_log(fn -> render_hook(view, "unknown_event", %{"user_token" => "FAKE-PARAM"}) end)

      attributes = exception_attributes("SetlistifyWeb.HomeLive.handle_event#unknown_event")

      assert attributes[:"exception.type"] == "Elixir.UndefinedFunctionError"
      assert attributes[:"exception.stacktrace"] =~ "SetlistifyWeb.HomeLive.handle_event/3"
      refute inspect(attributes) =~ "FAKE"
    end

    test "hide tokens in the exception message" do
      assert_raise KeyError, fn ->
        :telemetry.span([:phoenix, :live_view, :mount], %{socket: %{view: SetlistifyWeb.HomeLive}}, fn ->
          raise KeyError, key: :missing, term: %{user_token: "FAKE-TERM"}
        end)
      end

      attributes = exception_attributes("SetlistifyWeb.HomeLive.mount")

      assert attributes[:"exception.message"] =~ "key :missing not found"
      refute inspect(attributes) =~ "FAKE"
    end
  end

  describe "LiveView crash reports" do
    test "hide the Apple Music token held in assigns and sent in event params", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      render_hook(view, "apple_music_authorized", %{"user_token" => "FAKE-ASSIGNED", "storefront" => "us"})

      log = crash_log(fn -> render_hook(view, "unknown_event", %{"user_token" => "FAKE-PARAM"}) end)

      assert log =~ "unknown_event"
      assert log =~ "SetlistifyWeb.HomeLive"
      refute log =~ "FAKE-ASSIGNED"
      refute log =~ "FAKE-PARAM"
    end

    test "hide the session cookie's tokens when mounting fails", %{conn: conn} do
      test_pid = self()
      user_id = "user-mount-crash"

      stub(Spotify.API.MockClient, :get_embed, fn _ ->
        if self() != test_pid, do: raise("mount failed")
        {:ok, "<p></p>"}
      end)

      {:ok, _pid} =
        Spotify.SessionManager.start_link(
          {user_id,
           %Spotify.UserSession{
             access_token: "FAKE-ACCESS",
             refresh_token: "FAKE-REFRESH",
             expires_at: System.system_time(:second) + 3600,
             user_id: user_id,
             username: "Test User"
           }}
        )

      conn =
        Plug.Test.init_test_session(conn,
          user_id: user_id,
          auth_provider: "spotify",
          refresh_token: "FAKE-COOKIE-REFRESH",
          user_token: "FAKE-COOKIE-APPLE"
        )

      log = crash_log(fn -> live(conn, ~p"/playlists?provider=spotify&url=x") end)

      assert log =~ "mount failed"
      assert log =~ user_id
      refute log =~ "FAKE-COOKIE-REFRESH"
      refute log =~ "FAKE-COOKIE-APPLE"
      refute log =~ "FAKE-ACCESS"
    end

    test "are not triggered by an Apple Music authorization without a storefront", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      html = render_hook(view, "apple_music_authorized", %{"user_token" => "FAKE-PARAM"})

      assert html =~ "Apple Music sign-in failed"
    end
  end

  test "parameter logs hide tokens and OAuth values" do
    params = Map.new(~w(user_token access_token refresh_token token code state), &{&1, "FAKE-#{&1}"})

    filtered = Phoenix.Logger.filter_values(Map.put(params, "query", "Radiohead"))

    assert filtered["query"] == "Radiohead"
    for key <- Map.keys(params), do: assert(filtered[key] == "[FILTERED]")
  end

  test "the OAuth callback's query string is removed from the request span", %{conn: conn} do
    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
    on_exit(fn -> capture_log(fn -> :otel_simple_processor.set_exporter(:none) end) end)

    OpenTelemetry.Tracer.with_span "request", %{attributes: %{"url.query": "code=FAKE-CODE&state=FAKE-STATE"}} do
      # Under Cowboy the request runs in a child of the process that owns the span
      Task.await(Task.async(fn -> get(conn, ~p"/oauth/callbacks/spotify?code=FAKE-CODE&state=FAKE-STATE") end))
    end

    assert_receive {:span, span(name: "GET /oauth/callbacks/:provider", attributes: attributes)}
    assert :otel_attributes.map(attributes)[:"url.query"] == "[FILTERED]"
  end
end
