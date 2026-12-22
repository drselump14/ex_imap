defmodule ExImap.Server.SearchCriteria do
  @moduledoc "Decoded SEARCH criteria."
  defstruct seq_num: [],
            uid: [],
            since: nil,
            before: nil,
            sent_since: nil,
            sent_before: nil,
            header: [],
            body: [],
            text: [],
            flag: [],
            not_flag: [],
            larger: 0,
            smaller: 0,
            not: [],
            or: []

  @type t :: %__MODULE__{}
end
