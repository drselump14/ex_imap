defmodule ExImap.QuotaResourceData do
  @moduledoc "Usage and limit for a single quota resource."
  defstruct [:usage, :limit]

  @type t :: %__MODULE__{usage: non_neg_integer | nil, limit: non_neg_integer | nil}
end
