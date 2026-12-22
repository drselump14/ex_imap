defmodule ExImap.MyRightsData do
  @moduledoc "Data returned by MYRIGHTS: the mailbox and the current user's rights."
  defstruct [:mailbox, :rights]

  @type t :: %__MODULE__{mailbox: String.t() | nil, rights: String.t() | nil}
end
