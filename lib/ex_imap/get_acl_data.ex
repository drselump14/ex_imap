defmodule ExImap.GetACLData do
  @moduledoc """
  Data returned by GETACL. `rights` maps each rights identifier (a username or
  `"anyone"`) to its right set string.
  """
  defstruct [:mailbox, rights: %{}]

  @type t :: %__MODULE__{
          mailbox: String.t() | nil,
          rights: %{optional(String.t()) => String.t()}
        }
end
