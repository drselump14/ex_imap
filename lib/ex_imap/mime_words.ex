defmodule ExImap.MimeWords do
  @moduledoc """
  Minimal RFC 2047 encoded-word support for ENVELOPE subjects and address
  display names (go-imap uses Go's `mime` package for the same job).

  Decoding supports the `B` and `Q` encodings for the UTF-8, US-ASCII, ISO-8859-1
  (Latin-1) and Windows-1252 charsets. Words in other charsets are left as-is. Whitespace
  between adjacent encoded words is dropped, as RFC 2047 requires.
  """

  # An encoded word is limited to 75 characters, including "=?utf-8?q?" and "?=".
  @max_content 63

  @word ~r/=\?([^?\s]+)\?([BbQq])\?([^?\s]*)\?=/

  @spec decode(String.t() | nil) :: String.t() | nil
  def decode(nil), do: nil

  def decode(s) when is_binary(s) do
    if String.contains?(s, "=?") do
      parts = Regex.split(@word, s, include_captures: true)
      parts |> Enum.map(&classify/1) |> join([]) |> IO.iodata_to_binary()
    else
      s
    end
  end

  @doc "Encodes text as UTF-8 `Q` words, unless it is printable ASCII."
  @spec encode(String.t()) :: String.t()
  def encode(s) do
    if s =~ ~r/\A[\t\x20-\x7e]*\z/ do
      s
    else
      s
      |> String.codepoints()
      |> Enum.map(&q_encode/1)
      |> Enum.chunk_while({[], 0}, &add_to_word/2, fn {word, _} -> {:cont, word, nil} end)
      |> Enum.map_join(" ", &"=?utf-8?q?#{Enum.reverse(&1)}?=")
    end
  end

  defp add_to_word(char, {word, size}) when size + byte_size(char) > @max_content,
    do: {:cont, word, {[char], byte_size(char)}}

  defp add_to_word(char, {word, size}), do: {:cont, {[char | word], size + byte_size(char)}}

  defp q_encode(" "), do: "_"
  defp q_encode(<<c>>) when c in ?!..?~ and c not in [?=, ??, ?_], do: <<c>>
  defp q_encode(char), do: for(<<b <- char>>, into: "", do: "=" <> Base.encode16(<<b>>))

  @doc "Converts text in a supported charset to UTF-8."
  @spec to_utf8(String.t(), binary) :: {:ok, String.t()} | :error
  def to_utf8(charset, raw), do: charset |> String.downcase() |> convert(raw)

  defp classify(part) do
    case Regex.run(@word, part) do
      [^part, charset, enc, text] ->
        case decode_word(String.downcase(charset), String.upcase(enc), text) do
          {:ok, decoded} -> {:word, decoded}
          :error -> {:text, part}
        end

      _ ->
        {:text, part}
    end
  end

  # Drop whitespace-only text between two decoded words.
  defp join([{:word, a}, {:text, ws}, {:word, _} = next | rest], acc) do
    if String.trim(ws) == "",
      do: join([next | rest], [a | acc]),
      else: join([{:text, ws}, next | rest], [a | acc])
  end

  defp join([{_, a} | rest], acc), do: join(rest, [a | acc])
  defp join([], acc), do: Enum.reverse(acc)

  defp decode_word(charset, enc, text) do
    charset = charset |> String.split("*") |> hd()

    with {:ok, raw} <- decode_bytes(enc, text) do
      convert(charset, raw)
    end
  end

  defp decode_bytes("B", text) do
    padded = text <> String.duplicate("=", rem(4 - rem(byte_size(text), 4), 4))
    Base.decode64(padded)
  end

  defp decode_bytes("Q", text) do
    {:ok, q_decode(String.replace(text, "_", " "), [])}
  end

  defp q_decode(<<?=, a, b, rest::binary>>, acc) do
    case Integer.parse(<<a, b>>, 16) do
      {n, ""} -> q_decode(rest, [n | acc])
      _ -> q_decode(<<a, b, rest::binary>>, [?= | acc])
    end
  end

  defp q_decode(<<c, rest::binary>>, acc), do: q_decode(rest, [c | acc])
  defp q_decode(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp convert(cs, raw) when cs in ["utf-8", "utf8", "us-ascii", "ascii"] do
    if String.valid?(raw), do: {:ok, raw}, else: :error
  end

  # Windows-1252 has printable characters where Latin-1 has control codes.
  @cp1252 Enum.zip(
            Enum.concat([[0x80], 0x82..0x8C, [0x8E], 0x91..0x9C, 0x9E..0x9F]),
            ~c"€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ"
          )
          |> Map.new()

  defp convert(cs, raw) when cs in ["windows-1252", "cp1252"],
    do: {:ok, for(<<c <- raw>>, into: "", do: <<Map.get(@cp1252, c, c)::utf8>>)}

  defp convert(cs, raw) when cs in ["iso-8859-1", "latin1", "iso8859-1"] do
    case :unicode.characters_to_binary(raw, :latin1, :utf8) do
      b when is_binary(b) -> {:ok, b}
      _ -> :error
    end
  end

  defp convert(_cs, _raw), do: :error
end
