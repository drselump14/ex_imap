defmodule ExImap.Server.SelectOptions do
  @moduledoc "Options for the SELECT/EXAMINE session callback."
  defstruct read_only: false

  @type t :: %__MODULE__{read_only: boolean()}
end
