defmodule ExImap.Server.FetchItemBinarySection do
  @moduledoc "A BINARY[...] / BINARY.PEEK[...] FETCH item."
  defstruct part: [], partial: nil, peek: false

  @type t :: %__MODULE__{
          part: [pos_integer()],
          partial: {non_neg_integer(), non_neg_integer()} | nil,
          peek: boolean()
        }
end
