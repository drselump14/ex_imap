defmodule ExImap.MemServer.Message do
  @moduledoc false
  # A stored message, with the FETCH, STORE and SEARCH logic for it.

  alias ExImap.Dates
  alias ExImap.Server.{FetchOptions, FetchResponseWriter, MIME, SearchCriteria, StoreFlags}
  alias ExImap.Server.Message, as: Extract

  @enforce_keys [:uid, :data, :time]
  defstruct [:uid, :data, :time, flags: MapSet.new()]

  @type t :: %__MODULE__{
          uid: pos_integer(),
          data: binary(),
          time: DateTime.t(),
          flags: MapSet.t(String.t())
        }

  @doc "Flags are case-insensitive, so they are stored in lower case."
  def canonical_flag(flag), do: String.downcase(flag)

  def flag?(%__MODULE__{flags: flags}, flag), do: MapSet.member?(flags, canonical_flag(flag))

  def flag_list(%__MODULE__{flags: flags}), do: Enum.sort(flags)

  def store(%__MODULE__{} = msg, %StoreFlags{op: op, flags: flags}) do
    flags = MapSet.new(flags, &canonical_flag/1)

    case op do
      :set -> %{msg | flags: flags}
      :add -> %{msg | flags: MapSet.union(msg.flags, flags)}
      :remove -> %{msg | flags: MapSet.difference(msg.flags, flags)}
    end
  end

  ## FETCH

  def fetch(%__MODULE__{} = msg, writer, %FetchOptions{} = options) do
    writer
    |> FetchResponseWriter.write_uid(msg.uid)
    |> write_if(options.flags, &FetchResponseWriter.write_flags(&1, flag_list(msg)))
    |> write_if(options.internal_date, &FetchResponseWriter.write_internal_date(&1, msg.time))
    |> write_if(
      options.rfc822_size,
      &FetchResponseWriter.write_rfc822_size(&1, byte_size(msg.data))
    )
    |> write_if(
      options.envelope,
      &FetchResponseWriter.write_envelope(&1, Extract.extract_envelope(msg.data))
    )
    |> write_if(
      options.body_structure,
      &FetchResponseWriter.write_body_structure(&1, Extract.extract_body_structure(msg.data))
    )
    |> write_each(options.body_section, fn writer, section ->
      data = Extract.extract_body_section(msg.data, section)
      FetchResponseWriter.write_body_section(writer, section, data)
    end)
    |> write_each(options.binary_section, fn writer, section ->
      data = Extract.extract_binary_section(msg.data, section)
      FetchResponseWriter.write_binary_section(writer, section, data)
    end)
    |> write_each(options.binary_section_size, fn writer, section ->
      size = Extract.extract_binary_section_size(msg.data, section)
      FetchResponseWriter.write_binary_section_size(writer, section, size)
    end)
    |> FetchResponseWriter.close()
  end

  defp write_if(writer, requested, fun), do: if(requested, do: fun.(writer), else: writer)
  defp write_each(writer, sections, fun), do: Enum.reduce(sections, writer, &fun.(&2, &1))

  ## SEARCH

  @doc """
  Whether the message matches. Number sets must have been made static. `seq` is
  0 if the client does not know the message yet.
  """
  def match?(%__MODULE__{} = msg, seq, %SearchCriteria{} = c) do
    Enum.all?(c.seq_num, &ExImap.NumSet.contains?(&1, seq)) and
      Enum.all?(c.uid, &ExImap.NumSet.contains?(&1, msg.uid)) and
      date_match?(msg.time, c.since, c.before) and
      Enum.all?(c.flag, &flag?(msg, &1)) and
      not Enum.any?(c.not_flag, &flag?(msg, &1)) and
      (c.larger == 0 or byte_size(msg.data) > c.larger) and
      (c.smaller == 0 or byte_size(msg.data) < c.smaller) and
      content_match?(msg, c) and
      not Enum.any?(c.not, &match?(msg, seq, &1)) and
      Enum.all?(c.or, fn [a, b] -> match?(msg, seq, a) or match?(msg, seq, b) end)
  end

  defp content_match?(msg, %{
         header: [],
         sent_since: nil,
         sent_before: nil,
         text: [],
         body: []
       }),
       do: is_binary(msg.data)

  defp content_match?(msg, c) do
    entity = MIME.parse_message(msg.data)

    Enum.all?(c.header, fn %{key: key, value: pattern} ->
      values_match?(MIME.header_values(entity.header, key), pattern)
    end) and
      sent_match?(entity.header, c) and
      Enum.all?(c.text, &entity_match?(entity, &1, true)) and
      Enum.all?(c.body, &entity_match?(entity, &1, false))
  end

  defp sent_match?(_header, %{sent_since: nil, sent_before: nil}), do: true

  defp sent_match?(header, c) do
    case Dates.parse_rfc5322(MIME.header_get(header, "Date"), :keep_offset) do
      nil -> false
      date -> date_match?(date, c.sent_since, c.sent_before)
    end
  end

  defp date_match?(time, since, before) do
    date = DateTime.to_date(time)

    (since == nil or Date.compare(date, since) != :lt) and
      (before == nil or Date.compare(date, before) == :lt)
  end

  defp values_match?(values, ""), do: values != []

  defp values_match?(values, pattern),
    do: Enum.any?(values, &contains?(MIME.decode_words(&1), pattern))

  defp entity_match?(_entity, "", _header?), do: true

  defp entity_match?(%{header: header, body: body}, pattern, header?) do
    {type, params} = MIME.content_type(header)

    cond do
      header? and values_match?(Enum.map(header.fields, & &1.value), pattern) ->
        true

      String.starts_with?(type, "multipart/") ->
        body
        |> MIME.multipart_parts(Map.get(params, "boundary", ""))
        |> Enum.any?(&entity_match?(&1, pattern, header?))

      String.starts_with?(type, ["text/", "message/"]) ->
        body
        |> MIME.decode_transfer(MIME.header_get(header, "Content-Transfer-Encoding"))
        |> contains?(pattern)

      true ->
        false
    end
  end

  defp contains?(text, pattern),
    do: String.contains?(String.downcase(text), String.downcase(pattern))
end
