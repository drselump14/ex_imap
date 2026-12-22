defmodule ExImap.Server.FetchParser do
  @moduledoc false
  # Parses the data items of a FETCH command.

  import ExImap.Server.Args

  alias ExImap.Error

  alias ExImap.Server.{
    FetchItemBinarySection,
    FetchItemBinarySectionSize,
    FetchItemBodySection,
    FetchItemBodyStructure,
    FetchOptions,
    Wire
  }

  @doc """
  Returns the options for the session, and the options for the response writer
  (which form of BODYSTRUCTURE to send, and the obsolete RFC822 item names).
  """
  @spec parse([term()]) ::
          {:ok, FetchOptions.t(), map()} | {:error, Error.t() | String.t()}
  def parse([]), do: {:error, "expected FETCH data item"}

  def parse([list | rest]) when is_list(list) and rest == [] do
    if list == [] do
      {:error, "expected FETCH data item"}
    else
      parse_fetch_item_list(list, %FetchOptions{}, %{
        extended: false,
        non_extended: false,
        obsolete: %{}
      })
    end
  end

  def parse([list | _rest]) when is_list(list) do
    _ = list
    {:error, "unexpected arguments after FETCH data item list"}
  end

  def parse([token | rest]) do
    case token_string(token) do
      nil ->
        {:error, "expected FETCH data item"}

      name ->
        if rest == [] do
          case String.upcase(name) do
            "ALL" ->
              options = %FetchOptions{
                flags: true,
                internal_date: true,
                rfc822_size: true,
                envelope: true
              }

              {:ok, options, %{extended: false, non_extended: false, obsolete: %{}}}

            "FAST" ->
              options = %FetchOptions{flags: true, internal_date: true, rfc822_size: true}
              {:ok, options, %{extended: false, non_extended: false, obsolete: %{}}}

            "FULL" ->
              options = %FetchOptions{
                flags: true,
                internal_date: true,
                rfc822_size: true,
                envelope: true,
                body_structure: %FetchItemBodyStructure{extended: false, non_extended: true}
              }

              {:ok, options, %{extended: false, non_extended: true, obsolete: %{}}}

            _ ->
              parse_single_fetch_item(name, %FetchOptions{}, %{
                extended: false,
                non_extended: false
              })
          end
        else
          {:error, "unexpected arguments after FETCH data item"}
        end
    end
  end

  defp parse_fetch_item_list([], options, writer_options) do
    {:ok, options, Map.put(writer_options, :obsolete, options.obsolete)}
  end

  defp parse_fetch_item_list([token | rest], options, writer_options) do
    case token_string(token) do
      nil ->
        {:error, "expected FETCH data item"}

      name ->
        if String.upcase(name) in ["ALL", "FAST", "FULL"] do
          {:error,
           %Error{type: :bad, code: :clientbug, text: "FETCH macros are not allowed in a list"}}
        else
          case parse_single_fetch_item(name, options, writer_options) do
            {:ok, options, writer_options} ->
              parse_fetch_item_list(rest, options, writer_options)

            {:error, _} = error ->
              error
          end
        end
    end
  end

  defp parse_single_fetch_item(raw_name, options, writer_options) do
    upper = String.upcase(raw_name)

    cond do
      upper == "BODYSTRUCTURE" ->
        options = set_body_structure(options, true)
        {:ok, options, %{writer_options | extended: true}}

      upper == "ENVELOPE" ->
        {:ok, %{options | envelope: true}, writer_options}

      upper == "FLAGS" ->
        {:ok, %{options | flags: true}, writer_options}

      upper == "INTERNALDATE" ->
        {:ok, %{options | internal_date: true}, writer_options}

      upper == "RFC822.SIZE" ->
        {:ok, %{options | rfc822_size: true}, writer_options}

      upper == "UID" ->
        {:ok, %{options | uid: true}, writer_options}

      upper == "RFC822" ->
        section = %FetchItemBodySection{
          part: [],
          specifier: :none,
          peek: false,
          obsolete: "RFC822"
        }

        add_body_section(options, writer_options, section)

      upper == "RFC822.PEEK" ->
        section = %FetchItemBodySection{
          part: [],
          specifier: :none,
          peek: true,
          obsolete: "RFC822.PEEK"
        }

        add_body_section(options, writer_options, section)

      upper == "RFC822.HEADER" ->
        section = %FetchItemBodySection{
          part: [],
          specifier: :header,
          peek: true,
          obsolete: "RFC822.HEADER"
        }

        add_body_section(options, writer_options, section)

      upper == "RFC822.TEXT" ->
        section = %FetchItemBodySection{
          part: [],
          specifier: :text,
          peek: false,
          obsolete: "RFC822.TEXT"
        }

        add_body_section(options, writer_options, section)

      String.starts_with?(upper, "BINARY.SIZE[") ->
        parse_binary_section_size(raw_name, upper, options, writer_options)

      String.starts_with?(upper, "BINARY[") ->
        parse_binary_section(raw_name, upper, options, writer_options, false)

      String.starts_with?(upper, "BINARY.PEEK[") ->
        parse_binary_section(raw_name, upper, options, writer_options, true)

      upper == "BODY" ->
        options = set_body_structure(options, false)
        {:ok, options, %{writer_options | non_extended: true}}

      String.starts_with?(upper, "BODY.PEEK[") ->
        parse_body_section(raw_name, upper, options, writer_options, true)

      String.starts_with?(upper, "BODY[") ->
        parse_body_section(raw_name, upper, options, writer_options, false)

      true ->
        {:error, %Error{type: :bad, code: :clientbug, text: "Unknown FETCH data item"}}
    end
  end

  defp set_body_structure(options, extended) do
    if options.body_structure == nil or extended do
      %{
        options
        | body_structure: %FetchItemBodyStructure{extended: extended, non_extended: not extended}
      }
    else
      options
    end
  end

  defp add_body_section(options, writer_options, section) do
    key = Wire.body_section_key(section)

    obsolete =
      if section.obsolete == nil do
        options.obsolete
      else
        Map.put(options.obsolete, key, section.obsolete)
      end

    options = %{options | body_section: options.body_section ++ [section], obsolete: obsolete}
    writer_options = Map.put(writer_options, :obsolete, obsolete)
    {:ok, options, writer_options}
  end

  defp parse_binary_section_size(_raw_name, upper, options, writer_options) do
    with {:ok, part} <- parse_bracket_part(upper, "BINARY.SIZE[") do
      section = %FetchItemBinarySectionSize{part: part}
      options = %{options | binary_section_size: options.binary_section_size ++ [section]}
      {:ok, options, writer_options}
    end
  end

  defp parse_binary_section(_raw_name, upper, options, writer_options, peek) do
    prefix = if peek, do: "BINARY.PEEK[", else: "BINARY["

    case parse_bracket_part_with_partial(upper, prefix) do
      {:ok, part, partial} ->
        section = %FetchItemBinarySection{part: part, partial: partial, peek: peek}
        options = %{options | binary_section: options.binary_section ++ [section]}
        {:ok, options, writer_options}

      {:error, _} = error ->
        error
    end
  end

  defp parse_body_section(raw_name, upper, options, writer_options, peek) do
    prefix = if peek, do: "BODY.PEEK[", else: "BODY["

    case parse_bracket_content(raw_name, upper, prefix) do
      {:ok, content, after_rest} ->
        with {:ok, section} <- parse_body_section_content(content),
             {:ok, partial} <- parse_section_partial(after_rest) do
          section = %{section | peek: peek, partial: partial}
          add_body_section(options, writer_options, section)
        end

      {:error, _} = error ->
        error
    end
  end

  defp parse_bracket_part(upper, prefix) do
    with {:ok, part, nil} <- parse_bracket_part_with_partial(upper, prefix) do
      {:ok, part}
    else
      {:ok, _part, _partial} -> {:error, syntax("unexpected data after section")}
      error -> error
    end
  end

  defp parse_bracket_part_with_partial(upper, prefix) do
    with {:ok, content, after_rest} <- parse_bracket_content(upper, upper, prefix),
         {:ok, part, ""} <- parse_part_path(content),
         {:ok, partial} <- parse_section_partial(after_rest) do
      {:ok, part, partial}
    else
      {:ok, _part, _rest} -> {:error, syntax("invalid section part")}
      error -> error
    end
  end

  defp parse_bracket_content(raw, upper, prefix) do
    if String.starts_with?(upper, prefix) do
      rest = binary_part(raw, byte_size(prefix), byte_size(raw) - byte_size(prefix))

      case find_closing_bracket(rest, false, 0) do
        nil ->
          {:error, syntax("expected closing bracket")}

        index ->
          content = binary_part(rest, 0, index)
          after_rest = binary_part(rest, index + 1, byte_size(rest) - index - 1)
          {:ok, content, after_rest}
      end
    else
      {:error, syntax("invalid body section")}
    end
  end

  # Finds the closing ']' of a BODY[...] item, accounting for a header field
  # list in parentheses (which itself contains no brackets, but may contain
  # quoted strings with brackets).
  defp find_closing_bracket(bin, _quoted, index) when index >= byte_size(bin), do: nil

  defp find_closing_bracket(bin, quoted, index) do
    case :binary.at(bin, index) do
      ?" ->
        find_closing_bracket(bin, not quoted, index + 1)

      ?\\ when quoted ->
        find_closing_bracket(bin, quoted, index + 2)

      ?] when not quoted ->
        index

      _ ->
        find_closing_bracket(bin, quoted, index + 1)
    end
  end

  defp parse_part_path(content) do
    parse_part_path_loop(content, [])
  end

  defp parse_part_path_loop(<<>>, acc), do: {:ok, Enum.reverse(acc), ""}
  defp parse_part_path_loop(bin, acc), do: parse_part_number(bin, acc)

  defp parse_part_number(bin, acc) do
    case take_digits(bin) do
      {"", _rest} ->
        {:ok, Enum.reverse(acc), bin}

      {digits, rest} ->
        number = String.to_integer(digits)
        acc = [number | acc]

        case rest do
          <<".", rest2::binary>> -> parse_part_number(rest2, acc)
          _ -> {:ok, Enum.reverse(acc), rest}
        end
    end
  end

  defp parse_section_partial(<<>>), do: {:ok, nil}

  defp parse_section_partial(rest) do
    case Regex.run(~r/^<(\d+)\.(\d+)>(.*)$/, rest) do
      [_, offset, size, tail] ->
        if tail == "" do
          {:ok, {String.to_integer(offset), String.to_integer(size)}}
        else
          {:error, syntax("unexpected data after partial")}
        end

      _ ->
        {:error, syntax("invalid partial range")}
    end
  end

  defp parse_body_section_content(content) do
    {part, rest} = parse_section_part(content)
    rest_upper = String.upcase(rest)

    cond do
      rest_upper == "" ->
        {:ok, %FetchItemBodySection{part: part, specifier: :none}}

      rest_upper == "HEADER" ->
        {:ok, %FetchItemBodySection{part: part, specifier: :header}}

      rest_upper == "TEXT" ->
        {:ok, %FetchItemBodySection{part: part, specifier: :text}}

      rest_upper == "MIME" ->
        {:ok, %FetchItemBodySection{part: part, specifier: :mime}}

      String.starts_with?(rest_upper, "HEADER.FIELDS.NOT") ->
        with {:ok, fields} <- parse_header_fields_list(rest, "HEADER.FIELDS.NOT") do
          {:ok, %FetchItemBodySection{part: part, specifier: :header, header_fields_not: fields}}
        end

      String.starts_with?(rest_upper, "HEADER.FIELDS") ->
        with {:ok, fields} <- parse_header_fields_list(rest, "HEADER.FIELDS") do
          {:ok, %FetchItemBodySection{part: part, specifier: :header, header_fields: fields}}
        end

      true ->
        {:error, %Error{type: :bad, code: :clientbug, text: "unknown body section specifier"}}
    end
  end

  defp parse_section_part(content) do
    case parse_part_numbers_until_specifier(content, []) do
      {part, rest} -> {Enum.reverse(part), rest}
    end
  end

  defp parse_part_numbers_until_specifier(bin, acc) do
    case take_digits(bin) do
      {"", _rest} ->
        {acc, bin}

      {digits, rest} ->
        acc = [String.to_integer(digits) | acc]

        case rest do
          <<".", rest2::binary>> -> parse_part_numbers_until_specifier(rest2, acc)
          _ -> {acc, rest}
        end
    end
  end

  defp take_digits(bin), do: take_digits(bin, [])

  defp take_digits(<<char, rest::binary>>, acc) when char in ?0..?9,
    do: take_digits(rest, [char | acc])

  defp take_digits(bin, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}

  defp parse_header_fields_list(rest, keyword) do
    offset = byte_size(keyword)
    tail = binary_part(rest, offset, byte_size(rest) - offset)
    tail = String.trim_leading(tail)

    case tail do
      <<"(", rest2::binary>> ->
        case String.split(rest2, ")", parts: 2) do
          [inside, after_close] ->
            if String.trim(after_close) == "" do
              parse_header_field_tokens(inside)
            else
              {:error, syntax("unexpected data in HEADER.FIELDS")}
            end

          _ ->
            {:error, syntax("expected closing parenthesis in HEADER.FIELDS")}
        end

      _ ->
        {:error, syntax("expected header field list")}
    end
  end

  defp parse_header_field_tokens(inside) do
    tokens = split_header_tokens(inside, [])

    if tokens == [] do
      {:ok, []}
    else
      {:ok, tokens}
    end
  end

  defp split_header_tokens(bin, acc) do
    bin = skip_ws(bin)

    case bin do
      <<>> ->
        Enum.reverse(acc)

      <<"\"", rest::binary>> ->
        {value, rest} = take_quoted(rest, [])
        split_header_tokens(rest, [value | acc])

      _ ->
        {value, rest} = take_until_ws(bin, [])
        split_header_tokens(rest, [value | acc])
    end
  end

  defp skip_ws(<<" ", rest::binary>>), do: skip_ws(rest)
  defp skip_ws(<<"\t", rest::binary>>), do: skip_ws(rest)
  defp skip_ws(bin), do: bin

  defp take_until_ws(<<>>, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), <<>>}

  defp take_until_ws(<<char, _::binary>> = bin, acc) when char in [?\s, ?\t],
    do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}

  defp take_until_ws(<<char, rest::binary>>, acc), do: take_until_ws(rest, [char | acc])

  defp take_quoted(<<>>, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), <<>>}

  defp take_quoted(<<?\\, char, rest::binary>>, acc), do: take_quoted(rest, [char | acc])

  defp take_quoted(<<"\"", rest::binary>>, acc),
    do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp take_quoted(<<char, rest::binary>>, acc), do: take_quoted(rest, [char | acc])
end
