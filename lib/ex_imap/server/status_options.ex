defmodule ExImap.Server.StatusOptions do
  @moduledoc "Fields requested by a STATUS command or a LIST-STATUS return option."
  defstruct num_messages: false,
            uid_next: false,
            uid_validity: false,
            num_unseen: false,
            num_deleted: false,
            size: false,
            append_limit: false,
            deleted_storage: false,
            num_recent: false

  @type t :: %__MODULE__{}
end
