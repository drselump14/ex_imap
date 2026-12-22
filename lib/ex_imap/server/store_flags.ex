defmodule ExImap.Server.StoreFlags do
  @moduledoc "Flag mutation requested by STORE/UID STORE."
  defstruct op: :set, silent: false, flags: []

  @type op :: :set | :add | :remove
  @type t :: %__MODULE__{op: op(), silent: boolean(), flags: [String.t()]}
end
