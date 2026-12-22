defmodule ExImap.Server.MIME do
  @moduledoc false
  # Minimal MIME/message parsing used by server message extraction and the
  # in-memory backend. It keeps the original header field bytes so BODY[HEADER]
  # round-trips, while exposing unfolded field values for MIME/envelope/search.

  alias ExImap.{MimeParams, MimeWords}

  @type field :: %{key: binary(), lower: binary(), value: binary(), raw: binary()}
  @type header :: %{raw: binary(), fields: [field()]}
  @type message :: %{header: header(), body: binary(), raw: binary()}

  @spec parse_message(binary()) :: message()
  def parse_message(raw) when is_binary(raw) do
    {header_bin, body} = split_head_body(raw)
    %{header: parse_header(header_bin), body: body, raw: raw}
  end

  # The header ends at the first empty line, which can be the very first line.
  @spec split_head_body(binary()) :: {binary(), binary()}
  def split_head_body(<<"\r\n", body::binary>>), do: {"", body}
  def split_head_body(<<"\n", body::binary>>), do: {"", body}

  def split_head_body(raw) do
    case :binary.match(raw, ["\n\r\n", "\n\n"]) do
      {i, len} ->
        {binary_part(raw, 0, i), binary_part(raw, i + len, byte_size(raw) - i - len)}

      :nomatch ->
        {"", raw}
    end
  end

  @spec parse_header(binary()) :: header()
  def parse_header(header_bin) do
    lines = split_lines(header_bin)
    blocks = group_field_lines(lines, [])

    fields =
      blocks
      |> Enum.reverse()
      |> Enum.flat_map(fn block ->
        case parse_field_block(block) do
          nil -> []
          field -> [field]
        end
      end)

    raw = fields |> Enum.map(& &1.raw) |> Enum.join("\r\n")
    %{raw: raw, fields: fields}
  end

  defp split_lines(bin) do
    do_split_lines(bin, [])
  end

  defp do_split_lines(<<>>, acc), do: Enum.reverse(acc)

  defp do_split_lines(bin, acc) do
    case :binary.match(bin, "\n") do
      {i, 1} ->
        line = binary_part(bin, 0, i)
        rest = binary_part(bin, i + 1, byte_size(bin) - i - 1)
        do_split_lines(rest, [trim_cr(line) | acc])

      :nomatch ->
        Enum.reverse([trim_cr(bin) | acc])
    end
  end

  defp trim_cr(line) do
    size = byte_size(line)

    if size > 0 and :binary.at(line, size - 1) == ?\r do
      binary_part(line, 0, size - 1)
    else
      line
    end
  end

  defp group_field_lines([], acc), do: acc

  defp group_field_lines([line | rest], acc) do
    if continuation?(line) and acc != [] do
      [current | tail] = acc
      group_field_lines(rest, [[line | current] | tail])
    else
      group_field_lines(rest, [[line] | acc])
    end
  end

  defp continuation?(<<c, _::binary>>) when c in [?\s, ?\t], do: true
  defp continuation?(_), do: false

  defp parse_field_block(lines) do
    lines = Enum.reverse(lines)

    case lines do
      [first | tail] ->
        case :binary.match(first, ":") do
          {i, 1} ->
            key = first |> binary_part(0, i) |> String.trim()
            value_lines = [binary_part(first, i + 1, byte_size(first) - i - 1) | tail]
            value = value_lines |> Enum.map(&String.trim/1) |> Enum.join(" ") |> String.trim()
            raw = Enum.join(lines, "\r\n")
            %{key: key, lower: String.downcase(key), value: value, raw: raw}

          :nomatch ->
            nil
        end

      [] ->
        nil
    end
  end

  @spec write_header(header()) :: binary()
  def write_header(%{raw: ""}), do: "\r\n"

  def write_header(%{fields: fields}) do
    fields |> Enum.map(& &1.raw) |> Enum.join("\r\n") |> Kernel.<>("\r\n\r\n")
  end

  @spec header_get(header(), binary()) :: binary()
  def header_get(%{fields: fields}, key) do
    lower = String.downcase(key)

    fields
    |> Enum.filter(&(&1.lower == lower))
    |> List.last()
    |> case do
      nil -> ""
      field -> field.value
    end
  end

  @spec header_has?(header(), binary()) :: boolean()
  def header_has?(%{fields: fields}, key) do
    lower = String.downcase(key)
    Enum.any?(fields, &(&1.lower == lower))
  end

  @spec header_values(header(), binary()) :: [binary()]
  def header_values(%{fields: fields}, key) do
    lower = String.downcase(key)
    fields |> Enum.filter(&(&1.lower == lower)) |> Enum.map(& &1.value)
  end

  @spec header_field(header(), binary()) :: field() | nil
  def header_field(%{fields: fields}, key) do
    lower = String.downcase(key)
    fields |> Enum.filter(&(&1.lower == lower)) |> List.last()
  end

  @spec filter_header(header(), [binary()], [binary()], :keep | :exclude) :: header()
  def filter_header(header, names, _not_names, :keep) do
    keep = MapSet.new(Enum.map(names, &String.downcase/1))
    fields = Enum.filter(header.fields, &MapSet.member?(keep, &1.lower))
    %{header | fields: fields, raw: fields |> Enum.map(& &1.raw) |> Enum.join("\r\n")}
  end

  def filter_header(header, _names, not_names, :exclude) do
    drop = MapSet.new(Enum.map(not_names, &String.downcase/1))
    fields = Enum.reject(header.fields, &MapSet.member?(drop, &1.lower))
    %{header | fields: fields, raw: fields |> Enum.map(& &1.raw) |> Enum.join("\r\n")}
  end

  @spec decode_words(binary() | nil) :: binary() | nil
  def decode_words(nil), do: nil
  def decode_words(value), do: MimeWords.decode(value)

  @spec content_type(header()) :: {binary(), map()}
  def content_type(header) do
    value = header_get(header, "Content-Type")

    if value == "" do
      {"text/plain", %{}}
    else
      parse_media_type(value)
    end
  end

  @spec parse_media_type(binary()) :: {binary(), map()}
  def parse_media_type(value) do
    [type | params] = split_semicolons(value)
    type = type |> String.trim() |> String.downcase()
    {type, parse_params(params)}
  end

  @spec content_disposition(header()) :: {binary(), map()} | nil
  def content_disposition(header) do
    value = header_get(header, "Content-Disposition")

    if value == "" do
      nil
    else
      [disp | params] = split_semicolons(value)
      disp = disp |> String.trim() |> String.downcase()
      if disp == "", do: nil, else: {disp, parse_params(params)}
    end
  end

  @spec content_language(header()) :: [binary()]
  def content_language(header) do
    case header_get(header, "Content-Language") do
      "" ->
        []

      value ->
        value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    end
  end

  defp split_semicolons(value) do
    do_split_semicolons(value, false, false, "", [])
  end

  defp do_split_semicolons(<<>>, _quoted, _escaped, current, acc),
    do: Enum.reverse([current | acc])

  defp do_split_semicolons(<<c, rest::binary>>, quoted, escaped, current, acc) do
    cond do
      escaped ->
        do_split_semicolons(rest, quoted, false, current <> <<c>>, acc)

      c == ?\\ and quoted ->
        do_split_semicolons(rest, quoted, true, current <> <<c>>, acc)

      c == ?" ->
        do_split_semicolons(rest, not quoted, false, current <> <<c>>, acc)

      c == ?; and not quoted ->
        do_split_semicolons(rest, quoted, false, "", [current | acc])

      true ->
        do_split_semicolons(rest, quoted, escaped, current <> <<c>>, acc)
    end
  end

  defp parse_params(parts) do
    parts
    |> Enum.flat_map(fn part ->
      case :binary.match(part, "=") do
        {i, 1} ->
          key = part |> binary_part(0, i) |> String.trim() |> String.downcase()

          val =
            part
            |> binary_part(i + 1, byte_size(part) - i - 1)
            |> String.trim()
            |> unquote_param()

          if key == "", do: [], else: [{key, decode_words(val)}]

        :nomatch ->
          []
      end
    end)
    |> MimeParams.decode()
  end

  defp unquote_param(<<"\"", rest::binary>>) do
    size = byte_size(rest)

    if size > 0 and :binary.at(rest, size - 1) == ?" do
      rest
      |> binary_part(0, size - 1)
      |> unescape_quoted()
    else
      rest
    end
  end

  defp unquote_param(value), do: value

  defp unescape_quoted(value), do: unescape_quoted(value, [])

  defp unescape_quoted(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()
  defp unescape_quoted(<<?\\, c, rest::binary>>, acc), do: unescape_quoted(rest, [<<c>> | acc])
  defp unescape_quoted(<<c, rest::binary>>, acc), do: unescape_quoted(rest, [<<c>> | acc])

  @spec multipart_parts(binary(), binary()) :: [message()]
  def multipart_parts(body, boundary) when boundary != "" do
    marker = "--" <> boundary

    body
    |> split_lines_keep()
    |> collect_parts(marker, nil, false, [])
    |> Enum.reverse()
  end

  def multipart_parts(_body, _boundary), do: []

  defp split_lines_keep(bin), do: do_split_keep(bin, [])

  defp do_split_keep(<<>>, acc), do: Enum.reverse(acc)

  defp do_split_keep(bin, acc) do
    case :binary.match(bin, "\n") do
      {i, 1} ->
        line = binary_part(bin, 0, i + 1)
        rest = binary_part(bin, i + 1, byte_size(bin) - i - 1)
        do_split_keep(rest, [line | acc])

      :nomatch ->
        Enum.reverse([bin | acc])
    end
  end

  defp collect_parts([], _marker, current, _closing, acc) do
    if current == nil, do: acc, else: [finish_part(current) | acc]
  end

  defp collect_parts([line | rest], marker, current, _closing, acc) do
    case boundary_line(line, marker) do
      :close ->
        if current == nil, do: acc, else: [finish_part(current) | acc]

      :open ->
        acc =
          if current == nil do
            acc
          else
            [finish_part(current) | acc]
          end

        collect_parts(rest, marker, "", false, acc)

      :no ->
        if current == nil do
          collect_parts(rest, marker, nil, false, acc)
        else
          collect_parts(rest, marker, current <> line, false, acc)
        end
    end
  end

  defp boundary_line(line, marker) do
    content = strip_line_ending(line)

    if String.starts_with?(content, marker) do
      suffix = binary_part(content, byte_size(marker), byte_size(content) - byte_size(marker))

      cond do
        String.starts_with?(suffix, "--") ->
          :close

        String.trim(suffix) == "" ->
          :open

        true ->
          :no
      end
    else
      :no
    end
  end

  defp strip_line_ending(line) do
    size = byte_size(line)

    cond do
      size >= 2 and binary_part(line, size - 2, 2) == "\r\n" -> binary_part(line, 0, size - 2)
      size >= 1 and binary_part(line, size - 1, 1) == "\n" -> binary_part(line, 0, size - 1)
      true -> line
    end
  end

  defp finish_part(raw) do
    # The line break immediately preceding a boundary delimiter belongs to the
    # delimiter, not to the part body.
    trimmed = strip_trailing_newline(raw)
    parse_message(trimmed)
  end

  defp strip_trailing_newline(bin) do
    size = byte_size(bin)

    cond do
      size >= 2 and binary_part(bin, size - 2, 2) == "\r\n" -> binary_part(bin, 0, size - 2)
      size >= 1 and binary_part(bin, size - 1, 1) == "\n" -> binary_part(bin, 0, size - 1)
      true -> bin
    end
  end

  @spec decode_transfer(binary(), binary()) :: binary()
  def decode_transfer(body, encoding) do
    case encoding |> String.trim() |> String.downcase() do
      "base64" -> decode_base64_lenient(body)
      "quoted-printable" -> decode_quoted_printable(body, [])
      _ -> body
    end
  end

  defp decode_base64_lenient(body) do
    cleaned = binary_replace_whitespace(body)
    pad = rem(4 - rem(byte_size(cleaned), 4), 4)
    padded = cleaned <> String.duplicate("=", pad)

    case Base.decode64(padded) do
      {:ok, decoded} -> decoded
      :error -> body
    end
  end

  defp binary_replace_whitespace(bin) do
    for <<c <- bin>>, c not in [?\s, ?\t, ?\r, ?\n], into: <<>>, do: <<c>>
  end

  defp decode_quoted_printable(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp decode_quoted_printable(<<"=\r\n", rest::binary>>, acc),
    do: decode_quoted_printable(rest, acc)

  defp decode_quoted_printable(<<"=\n", rest::binary>>, acc),
    do: decode_quoted_printable(rest, acc)

  defp decode_quoted_printable(<<"=", a, b, rest::binary>>, acc) do
    case Integer.parse(<<a, b>>, 16) do
      {n, ""} -> decode_quoted_printable(rest, [<<n>> | acc])
      _ -> decode_quoted_printable(<<a, b, rest::binary>>, [<<?=>> | acc])
    end
  end

  defp decode_quoted_printable(<<c, rest::binary>>, acc),
    do: decode_quoted_printable(rest, [<<c>> | acc])
end
