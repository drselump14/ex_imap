defmodule ExImap.QuotaData do
  @moduledoc """
  Data returned by GETQUOTA and each QUOTA response in GETQUOTAROOT.
  `resources` maps resource type strings (e.g. `"STORAGE"`, `"MESSAGE"`) to
  `%ExImap.QuotaResourceData{}`.
  """
  defstruct [:root, resources: %{}]

  @type t :: %__MODULE__{
          root: String.t() | nil,
          resources: %{optional(String.t()) => ExImap.QuotaResourceData.t()}
        }
end
