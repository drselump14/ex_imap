defmodule ExImap.Encoder do
  @moduledoc """
  Pure helpers for encoding client command arguments.

  Commands are built as lists of *parts*: iodata, or `{:literal, binary}` for
  string literals. `segments/1` flattens parts into alternating binaries and
  literals; the client decides at write time whether a literal is sent as
  synchronising (`{n}` + wait for `+`) or non-synchronising (`{n+}`, when the
  server has LITERAL+ or, for literals up to 4096 bytes, LITERAL-).

  `utf8?` means the server accepts UTF-8 in quoted strings (IMAP4rev2 or
  `ENABLE UTF8=ACCEPT`), mirroring go-imap's `QuotedUTF8`.
  """

  alias ExImap.{NumSet, UTF7}

  @type part :: iodata | {:literal, binary}

  @doc """
  Flattens parts into a list of binaries and `{:literal, binary}` tuples,
  merging adjacent iodata.
  """
  @spec segments([part]) :: [binary | {:literal, binary}]
  def segments(parts), do: do_segments(flatten(parts, []), [], [])

  defp flatten([], acc), do: acc
  defp flatten([h | t], acc), do: flatten(h, flatten(t, acc))
  defp flatten(other, acc), do: [other | acc]

  defp do_segments([], cur, acc), do: Enum.reverse(push(cur, acc))

  defp do_segments([{:literal, _} = l | rest], cur, acc),
    do: do_segments(rest, [], [l | push(cur, acc)])

  defp do_segments([p | rest], cur, acc), do: do_segments(rest, [cur | [p]], acc)

  defp push([], acc), do: acc

  defp push(cur, acc) do
    case IO.iodata_to_binary(cur) do
      "" -> acc
      b -> [b | acc]
    end
  end

  @doc "True if `s` can be sent as an IMAP atom."
  @spec atom?(binary) :: boolean
  def atom?(""), do: false
  def atom?(s), do: s =~ ~r/\A[^\x00-\x20\x7f-\xff(){%*"\\\]]+\z/

  @doc "True if `s` can be sent as a quoted string."
  @spec quotable?(binary, boolean) :: boolean
  def quotable?(s, utf8?) do
    byte_size(s) <= 4096 and not String.contains?(s, ["\0", "\r", "\n"]) and
      (utf8? or ascii?(s))
  end

  @doc false
  def ascii?(s), do: not (s =~ ~r/[\x80-\xff]/)

  @doc "Quotes a string (escaping `\"` and `\\`)."
  @spec quoted(binary) :: binary
  def quoted(s), do: "\"" <> String.replace(s, ["\\", "\""], &("\\" <> &1)) <> "\""

  @doc "A string: quoted when possible, otherwise a literal."
  @spec string(binary, boolean) :: part
  def string(s, utf8?), do: if(quotable?(s, utf8?), do: quoted(s), else: {:literal, s})

  @doc "An astring: atom when possible, otherwise `string/2`."
  @spec astring(binary, boolean) :: part
  def astring(s, utf8?), do: if(atom?(s), do: s, else: string(s, utf8?))

  @doc """
  Encodes a mailbox name. `INBOX` is case-insensitive; other names are
  modified UTF-7 encoded (or just `&`-escaped when the server accepts UTF-8).
  """
  @spec mailbox(binary, boolean) :: part
  def mailbox(name, utf8?) do
    if String.upcase(name) == "INBOX" do
      "INBOX"
    else
      encoded = if utf8?, do: UTF7.escape(name), else: UTF7.encode(name)
      string(encoded, utf8?)
    end
  end

  @doc "Encodes a list of flags, validating each."
  @spec flag_list([binary]) :: iodata
  def flag_list(flags), do: ["(", flags |> Enum.map(&flag/1) |> Enum.intersperse(" "), ")"]

  @doc false
  def flag(f) when is_binary(f) do
    valid =
      f == "\\*" or
        case f do
          "\\" <> rest -> atom?(rest)
          _ -> atom?(f)
        end

    if valid, do: f, else: raise(ArgumentError, "invalid flag #{inspect(f)}")
  end

  @doc "Encodes a number set (raises on an empty set). `:searchres` becomes `$`."
  @spec num_set(term) :: binary
  def num_set(:searchres), do: "$"

  def num_set(set) do
    s = set |> NumSet.new() |> NumSet.to_string()
    if s == "", do: raise(ArgumentError, "cannot encode an empty sequence set"), else: s
  end

  @doc "Space-joins parts."
  @spec join([part | [part]]) :: [part]
  def join(parts), do: Enum.intersperse(parts, " ")
end
