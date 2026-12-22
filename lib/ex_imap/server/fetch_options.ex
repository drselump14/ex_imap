defmodule ExImap.Server.FetchOptions do
  @moduledoc "Decoded FETCH/UID FETCH options passed to the session callback."
  defstruct [
    :body_structure,
    :changed_since,
    uid: false,
    flags: false,
    internal_date: false,
    rfc822_size: false,
    envelope: false,
    modseq: false,
    body_section: [],
    binary_section: [],
    binary_section_size: [],
    obsolete: %{}
  ]

  @type body_structure :: ExImap.Server.FetchItemBodyStructure.t() | nil
  @type t :: %__MODULE__{}
end
