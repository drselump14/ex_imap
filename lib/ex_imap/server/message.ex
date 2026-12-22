defmodule ExImap.Server.Message do
  @moduledoc """
  Extracts IMAP FETCH data from raw RFC 5322/MIME messages.

  These helpers are used by server backends (including `ExImap.MemServer`) to
  implement envelope, body structure, body section, binary section and
  binary section size extraction without external dependencies.
  """

  alias ExImap.{Address, BodyStructure, Dates, Envelope}
  alias ExImap.BodyStructure.{MultiPart, SinglePart}
  alias ExImap.Server.MIME

  @type header :: MIME.header()

  @doc "Extracts an `ExImap.Envelope` from a raw message or parsed header."
  @spec extract_envelope(binary() | header()) :: Envelope.t()
  def extract_envelope(input) do
    header =
      if is_binary(input) do
        MIME.parse_message(input).header
      else
        input
      end

    date_raw = MIME.header_get(header, "Date")
    subject = MIME.header_get(header, "Subject")

    %Envelope{
      date: Dates.parse_rfc5322(date_raw, :keep_offset),
      date_raw: date_raw,
      subject: MIME.decode_words(subject),
      from: parse_address_list(MIME.header_get(header, "From")),
      sender: parse_address_list(MIME.header_get(header, "Sender")),
      reply_to: parse_address_list(MIME.header_get(header, "Reply-To")),
      to: parse_address_list(MIME.header_get(header, "To")),
      cc: parse_address_list(MIME.header_get(header, "Cc")),
      bcc: parse_address_list(MIME.header_get(header, "Bcc")),
      in_reply_to: parse_msg_id_list(MIME.header_get(header, "In-Reply-To")),
      message_id: parse_msg_id(MIME.header_get(header, "Message-ID"))
    }
  end

  @doc "Extracts a `BODY/BODYSTRUCTURE` tree from a raw message."
  @spec extract_body_structure(binary()) :: BodyStructure.t()
  def extract_body_structure(raw) when is_binary(raw) do
    raw |> MIME.parse_message() |> body_structure_of()
  end

  defp body_structure_of(%{header: header, body: body}) do
    {media_type, params} = MIME.content_type(header)
    {primary, subtype} = split_media_type(media_type)

    if primary == "multipart" do
      boundary = Map.get(params, "boundary", "")
      children = body |> MIME.multipart_parts(boundary) |> Enum.map(&body_structure_of/1)

      %MultiPart{
        subtype: subtype,
        params: params,
        children: children,
        disposition: MIME.content_disposition(header),
        language: nonempty(MIME.content_language(header)),
        location: nonempty(MIME.header_get(header, "Content-Location")),
        extended: true
      }
    else
      part = %SinglePart{
        type: primary,
        subtype: subtype,
        params: params,
        id: nonempty(MIME.header_get(header, "Content-Id")),
        description: nonempty(MIME.header_get(header, "Content-Description")),
        encoding: MIME.header_get(header, "Content-Transfer-Encoding"),
        size: byte_size(body),
        disposition: MIME.content_disposition(header),
        language: nonempty(MIME.content_language(header)),
        location: nonempty(MIME.header_get(header, "Content-Location")),
        extended: true
      }

      cond do
        primary == "text" ->
          %{part | lines: count_lines(body)}

        media_type in ["message/rfc822", "message/global"] ->
          child = MIME.parse_message(body)

          %{
            part
            | lines: count_lines(body),
              message_envelope: extract_envelope(child.header),
              message_body: body_structure_of(child)
          }

        true ->
          part
      end
    end
  end

  @doc "Extracts a BODY[...] section. Returns nil when the part does not exist."
  @spec extract_body_section(binary(), struct() | map()) :: binary() | nil
  def extract_body_section(raw, section) when is_binary(raw) do
    %{header: header, body: body} = MIME.parse_message(raw)
    part = Map.get(section, :part, [])
    specifier = Map.get(section, :specifier, :none)

    case find_message_part(header, body, part) do
      nil ->
        nil

      {parent_media_type, header, body} ->
        {header, body} =
          if part != [] and specifier in [:header, :text] do
            open_message_part(header, body, parent_media_type)
          else
            {header, body}
          end

        header = filter_section_header(header, section)

        write_header? =
          case specifier do
            :none -> part == []
            :text -> false
            :header -> true
            :mime -> true
          end

        header_part = if write_header?, do: MIME.write_header(header), else: <<>>

        body_part =
          if specifier in [:none, :text] do
            body
          else
            <<>>
          end

        apply_partial(header_part <> body_part, Map.get(section, :partial))
    end
  end

  @doc "Extracts a BINARY[...] section, decoding Content-Transfer-Encoding."
  @spec extract_binary_section(binary(), struct() | map()) :: binary() | nil
  def extract_binary_section(raw, section) when is_binary(raw) do
    %{header: header, body: body} = MIME.parse_message(raw)
    part = Map.get(section, :part, [])

    case find_message_part(header, body, part) do
      nil ->
        nil

      {_parent, header, body} ->
        encoding = MIME.header_get(header, "Content-Transfer-Encoding")
        decoded = MIME.decode_transfer(body, encoding)

        data =
          if part == [] do
            MIME.write_header(header) <> decoded
          else
            decoded
          end

        apply_partial(data, Map.get(section, :partial))
    end
  end

  @doc "Returns the byte size of a BINARY[...] section."
  @spec extract_binary_section_size(binary(), struct() | map() | [pos_integer()]) ::
          non_neg_integer()
  def extract_binary_section_size(raw, %{part: part}), do: extract_binary_section_size(raw, part)

  def extract_binary_section_size(raw, part) when is_list(part) do
    case extract_binary_section(raw, %{part: part, partial: nil}) do
      nil -> 0
      data -> byte_size(data)
    end
  end

  @doc "Applies a `{offset, size}` partial range to a binary."
  @spec apply_partial(binary() | nil, {non_neg_integer(), integer()} | nil) :: binary() | nil
  def apply_partial(nil, _partial), do: nil
  def apply_partial(data, nil), do: data

  def apply_partial(data, {offset, size}) do
    len = byte_size(data)

    if offset > len or offset < 0 do
      nil
    else
      remaining = len - offset
      take = if size >= 0 and size < remaining, do: size, else: remaining
      binary_part(data, offset, take)
    end
  end

  # ---------------------------------------------------------------------------
  # Part traversal

  defp find_message_part(header, body, part_path) do
    {media_type, _params} = MIME.content_type(header)

    part_path =
      if not String.starts_with?(media_type, "multipart/") and part_path != [] and
           hd(part_path) == 1 do
        tl(part_path)
      else
        part_path
      end

    traverse(header, body, part_path, "")
  end

  defp traverse(header, body, [], parent_media_type), do: {parent_media_type, header, body}

  defp traverse(header, body, [part_num | rest], parent_media_type) do
    {header, body} = open_message_part(header, body, parent_media_type)
    {media_type, params} = MIME.content_type(header)

    if String.starts_with?(media_type, "multipart/") do
      boundary = Map.get(params, "boundary", "")
      parts = MIME.multipart_parts(body, boundary)

      case Enum.at(parts, part_num - 1) do
        nil ->
          nil

        part ->
          traverse(part.header, part.body, rest, media_type)
      end
    else
      if part_num != 1 do
        nil
      else
        traverse(header, body, rest, parent_media_type)
      end
    end
  end

  defp open_message_part(header, body, parent_media_type) do
    {media_type, _params} = MIME.content_type(header)

    media_type =
      if not MIME.header_has?(header, "Content-Type") and parent_media_type == "multipart/digest" do
        "message/rfc822"
      else
        media_type
      end

    if media_type in ["message/rfc822", "message/global"] do
      child = MIME.parse_message(body)
      {child.header, child.body}
    else
      {header, body}
    end
  end

  defp filter_section_header(header, section) do
    fields = Map.get(section, :header_fields, [])
    not_fields = Map.get(section, :header_fields_not, [])

    cond do
      fields not in [nil, []] -> MIME.filter_header(header, fields, [], :keep)
      not_fields not in [nil, []] -> MIME.filter_header(header, [], not_fields, :exclude)
      true -> header
    end
  end

  # ---------------------------------------------------------------------------
  # Header parsing helpers

  defp split_media_type(media_type) do
    case String.split(media_type, "/", parts: 2) do
      [type, subtype] -> {type, subtype}
      [type] -> {type, ""}
      [] -> {"", ""}
    end
  end

  defp count_lines(bin), do: count_lines(bin, 0)
  defp count_lines(<<>>, acc), do: acc
  defp count_lines(<<?\n, rest::binary>>, acc), do: count_lines(rest, acc + 1)
  defp count_lines(<<_, rest::binary>>, acc), do: count_lines(rest, acc)

  defp nonempty([]), do: nil
  defp nonempty(""), do: nil
  defp nonempty(value), do: value

  defp parse_address_list(""), do: []

  defp parse_address_list(value) do
    value
    |> split_addresses()
    |> Enum.flat_map(&parse_address/1)
  end

  defp split_addresses(value), do: split_addresses(value, false, false, 0, "", [])

  defp split_addresses(<<>>, _quoted, _escaped, _angle, current, acc),
    do: Enum.reverse([current | acc])

  defp split_addresses(<<c, rest::binary>>, quoted, escaped, angle, current, acc) do
    cond do
      escaped ->
        split_addresses(rest, quoted, false, angle, current <> <<c>>, acc)

      c == ?\\ and quoted ->
        split_addresses(rest, quoted, true, angle, current <> <<c>>, acc)

      c == ?" ->
        split_addresses(rest, not quoted, false, angle, current <> <<c>>, acc)

      c == ?( and not quoted ->
        {comment, rest} = take_comment(rest, 1, "(")
        split_addresses(rest, quoted, false, angle, current <> comment, acc)

      c == ?< and not quoted ->
        split_addresses(rest, quoted, false, angle + 1, current <> <<c>>, acc)

      c == ?> and not quoted and angle > 0 ->
        split_addresses(rest, quoted, false, angle - 1, current <> <<c>>, acc)

      c == ?, and not quoted and angle == 0 ->
        split_addresses(rest, quoted, false, angle, "", [current | acc])

      # A group: "name: address, address;". Its name is dropped.
      c == ?: and not quoted and angle == 0 and not String.contains?(current, "@") ->
        split_addresses(rest, quoted, false, angle, "", acc)

      c == ?; and not quoted and angle == 0 ->
        split_addresses(rest, quoted, false, angle, "", [current | acc])

      true ->
        split_addresses(rest, quoted, escaped, angle, current <> <<c>>, acc)
    end
  end

  defp take_comment(<<?\\, c, rest::binary>>, depth, acc),
    do: take_comment(rest, depth, <<acc::binary, ?\\, c>>)

  defp take_comment(<<c, rest::binary>>, depth, acc) do
    depth =
      case c do
        ?( -> depth + 1
        ?) -> depth - 1
        _ -> depth
      end

    acc = <<acc::binary, c>>
    if depth == 0, do: {acc, rest}, else: take_comment(rest, depth, acc)
  end

  defp take_comment(<<>>, _depth, acc), do: {acc, ""}

  defp parse_address(raw) do
    text = strip_comments(raw)

    case Regex.run(~r/\A(.*)<([^<>]*)>[^<>]*\z/s, text) do
      [_, name, address] -> address_from(name |> String.trim() |> unquote_display(), address)
      nil -> address_from(trailing_comment(raw), text)
    end
  end

  # Old mail software writes the name as a comment: "bob@example.com (Bob)".
  defp trailing_comment(raw) do
    case Regex.run(~r/\(([^()]*)\)\s*\z/, raw) do
      [_, comment] -> String.trim(comment)
      nil -> ""
    end
  end

  defp address_from(name, address) do
    case Regex.run(~r/\A(.+)@([^@]+)\z/s, String.trim(address)) do
      [_, mailbox, host] ->
        [%Address{name: MIME.decode_words(name), mailbox: unquote_display(mailbox), host: host}]

      nil ->
        []
    end
  end

  defp unquote_display(<<"\"", rest::binary>>) do
    size = byte_size(rest)

    if size > 0 and :binary.at(rest, size - 1) == ?" do
      rest |> binary_part(0, size - 1) |> String.replace(~r/\\(.)/, "\\1")
    else
      rest
    end
  end

  defp unquote_display(name), do: name

  defp strip_comments(bin), do: strip_comments(bin, false, 0, "")

  defp strip_comments(<<>>, _quoted, _depth, acc), do: acc

  defp strip_comments(<<c, rest::binary>>, quoted, depth, acc) do
    cond do
      c == ?\\ and rest != "" ->
        <<escaped, rest::binary>> = rest
        kept = if depth == 0, do: <<c, escaped>>, else: ""
        strip_comments(rest, quoted, depth, acc <> kept)

      c == ?" and depth == 0 ->
        strip_comments(rest, not quoted, depth, acc <> <<c>>)

      c == ?( and not quoted ->
        strip_comments(rest, quoted, depth + 1, acc)

      c == ?) and not quoted and depth > 0 ->
        strip_comments(rest, quoted, depth - 1, acc)

      depth == 0 ->
        strip_comments(rest, quoted, depth, acc <> <<c>>)

      true ->
        strip_comments(rest, quoted, depth, acc)
    end
  end

  # Identifiers without angle brackets are not valid and left out.
  defp parse_msg_id(value), do: value |> parse_msg_id_list() |> List.first("")

  defp parse_msg_id_list(value) do
    for [_, id] <- Regex.scan(~r/<([^<>]*)>/, value), id = String.trim(id), id != "", do: id
  end
end
