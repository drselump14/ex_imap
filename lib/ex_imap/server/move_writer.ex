defmodule ExImap.Server.MoveWriter do
  @moduledoc """
  Writer passed to `move/4` session callbacks.

  Backends should call `write_copy_data/2` once (if they have UIDPLUS copy
  data) followed by `write_expunge/2` for each moved message.
  """

  alias ExImap.{CopyData, NumSet}
  alias ExImap.Server.Wire

  defstruct sink: nil

  @type t :: %__MODULE__{sink: term()}

  @doc "Writes the untagged `* OK [COPYUID ...] COPY completed` response."
  @spec write_copy_data(t(), CopyData.t() | nil) :: :ok
  def write_copy_data(_writer, nil), do: :ok

  def write_copy_data(%__MODULE__{} = writer, %CopyData{} = data) do
    src = data.source_uids |> NumSet.new() |> NumSet.to_string()
    dst = data.dest_uids |> NumSet.new() |> NumSet.to_string()

    Wire.write(writer.sink, [
      "* OK [COPYUID ",
      Integer.to_string(data.uid_validity || 0),
      " ",
      src,
      " ",
      dst,
      "] COPY completed\r\n"
    ])
  end

  @doc "Writes `* <seq> EXPUNGE`."
  @spec write_expunge(t(), pos_integer()) :: :ok
  def write_expunge(%__MODULE__{} = writer, seq) do
    Wire.write(writer.sink, ["* ", Integer.to_string(seq), " EXPUNGE\r\n"])
  end
end
