defmodule ExImap.Server.AppendOptions do
  @moduledoc "Options for the APPEND session callback."
  defstruct flags: [], time: nil

  @type t :: %__MODULE__{flags: [String.t()], time: DateTime.t() | NaiveDateTime.t() | nil}
end
