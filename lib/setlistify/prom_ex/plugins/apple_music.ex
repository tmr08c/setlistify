defmodule Setlistify.PromEx.Plugins.AppleMusic do
  @moduledoc """
  Metrics for signing the Apple Music developer token.

  The gauge only says whether we could sign a token. Apple can still refuse it, for example
  when the key ID is wrong. Every 401 from Apple makes us sign again, so a rising
  `phase="regenerate"` counter is the sign of that.
  """

  use PromEx.Plugin

  @event [:setlistify, :apple_music, :developer_token, :attempt]

  @impl true
  def event_metrics(opts) do
    prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :apple_music) ++ [:developer_token]

    Event.build(:setlistify_apple_music_developer_token_event_metrics, [
      counter(prefix ++ [:attempt, :total],
        event_name: @event,
        description: "Attempts to sign the Apple Music developer token.",
        tags: [:phase, :outcome]
      ),
      last_value(prefix ++ [:signing, :healthy],
        event_name: @event,
        measurement: :healthy,
        description: "1 when the last attempt to sign the Apple Music developer token worked, 0 when it failed."
      )
    ])
  end
end
