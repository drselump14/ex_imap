defmodule ExImap.Server.GreetingData do
  @moduledoc "Data returned alongside a session when a connection is accepted."
  defstruct pre_auth: false

  @type t :: %__MODULE__{pre_auth: boolean()}
end
