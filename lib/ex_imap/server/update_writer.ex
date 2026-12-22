defmodule ExImap.Server.UpdateWriter do
  @moduledoc """
  Writer for unilateral mailbox updates used by `poll/3` and `idle/3`.

  `allow_expunge` mirrors go-imap: commands that must not send `EXPUNGE`
  updates (FETCH, STORE and SEARCH) get a writer that rejects them.
  """

  alias ExImap.Server.Wire

  defstruct sink: nil, allow_expunge: true, imap4rev2: false

  @type t :: %__MODULE__{
          sink: term(),
          allow_expunge: boolean(),
          imap4rev2: boolean()
        }

  @doc "Writes `* <seq> EXPUNGE`."
  @spec write_expunge(t(), pos_integer()) :: :ok | {:error, :expunge_not_allowed}
  def write_expunge(%__MODULE__{allow_expunge: false}, _seq), do: {:error, :expunge_not_allowed}

  def write_expunge(%__MODULE__{} = writer, seq) do
    Wire.write(writer.sink, ["* ", Integer.to_string(seq), " EXPUNGE\r\n"])
  end

  @doc "Writes `* <n> EXISTS`."
  @spec write_num_messages(t(), non_neg_integer()) :: :ok
  def write_num_messages(%__MODULE__{} = writer, n) do
    Wire.write(writer.sink, ["* ", Integer.to_string(n), " EXISTS\r\n"])
  end

  @doc "Writes `* <n> RECENT` unless IMAP4rev2 is enabled."
  @spec write_num_recent(t(), non_neg_integer()) :: :ok
  def write_num_recent(%__MODULE__{imap4rev2: true}, _n), do: :ok

  def write_num_recent(%__MODULE__{} = writer, n) do
    Wire.write(writer.sink, ["* ", Integer.to_string(n), " RECENT\r\n"])
  end

  @doc "Writes `* FLAGS (...)`."
  @spec write_mailbox_flags(t(), [binary()]) :: :ok
  def write_mailbox_flags(%__MODULE__{} = writer, flags) do
    Wire.write(writer.sink, ["* FLAGS ", Wire.flag_list(flags), "\r\n"])
  end

  @doc "Writes `* <seq> FETCH (UID <uid> FLAGS (...))`."
  @spec write_message_flags(t(), pos_integer(), non_neg_integer(), [binary()]) :: :ok
  def write_message_flags(%__MODULE__{} = writer, seq, uid, flags) do
    uid_part = if uid in [nil, 0], do: [], else: ["UID ", Integer.to_string(uid), " "]

    Wire.write(writer.sink, [
      "* ",
      Integer.to_string(seq),
      " FETCH (",
      uid_part,
      "FLAGS ",
      Wire.flag_list(flags),
      ")\r\n"
    ])
  end
end
