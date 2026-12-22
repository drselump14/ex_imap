defmodule ExImap.GetMetadataData do
  @moduledoc """
  Data returned by GETMETADATA. `entries` maps metadata entry names to their
  values; a `nil` value means the entry was removed or not set.
  """
  defstruct [:mailbox, entries: %{}]

  @type t :: %__MODULE__{
          mailbox: String.t() | nil,
          entries: %{optional(String.t()) => binary | nil}
        }
end
