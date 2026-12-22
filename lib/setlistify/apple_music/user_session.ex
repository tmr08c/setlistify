defmodule Setlistify.AppleMusic.UserSession do
  @moduledoc false
  @type t :: %__MODULE__{
          user_token: String.t(),
          user_id: String.t(),
          storefront: String.t()
        }

  # Keeps the token out of crash reports and logs
  @derive {Inspect, except: [:user_token]}
  @enforce_keys [:user_token, :user_id, :storefront]
  defstruct [:user_token, :user_id, :storefront]
end
