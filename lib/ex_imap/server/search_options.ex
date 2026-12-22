defmodule ExImap.Server.SearchOptions do
  @moduledoc "SEARCH RETURN options."
  defstruct return_min: false,
            return_max: false,
            return_all: false,
            return_count: false,
            return_save: false

  @type t :: %__MODULE__{}
end
