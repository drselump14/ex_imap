defmodule ExImap.Server.CreateOptions do
  @moduledoc "Options for the CREATE session callback."
  defstruct special_use: []

  @type t :: %__MODULE__{special_use: [String.t()]}
end
