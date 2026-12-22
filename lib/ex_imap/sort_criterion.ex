defmodule ExImap.SortCriterion do
  @moduledoc """
  A SORT criterion. `key` is one of the standard sort keys (`:arrival`,
  `:cc`, `:date`, `:from`, `:size`, `:subject`, `:to` or strings) and
  `reverse` reverses the sort order.
  """
  defstruct [:key, reverse: false]

  @type t :: %__MODULE__{key: atom | String.t(), reverse: boolean}
end
