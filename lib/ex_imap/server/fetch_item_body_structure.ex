defmodule ExImap.Server.FetchItemBodyStructure do
  @moduledoc "BODY/BODYSTRUCTURE item options."
  defstruct extended: false, non_extended: false

  @type t :: %__MODULE__{extended: boolean(), non_extended: boolean()}
end
