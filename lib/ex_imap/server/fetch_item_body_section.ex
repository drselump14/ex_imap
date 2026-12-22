defmodule ExImap.Server.FetchItemBodySection do
  @moduledoc "A BODY[...] / BODY.PEEK[...] FETCH item."
  defstruct part: [],
            specifier: :none,
            header_fields: [],
            header_fields_not: [],
            partial: nil,
            peek: false,
            obsolete: nil

  @type t :: %__MODULE__{
          part: [pos_integer()],
          specifier: :none | :header | :text | :mime,
          header_fields: [String.t()],
          header_fields_not: [String.t()],
          partial: {non_neg_integer(), non_neg_integer()} | nil,
          peek: boolean(),
          obsolete: String.t() | nil
        }
end
