defmodule ExImap.UTF7 do
  @moduledoc """
  Modified UTF-7 encoding for IMAP mailbox names (RFC 3501 section 5.1.3).

  Ported from go-imap's `internal/utf7` package.
  """

  import Bitwise

  @min 0x20
  @max 0x7E

  @doc """
  Encodes a UTF-8 string into modified UTF-7.

  Invalid UTF-8 bytes are replaced with U+FFFD, like go-imap does.
  """
  @spec encode(binary) :: binary
  def encode(src) when is_binary(src), do: do_encode(src, [])

  defp do_encode(<<>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))

  defp do_encode(<<?&, rest::binary>>, acc), do: do_encode(rest, ["&-" | acc])

  defp do_encode(<<ch, rest::binary>>, acc) when ch >= @min and ch <= @max,
    do: do_encode(rest, [ch | acc])

  defp do_encode(src, acc) do
    {run, rest} = split_run(src, 0)
    do_encode(rest, [encode_run(run) | acc])
  end

  defp split_run(src, n) do
    case src do
      <<_::binary-size(n), ch, _::binary>> when ch < @min or ch > @max -> split_run(src, n + 1)
      _ -> {binary_part(src, 0, n), binary_part(src, n, byte_size(src) - n)}
    end
  end

  defp encode_run(run) do
    utf16 = to_utf16(run, [])
    b64 = utf16 |> Base.encode64(padding: false) |> String.replace("/", ",")
    ["&", b64, "-"]
  end

  defp to_utf16(<<>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))

  defp to_utf16(<<cp::utf8, rest::binary>>, acc) do
    to_utf16(rest, [utf16_unit(cp) | acc])
  end

  defp to_utf16(<<_, rest::binary>>, acc), do: to_utf16(rest, [<<0xFFFD::16>> | acc])

  defp utf16_unit(cp) when cp >= 0x10000 do
    v = cp - 0x10000
    <<0xD800 + (v >>> 10)::16, 0xDC00 + (v &&& 0x3FF)::16>>
  end

  defp utf16_unit(cp), do: <<cp::16>>

  @doc """
  Decodes a modified UTF-7 string into UTF-8.

  Returns `{:ok, string}` or `{:error, :invalid_utf7}`. Raw UTF-8 (as sent by
  IMAP4rev2 / UTF8=ACCEPT servers) is passed through untouched.
  """
  @spec decode(binary) :: {:ok, binary} | {:error, :invalid_utf7}
  def decode(src) when is_binary(src) do
    if String.valid?(src) do
      do_decode(src, true, [])
    else
      {:error, :invalid_utf7}
    end
  end

  @doc "Like `decode/1` but raises on invalid input."
  @spec decode!(binary) :: binary
  def decode!(src) do
    case decode(src) do
      {:ok, s} -> s
      {:error, _} -> raise ArgumentError, "invalid modified UTF-7: #{inspect(src)}"
    end
  end

  defp do_decode(<<>>, _ascii, acc), do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

  defp do_decode(<<ch, _::binary>>, _ascii, _acc) when ch < @min or ch == 0x7F,
    do: {:error, :invalid_utf7}

  defp do_decode(<<?&, rest::binary>>, ascii, acc) do
    case :binary.match(rest, "-") do
      :nomatch ->
        {:error, :invalid_utf7}

      {0, 1} ->
        do_decode(binary_part(rest, 1, byte_size(rest) - 1), true, [?& | acc])

      {i, 1} ->
        b64 = binary_part(rest, 0, i)
        tail = binary_part(rest, i + 1, byte_size(rest) - i - 1)

        with true <- ascii,
             {:ok, decoded} <- decode_run(b64) do
          do_decode(tail, false, [decoded | acc])
        else
          _ -> {:error, :invalid_utf7}
        end
    end
  end

  defp do_decode(<<ch, rest::binary>>, _ascii, acc), do: do_decode(rest, true, [ch | acc])

  defp decode_run(b64) do
    if b64 =~ ~r/\A[A-Za-z0-9+,]+\z/ do
      std = String.replace(b64, ",", "/")
      pad = rem(4 - rem(byte_size(std), 4), 4)

      with true <- pad != 3,
           {:ok, bin} <- decode64_lenient(std <> String.duplicate("=", pad)),
           true <- rem(byte_size(bin), 2) == 0 do
        from_utf16(bin, [])
      else
        _ -> :error
      end
    else
      :error
    end
  end

  # Go's base64 decoder ignores non-zero trailing bits; Elixir's is strict, so
  # clear them before decoding.
  defp decode64_lenient(s) do
    case Base.decode64(s) do
      {:ok, bin} ->
        {:ok, bin}

      :error ->
        # Retry with the last data char's low bits cleared.
        stripped = String.trim_trailing(s, "=")
        pad = byte_size(s) - byte_size(stripped)
        <<head::binary-size(byte_size(stripped) - 1), last>> = stripped
        alphabet = ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        idx = Enum.find_index(alphabet, &(&1 == last))
        mask = if pad == 2, do: 0b110000, else: 0b111100
        fixed = Enum.at(alphabet, idx &&& mask)
        Base.decode64(head <> <<fixed>> <> String.duplicate("=", pad))
    end
  end

  defp from_utf16(<<>>, acc), do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

  defp from_utf16(<<hi::16, lo::16, rest::binary>>, acc)
       when hi in 0xD800..0xDBFF and lo in 0xDC00..0xDFFF do
    cp = 0x10000 + ((hi - 0xD800) <<< 10) + (lo - 0xDC00)
    from_utf16(rest, [<<cp::utf8>> | acc])
  end

  defp from_utf16(<<u::16, _::binary>>, _acc) when u in 0xD800..0xDFFF, do: :error
  defp from_utf16(<<u::16, _::binary>>, _acc) when u >= @min and u <= @max, do: :error
  defp from_utf16(<<u::16, rest::binary>>, acc), do: from_utf16(rest, [<<u::utf8>> | acc])

  @doc """
  Escapes `&` as `&-` without encoding non-ASCII characters. Used when the
  server accepts UTF-8 mailbox names (IMAP4rev2 / UTF8=ACCEPT).
  """
  @spec escape(binary) :: binary
  def escape(src), do: String.replace(src, "&", "&-")
end
