defmodule ExImap.Server.FetchItemBinarySectionSize do
  @moduledoc "A BINARY.SIZE[...] FETCH item."
  defstruct part: []

  @type t :: %__MODULE__{part: [pos_integer()]}
end
