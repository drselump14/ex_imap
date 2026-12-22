defmodule ExImap.Fetch do
  @moduledoc """
  FETCH item encoding and FETCH response decoding (pure functions).

  ## Fetch items

  The `items` list passed to `ExImap.Client.fetch/4` may contain:

    * `:uid`, `:flags`, `:internal_date`, `:rfc822_size`, `:envelope`,
      `:modseq` (CONDSTORE)
    * `:body_structure` (extensible `BODYSTRUCTURE`) or `:body` (`BODY`)
    * `{:body, section_opts}` - `BODY[...]` (sets `\\Seen`)
    * `{:body_peek, section_opts}` - `BODY.PEEK[...]`
    * `{:binary, opts}` / `{:binary_peek, opts}` - `BINARY[part]` (RFC 3516)
    * `{:binary_size, part}` - `BINARY.SIZE[part]`
    * a raw string, sent verbatim (e.g. `"X-GM-LABELS"`)

  `section_opts` is a keyword list:

    * `part:` - list of part numbers, e.g. `[1, 2]` (default `[]`)
    * `section:` - `nil` (whole part), `:header`, `:text`, `:mime`,
      `{:header_fields, ["From", "Subject"]}` or
      `{:header_fields_not, [...]}`
    * `partial:` - `{offset, count}`

  Results land in `ExImap.Message.body/1` keyed by `section_key/1`.
  """

  alias ExImap.{Address, Dates, Envelope, Message, MimeParams, MimeWords}
  alias ExImap.BodyStructure.{MultiPart, SinglePart}
  import ExImap.Parser, only: [str: 1, int!: 1]

  # ---------------------------------------------------------------------------
  # Encoding

  @doc "Encodes fetch items into the parenthesised wire form."
  @spec encode_items([term], boolean) :: iodata
  def encode_items(items, uid_cmd?) do
    items = if uid_cmd? and :uid not in items, do: [:uid | items], else: items
    ["(", items |> Enum.map(&encode_item/1) |> Enum.intersperse(" "), ")"]
  end

  defp encode_item(:uid), do: "UID"
  defp encode_item(:flags), do: "FLAGS"
  defp encode_item(:internal_date), do: "INTERNALDATE"
  defp encode_item(:rfc822_size), do: "RFC822.SIZE"
  defp encode_item(:envelope), do: "ENVELOPE"
  defp encode_item(:body_structure), do: "BODYSTRUCTURE"
  defp encode_item(:body), do: "BODY"
  defp encode_item(:modseq), do: "MODSEQ"
  defp encode_item({:body, opts}), do: ["BODY[", section_spec(opts), "]", partial(opts)]
  defp encode_item({:body_peek, opts}), do: ["BODY.PEEK[", section_spec(opts), "]", partial(opts)]
  defp encode_item({:binary, opts}), do: ["BINARY[", part(opts), "]", partial(opts)]
  defp encode_item({:binary_peek, opts}), do: ["BINARY.PEEK[", part(opts), "]", partial(opts)]
  defp encode_item({:binary_size, p}), do: ["BINARY.SIZE[", Enum.join(p, "."), "]"]
  defp encode_item(raw) when is_binary(raw), do: raw

  defp part(opts), do: opts |> Keyword.get(:part, []) |> Enum.join(".")

  defp partial(opts) do
    case Keyword.get(opts, :partial) do
      nil -> ""
      {off, count} -> "<#{off}.#{count}>"
    end
  end

  defp section_spec(opts) do
    p = part(opts)

    spec =
      case Keyword.get(opts, :section) do
        nil -> ""
        :header -> "HEADER"
        :text -> "TEXT"
        :mime -> "MIME"
        {:header_fields, f} -> ["HEADER.FIELDS (", Enum.join(f, " "), ")"]
        {:header_fields_not, f} -> ["HEADER.FIELDS.NOT (", Enum.join(f, " "), ")"]
      end

    cond do
      p == "" -> spec
      spec == "" -> p
      true -> [p, ".", spec]
    end
  end

  @doc """
  Canonical key for a body section, used for `ExImap.Message.body`.

  Accepts the same keyword options as `{:body, opts}` or a raw section string
  such as `"1.HEADER.FIELDS (subject)"`. Field names are upper-cased and the
  partial offset (if any) is appended as `"<offset>"`.

      iex> ExImap.Fetch.section_key([])
      ""
      iex> ExImap.Fetch.section_key(part: [1, 2], section: :text)
      "1.2.TEXT"
      iex> ExImap.Fetch.section_key(section: {:header_fields, ["From", "Subject"]}, partial: {0, 100})
      "HEADER.FIELDS (FROM SUBJECT)<0>"
  """
  @spec section_key(keyword | String.t()) :: String.t()
  def section_key(raw) when is_binary(raw), do: normalize_section(raw, nil)

  def section_key(opts) when is_list(opts) do
    origin =
      case Keyword.get(opts, :partial) do
        nil -> nil
        {off, _} -> Integer.to_string(off)
      end

    normalize_section(IO.iodata_to_binary(section_spec(opts)), origin)
  end

  defp normalize_section(inner, origin) do
    base =
      case :binary.split(inner, " ") do
        [spec] ->
          String.upcase(spec)

        [spec, fields] ->
          names =
            case ExImap.Parser.tokens(fields) do
              [l] when is_list(l) -> Enum.map(l, &String.upcase(str(&1)))
              _ -> [String.upcase(fields)]
            end

          String.upcase(spec) <> " (" <> Enum.join(names, " ") <> ")"
      end

    if origin, do: base <> "<" <> origin <> ">", else: base
  end

  # ---------------------------------------------------------------------------
  # Decoding

  @doc "Builds an `ExImap.Message` from a FETCH response's item list."
  @spec decode_message(pos_integer, list) :: Message.t()
  def decode_message(seq, items), do: decode_pairs(items, %Message{seq: seq})

  defp decode_pairs([], msg), do: msg

  defp decode_pairs([key, value | rest], msg) when is_binary(key) do
    decode_pairs(rest, decode_item(String.upcase(key), key, value, msg))
  end

  defp decode_pairs(other, _msg), do: ExImap.Parser.fail(:bad_fetch_items, other)

  defp decode_item("UID", _k, v, msg), do: %{msg | uid: int!(v)}

  defp decode_item("FLAGS", _k, v, msg) when is_list(v),
    do: %{msg | flags: ExImap.Parser.flags(v)}

  defp decode_item("INTERNALDATE", _k, v, msg),
    do: %{msg | internal_date: Dates.parse_date_time(str(v))}

  defp decode_item("RFC822.SIZE", _k, v, msg), do: %{msg | rfc822_size: int!(v)}
  defp decode_item("MODSEQ", _k, [v], msg), do: %{msg | modseq: int!(v)}
  defp decode_item("ENVELOPE", _k, v, msg), do: %{msg | envelope: decode_envelope(v)}

  defp decode_item(k, _k, v, msg) when k in ["BODYSTRUCTURE", "BODY"] and is_list(v),
    do: %{msg | body_structure: safe_body_structure(v)}

  defp decode_item("RFC822", _k, v, msg), do: put_body(msg, "", v)
  defp decode_item("RFC822.HEADER", _k, v, msg), do: put_body(msg, "HEADER", v)
  defp decode_item("RFC822.TEXT", _k, v, msg), do: put_body(msg, "TEXT", v)

  defp decode_item(<<"BODY[", _::binary>>, key, v, msg),
    do: put_body(msg, section_from_key(key), v)

  defp decode_item(<<"BINARY.SIZE[", _::binary>>, key, v, msg) do
    %{msg | binary_size: Map.put(msg.binary_size, section_from_key(key), int!(v))}
  end

  defp decode_item(<<"BINARY[", _::binary>>, key, v, msg) do
    %{msg | binary: Map.put(msg.binary, section_from_key(key), str(v))}
  end

  defp decode_item(k, _k, v, msg), do: %{msg | other: Map.put(msg.other, k, v)}

  defp put_body(msg, key, v), do: %{msg | body: Map.put(msg.body, key, str(v))}

  # "BODY[1.HEADER.FIELDS (A B)]<0>" -> "1.HEADER.FIELDS (A B)<0>"
  defp section_from_key(key) do
    [_, inner_and_rest] = :binary.split(key, "[")
    [inner, after_bracket] = :binary.split(inner_and_rest, "]")

    origin =
      case Regex.run(~r/^<(\d+)>/, after_bracket) do
        [_, o] -> o
        nil -> nil
      end

    normalize_section(inner, origin)
  end

  @doc false
  def decode_envelope([
        date,
        subject,
        from,
        sender,
        reply_to,
        to,
        cc,
        bcc,
        in_reply_to,
        message_id | _
      ]) do
    date_raw = str(date)

    %Envelope{
      date: Dates.parse_rfc5322(date_raw),
      date_raw: date_raw,
      subject: MimeWords.decode(str(subject)),
      from: addresses(from),
      sender: addresses(sender),
      reply_to: addresses(reply_to),
      to: addresses(to),
      cc: addresses(cc),
      bcc: addresses(bcc),
      in_reply_to: msg_id_list(str(in_reply_to)),
      message_id: msg_id(str(message_id))
    }
  end

  def decode_envelope(nil), do: nil
  def decode_envelope(other), do: ExImap.Parser.fail(:bad_envelope, other)

  defp addresses(nil), do: []

  defp addresses(l) when is_list(l) do
    # Group syntax markers (host NIL) are dropped, as go-imap does.
    for [name, _adl, mailbox, host] <- l, host != nil do
      %Address{name: MimeWords.decode(str(name)), mailbox: str(mailbox), host: str(host)}
    end
  end

  defp msg_id(nil), do: nil
  defp msg_id(s), do: s |> String.trim() |> String.trim_leading("<") |> String.trim_trailing(">")

  defp msg_id_list(nil), do: []

  defp msg_id_list(s) do
    case Regex.scan(~r/<([^>]*)>/, s) do
      [] -> s |> String.split() |> Enum.map(&msg_id/1)
      matches -> Enum.map(matches, fn [_, id] -> id end)
    end
  end

  defp safe_body_structure(v) do
    decode_body_structure(v)
  rescue
    _ -> {:error, v}
  catch
    {:parse_error, _} -> {:error, v}
  end

  @doc false
  def decode_body_structure([first | _] = l) when is_list(first) do
    {children, rest} = Enum.split_while(l, &is_list/1)
    [subtype | ext] = rest

    mp = %MultiPart{
      subtype: down(str(subtype)),
      children: Enum.map(children, &decode_body_structure/1),
      extended: ext != []
    }

    case ext do
      [params | ext2] ->
        {disp, lang, loc} = disp_lang_loc(ext2)
        %{mp | params: params(params), disposition: disp, language: lang, location: loc}

      [] ->
        mp
    end
  end

  def decode_body_structure([type, subtype, params, id, desc, enc, size | rest]) do
    part = %SinglePart{
      type: down(str(type)),
      subtype: down(str(subtype)),
      params: params(params),
      id: str(id),
      description: MimeWords.decode(str(desc)),
      encoding: str(enc),
      size: if(size, do: int!(size), else: 0)
    }

    {part, ext} =
      case {part.type, part.subtype, rest} do
        {"message", sub, [env, body, lines | ext]}
        when sub in ["rfc822", "global"] and is_list(body) ->
          {%{
             part
             | message_envelope: decode_envelope(env),
               message_body: decode_body_structure(body),
               lines: int!(lines)
           }, ext}

        {"text", _, [lines | ext]} ->
          {%{part | lines: int!(lines)}, ext}

        _ ->
          {part, rest}
      end

    case ext do
      [md5 | ext2] ->
        {disp, lang, loc} = disp_lang_loc(ext2)
        %{part | extended: true, md5: str(md5), disposition: disp, language: lang, location: loc}

      [] ->
        part
    end
  end

  def decode_body_structure(other), do: ExImap.Parser.fail(:bad_body_structure, other)

  defp disp_lang_loc(ext) do
    disp =
      case Enum.at(ext, 0) do
        [t, p] -> {down(str(t)), params(p)}
        _ -> nil
      end

    lang =
      case Enum.at(ext, 1) do
        nil -> nil
        l when is_list(l) -> Enum.map(l, &str/1)
        s -> [str(s)]
      end

    {disp, lang, ext |> Enum.at(2) |> str_or_nil()}
  end

  defp str_or_nil(v) when is_list(v), do: nil
  defp str_or_nil(v), do: str(v)

  defp params(nil), do: %{}

  defp params(l) when is_list(l) do
    l
    |> Enum.chunk_every(2)
    |> Enum.filter(&match?([_, _], &1))
    |> Enum.map(fn [k, v] -> {str(k), str_or_nil(v)} end)
    |> MimeParams.decode()
  end

  defp params(_), do: %{}

  defp down(nil), do: nil
  defp down(s), do: String.downcase(s)
end
