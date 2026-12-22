defmodule ExImap.Server.Decoder do
  @moduledoc """
  Tokenizer and argument parsers for client-to-server IMAP commands.

  The tokenizer mirrors the tolerance of go-imap's server-side decoder: atoms
  may contain a bracketed section (`BODY[HEADER.FIELDS (FROM)]`), lists may
  be preceded by optional spaces, and literals are read inline. Incremental
  callers get `{:more}` or `{:literal_needed, size, sync?, index, missing}`.
  """

  alias ExImap.NumSet
  alias ExImap.Server.Wire

  @type token :: binary() | {:str, binary()} | nil | [token()]

  @specials [?\s, ?(, ?), ?", ?{, ?\r, ?\n]

  @doc """
  Parses one complete command from `buffer`.

  Returns `{:ok, tokens, rest}`, `{:more}`, `{:literal_needed, size, sync?, index, missing}`
  or `{:error, message}`.

  `missing` is the number of literal bytes that are not in the buffer yet.
  Literals after the first `accepted` ones are reported as `:literal_needed`
  even when their data is already in the buffer, so that the caller can check
  their size. By default all literals are accepted.
  """
  @spec parse_command(binary(), non_neg_integer() | :infinity) ::
          {:ok, [token()], binary()}
          | {:more}
          | {:literal_needed, non_neg_integer(), boolean(), pos_integer(), non_neg_integer()}
          | {:error, binary()}
  def parse_command(buffer, accepted \\ :infinity) when is_binary(buffer) do
    try do
      {tokens, rest, _lits} = read_tokens(buffer, [], {0, accepted})
      {:ok, tokens, rest}
    catch
      :need_more -> {:more}
      {:need_literal, size, sync, index, missing} -> {:literal_needed, size, sync, index, missing}
      {:syntax, message} -> {:error, message}
    end
  end

  defp read_tokens(bin, acc, lits) do
    bin = skip_spaces(bin)

    case bin do
      <<>> ->
        throw(:need_more)

      <<"\r\n", rest::binary>> ->
        {Enum.reverse(acc), rest, lits}

      <<"\n", rest::binary>> ->
        {Enum.reverse(acc), rest, lits}

      <<"\r">> ->
        throw(:need_more)

      <<")", _::binary>> ->
        throw({:syntax, "unexpected closing parenthesis"})

      _ ->
        {value, rest, lits} = read_value(bin, lits)
        read_tokens(rest, [value | acc], lits)
    end
  end

  defp read_list(bin, acc, lits) do
    bin = skip_spaces(bin)

    case bin do
      <<>> ->
        throw(:need_more)

      <<")", rest::binary>> ->
        {Enum.reverse(acc), rest, lits}

      <<"\r", _::binary>> ->
        throw({:syntax, "expected closing parenthesis"})

      <<"\n", _::binary>> ->
        throw({:syntax, "expected closing parenthesis"})

      _ ->
        {value, rest, lits} = read_value(bin, lits)
        read_list(rest, [value | acc], lits)
    end
  end

  defp skip_spaces(<<" ", rest::binary>>), do: skip_spaces(rest)
  defp skip_spaces(bin), do: bin

  defp read_value(<<"(", rest::binary>>, lits), do: read_list(rest, [], lits)
  defp read_value(<<"\"", rest::binary>>, lits), do: read_quoted(rest, [], lits)
  defp read_value(<<"~{", rest::binary>>, lits), do: read_literal(rest, lits)
  defp read_value(<<"{", rest::binary>>, lits), do: read_literal(rest, lits)

  defp read_value(<<"~", _::binary>>, _lits), do: throw({:syntax, "unexpected character"})

  defp read_value(bin, lits) do
    case scan_atom(bin, 0) do
      {0, _} -> throw({:syntax, "unexpected character"})
      {len, rest} -> atom_to_value(binary_part(bin, 0, len), rest, lits)
    end
  end

  defp atom_to_value(atom, rest, lits) do
    value = if String.upcase(atom) == "NIL", do: nil, else: atom
    {value, rest, lits}
  end

  defp read_quoted(bin, acc, lits) do
    case bin do
      <<>> ->
        throw(:need_more)

      <<"\"", rest::binary>> ->
        value = IO.iodata_to_binary(Enum.reverse(acc))
        {{:str, value}, rest, lits}

      <<"\\", c, rest::binary>> ->
        read_quoted(rest, [<<c>> | acc], lits)

      <<"\\">> ->
        throw(:need_more)

      <<"\r", _::binary>> ->
        throw({:syntax, "unexpected CR in quoted string"})

      <<"\n", _::binary>> ->
        throw({:syntax, "unexpected LF in quoted string"})

      <<c, rest::binary>> ->
        read_quoted(rest, [<<c>> | acc], lits)
    end
  end

  defp read_literal(bin, lits) do
    {size_str, rest} = take_digits(bin, [])

    if size_str == "" do
      case rest do
        <<>> -> throw(:need_more)
        _ -> throw({:syntax, "expected literal size"})
      end
    end

    size = String.to_integer(size_str)

    {non_sync, rest} =
      case rest do
        <<"+}", rest2::binary>> -> {true, rest2}
        <<"}", rest2::binary>> -> {false, rest2}
        <<>> -> throw(:need_more)
        <<"}", _::binary>> -> {false, <<>>}
        _ -> throw({:syntax, "expected closing brace in literal"})
      end

    case rest do
      <<>> ->
        throw(:need_more)

      <<"\r\n", data::binary>> ->
        take_literal(data, size, non_sync, lits)

      <<"\n", data::binary>> ->
        take_literal(data, size, non_sync, lits)

      <<"\r">> ->
        throw(:need_more)

      _ ->
        throw({:syntax, "expected CRLF after literal size"})
    end
  end

  defp take_literal(data, size, non_sync, {count, accepted}) do
    # Any integer sorts before the atom :infinity.
    if byte_size(data) < size or count + 1 > accepted do
      throw({:need_literal, size, not non_sync, count + 1, max(size - byte_size(data), 0)})
    end

    literal = binary_part(data, 0, size)
    rest = binary_part(data, size, byte_size(data) - size)
    {{:str, literal}, rest, {count + 1, accepted}}
  end

  defp take_digits(<<c, rest::binary>>, acc) when c in ?0..?9,
    do: take_digits(rest, [c | acc])

  defp take_digits(bin, acc), do: {acc |> Enum.reverse() |> List.to_string(), bin}

  defp scan_atom(bin, i) do
    size = byte_size(bin)

    if i >= size do
      throw(:need_more)
    end

    c = :binary.at(bin, i)

    cond do
      c in @specials ->
        {i, binary_part(bin, i, size - i)}

      c == ?[ ->
        case :binary.match(bin, ["]", "\n"], scope: {i + 1, size - i - 1}) do
          :nomatch ->
            throw(:need_more)

          {j, 1} ->
            if :binary.at(bin, j) == ?], do: scan_atom(bin, j + 1), else: scan_atom(bin, i + 1)
        end

      true ->
        scan_atom(bin, i + 1)
    end
  end

  # ---------------------------------------------------------------------------
  # Argument helpers

  @doc "Extracts a string value (quoted, literal or atom)."
  @spec string([token()]) :: {:ok, binary(), [token()]} | {:error, binary()}
  def string([{:str, value} | rest]), do: {:ok, value, rest}
  def string([value | rest]) when is_binary(value), do: {:ok, value, rest}
  def string([nil | rest]), do: {:ok, "", rest}
  def string([]), do: {:error, "expected string"}
  def string(_), do: {:error, "expected string"}

  @doc "Extracts an astring (same as `string/1` for our tokenizer)."
  @spec astring([token()]) :: {:ok, binary(), [token()]} | {:error, binary()}
  def astring(tokens), do: string(tokens)

  @doc "Extracts an nstring: `{:ok, nil}` for NIL."
  @spec nstring([token()]) :: {:ok, binary() | nil, [token()]} | {:error, binary()}
  def nstring([nil | rest]), do: {:ok, nil, rest}
  def nstring(tokens), do: string(tokens)

  @doc "Extracts and decodes a mailbox name."
  @spec mailbox([token()], boolean()) :: {:ok, binary(), [token()]} | {:error, binary()}
  def mailbox(tokens, utf8?) do
    case string(tokens) do
      {:ok, value, rest} -> {:ok, Wire.decode_mailbox(value, utf8?), rest}
      error -> error
    end
  end

  @doc "Extracts an unsigned integer."
  @spec number([token()]) :: {:ok, non_neg_integer(), [token()]} | {:error, binary()}
  def number([{:str, value} | rest]), do: parse_number(value, rest)
  def number([value | rest]) when is_binary(value), do: parse_number(value, rest)
  def number(_), do: {:error, "expected number"}

  defp parse_number(value, rest) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> {:ok, n, rest}
      _ -> {:error, "expected number"}
    end
  end

  @doc "Extracts a sequence set. `$` (SEARCHRES) is returned as `:searchres`."
  @spec num_set([token()]) :: {:ok, NumSet.t() | :searchres, [token()]} | {:error, binary()}
  def num_set(["$" | rest]), do: {:ok, :searchres, rest}
  def num_set([{:str, value} | rest]), do: parse_set(value, rest)
  def num_set([value | rest]) when is_binary(value), do: parse_set(value, rest)
  def num_set(_), do: {:error, "expected sequence set"}

  defp parse_set(value, rest) do
    case NumSet.parse(value) do
      {:ok, set} -> {:ok, set, rest}
      {:error, _} -> {:error, "invalid sequence set"}
    end
  end

  @doc "Extracts a single flag."
  @spec flag([token()]) :: {:ok, binary(), [token()]} | {:error, binary()}
  def flag([{:str, value} | rest]), do: validate_flag(value, rest)
  def flag([value | rest]) when is_binary(value), do: validate_flag(value, rest)
  def flag(_), do: {:error, "expected flag"}

  defp validate_flag(value, rest) do
    cond do
      value == "\\*" ->
        {:ok, value, rest}

      String.starts_with?(value, "\\") ->
        name = binary_part(value, 1, byte_size(value) - 1)

        if name != "" and ExImap.Encoder.atom?(name),
          do: {:ok, value, rest},
          else: {:error, "invalid flag"}

      ExImap.Encoder.atom?(value) ->
        {:ok, value, rest}

      true ->
        {:error, "invalid flag"}
    end
  end

  @doc "Extracts a parenthesised flag list."
  @spec flag_list([token()]) :: {:ok, [binary()], [token()]} | {:error, binary()}
  def flag_list([list | rest]) when is_list(list), do: parse_flags(list, [], rest)
  def flag_list(_), do: {:error, "expected flag list"}

  defp parse_flags([], acc, rest), do: {:ok, Enum.reverse(acc), rest}

  defp parse_flags([token | tail], acc, rest) do
    case flag([token]) do
      {:ok, value, []} -> parse_flags(tail, [value | acc], rest)
      {:error, message} -> {:error, message}
    end
  end

  @doc "Extracts a parenthesised list token as-is."
  @spec list([token()]) :: {:ok, [token()], [token()]} | {:error, binary()}
  def list([list | rest]) when is_list(list), do: {:ok, list, rest}
  def list(_), do: {:error, "expected list"}

  @doc "Extracts an IMAP date (`1-Feb-1994`)."
  @spec date([token()]) :: {:ok, Date.t(), [token()]} | {:error, binary()}
  def date(tokens) do
    with {:ok, value, rest} <- string(tokens) do
      case parse_date(value) do
        {:ok, date} -> {:ok, date, rest}
        :error -> {:error, "expected date"}
      end
    end
  end

  @months %{
    "jan" => 1,
    "feb" => 2,
    "mar" => 3,
    "apr" => 4,
    "may" => 5,
    "jun" => 6,
    "jul" => 7,
    "aug" => 8,
    "sep" => 9,
    "oct" => 10,
    "nov" => 11,
    "dec" => 12
  }

  defp parse_date(value) do
    case Regex.run(~r/^\s*(\d{1,2})-([A-Za-z]{3})-(\d{4})\s*$/, value) do
      [_, day, month, year] ->
        with {:ok, month_num} <- Map.fetch(@months, String.downcase(month)),
             {:ok, date} <- Date.new(String.to_integer(year), month_num, String.to_integer(day)) do
          {:ok, date}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  @doc "Extracts an IMAP date-time (`17-Jul-1996 02:44:25 -0700`)."
  @spec date_time([token()]) :: {:ok, DateTime.t(), [token()]} | {:error, binary()}
  def date_time(tokens) do
    with {:ok, value, rest} <- string(tokens) do
      case ExImap.Dates.parse_date_time(value, :keep_offset) do
        nil -> {:error, "expected date-time"}
        dt -> {:ok, dt, rest}
      end
    end
  end

  @doc "Extracts a `NIL` or value list."
  @spec nil_or([token()], (list(token()) -> term())) :: term()
  def nil_or([nil | rest], _fun), do: {:ok, nil, rest}
end
