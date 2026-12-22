defmodule ExImap.ThreadData do
  @moduledoc """
  A THREAD response thread list (RFC 5256). `chain` is the message sequence
  number or UID chain at the root of the thread; `sub_threads` are nested
  threads.
  """
  defstruct chain: [], sub_threads: []

  @type t :: %__MODULE__{chain: [pos_integer], sub_threads: [t]}
end
