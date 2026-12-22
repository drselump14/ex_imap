defmodule ExImap.Server.ListOptions do
  @moduledoc "Options for the LIST/LSUB session callback."
  defstruct [
    :return_status,
    select_subscribed: false,
    select_remote: false,
    select_recursive_match: false,
    select_special_use: false,
    return_subscribed: false,
    return_children: false,
    return_special_use: false
  ]

  @type t :: %__MODULE__{}
end
