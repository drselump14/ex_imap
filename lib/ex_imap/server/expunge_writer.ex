defmodule ExImap.Server.ExpungeWriter do
  @moduledoc "Writer passed to `expunge/3` session callbacks."

  alias ExImap.Server.Wire

  defstruct sink: nil

  @type t :: %__MODULE__{sink: term()}

  @doc "Writes `* <seq> EXPUNGE`."
  @spec write_expunge(t(), pos_integer()) :: :ok
  def write_expunge(%__MODULE__{} = writer, seq) do
    Wire.write(writer.sink, ["* ", Integer.to_string(seq), " EXPUNGE\r\n"])
  end
end
