defmodule ExImap.Server.FetchResponseWriter do
  @moduledoc """
  Accumulates the data items of one `* <seq> FETCH (...)` response and writes
  it on `close/1`.

  `options` carries the fetch writer options: `body_structure` with
  `extended`/`non_extended` booleans.
  """

  alias ExImap.BodyStructure
  alias ExImap.Server.Wire

  defstruct sink: nil, seq: nil, items: [], options: %{}

  @type t :: %__MODULE__{
          sink: term(),
          seq: pos_integer(),
          items: [iodata()],
          options: map()
        }

  @doc "Adds the `UID` item."
  @spec write_uid(t(), pos_integer()) :: t()
  def write_uid(writer, uid), do: add(writer, ["UID ", Integer.to_string(uid)])

  @doc "Adds the `FLAGS` item."
  @spec write_flags(t(), [binary()]) :: t()
  def write_flags(writer, flags), do: add(writer, ["FLAGS ", Wire.flag_list(flags)])

  @doc "Adds the `RFC822.SIZE` item."
  @spec write_rfc822_size(t(), non_neg_integer()) :: t()
  def write_rfc822_size(writer, size), do: add(writer, ["RFC822.SIZE ", Integer.to_string(size)])

  @doc "Adds the `INTERNALDATE` item."
  @spec write_internal_date(t(), DateTime.t() | NaiveDateTime.t() | nil) :: t()
  def write_internal_date(writer, date),
    do: add(writer, ["INTERNALDATE ", Wire.date_time(date)])

  @doc "Adds the `MODSEQ` item (CONDSTORE)."
  @spec write_modseq(t(), non_neg_integer()) :: t()
  def write_modseq(writer, modseq), do: add(writer, ["MODSEQ (", Integer.to_string(modseq), ")"])

  @doc "Adds the `ENVELOPE` item."
  @spec write_envelope(t(), ExImap.Envelope.t() | nil) :: t()
  def write_envelope(writer, envelope), do: add(writer, ["ENVELOPE ", Wire.envelope(envelope)])

  @doc "Adds the `BODY` and/or `BODYSTRUCTURE` item."
  @spec write_body_structure(t(), BodyStructure.t()) :: t()
  def write_body_structure(writer, structure) do
    options = writer.options
    bs_opts = Map.get(options, :body_structure)

    writer =
      if non_extended?(bs_opts) do
        add(writer, ["BODY ", Wire.body_structure(structure, false)])
      else
        writer
      end

    if extended?(bs_opts) do
      add(writer, ["BODYSTRUCTURE ", Wire.body_structure(structure, true)])
    else
      writer
    end
  end

  @doc "Adds a `BODY[...]` (or obsolete) item with a literal value."
  @spec write_body_section(t(), map() | struct(), binary() | nil) :: t()
  def write_body_section(writer, section, data) do
    data = data || ""
    item = Map.get(section, :obsolete) || Wire.body_section_item(section)
    add(writer, [item, " ", Wire.literal(data, false)])
  end

  @doc "Adds a `BINARY[...]` item with a literal8 value."
  @spec write_binary_section(t(), map() | struct(), binary() | nil) :: t()
  def write_binary_section(writer, section, data) do
    data = data || ""
    part = Wire.binary_section_part(section)
    origin = Wire.body_section_origin(section)
    add(writer, ["BINARY[", part, "]", origin, " ", Wire.literal(data, true)])
  end

  @doc "Adds a `BINARY.SIZE[...]` item."
  @spec write_binary_section_size(t(), map() | struct(), non_neg_integer()) :: t()
  def write_binary_section_size(writer, section, size) do
    part = Wire.binary_section_part(section)
    add(writer, ["BINARY.SIZE[", part, "] ", Integer.to_string(size)])
  end

  @doc "Writes the complete FETCH response and closes the writer."
  @spec close(t()) :: :ok
  def close(%__MODULE__{} = writer) do
    items = Enum.reverse(writer.items)

    Wire.write(writer.sink, [
      "* ",
      Integer.to_string(writer.seq),
      " FETCH (",
      Enum.intersperse(items, " "),
      ")\r\n"
    ])
  end

  defp add(writer, item), do: %{writer | items: [item | writer.items]}

  defp non_extended?(%{non_extended: true}), do: true
  defp non_extended?(_), do: false

  defp extended?(%{extended: true}), do: true
  defp extended?(_), do: false
end
