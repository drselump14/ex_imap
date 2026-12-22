defmodule ExImap.Parser do
  @moduledoc """
  Pure, incremental parser for server-to-client IMAP responses.

  Parsing happens in two stages, neither of which needs a socket:

    1. `frame/2` finds one complete response in a buffer of received bytes.
       A response is a line ending in CRLF, except that a line ending in a
       literal header (`{n}`, `{n+}` or `~{n}`) continues for `n` raw bytes
       and then up to the next CRLF. When the buffer holds only part of a
       response it returns `{:more, resume_pos}`; pass `resume_pos` back on
       the next call so large literals are scanned only once.

    2. `parse/1` turns one framed response into a term:

         * `{:continue, text}` - a `+` continuation request
         * `{:tagged, tag, :ok | :no | :bad, code, text}`
         * `{:untagged, data}` - see `parse/1` for the shapes of `data`

  The generic value tokenizer (`tokens/1`) yields:

    * atoms (and numbers) as plain binaries, e.g. `"FLAGS"`, `"\\\\Seen"`,
      `"42"`, `"BODY[HEADER.FIELDS (FROM)]<0>"`
    * quoted strings and literals as `{:str, binary}`
    * `NIL` as `nil`
    * parenthesised lists as Elixir lists
  """

  alias ExImap.{
    Fetch,
    GetACLData,
    ListData,
    MyRightsData,
    NamespaceData,
    NumSet,
    QuotaData,
    QuotaResourceData,
    SearchData,
    StatusData,
    ThreadData,
    UTF7
  }

  @type token :: binary | {:str, binary} | nil | [token]
  @type code :: atom | tuple | nil

  @status_types %{"OK" => :ok, "NO" => :no, "BAD" => :bad, "BYE" => :bye, "PREAUTH" => :preauth}

  # ---------------------------------------------------------------------------
  # Framing

  @doc """
  Extracts the first complete response from `buf`.

  Returns `{:ok, frame, rest}` or `{:more, resume_pos}`.
  """
  @spec frame(binary, non_neg_integer) :: {:ok, binary, binary} | {:more, non_neg_integer}
  def frame(buf, pos \\ 0)
  def frame(buf, pos) when pos > byte_size(buf), do: {:more, pos}

  def frame(buf, pos) do
    size = byte_size(buf)

    case :binary.match(buf, "\r\n", scope: {pos, size - pos}) do
      :nomatch ->
        {:more, max(pos, size - 1)}

      {i, 2} ->
        case literal_size(buf, i) do
          nil ->
            <<f::binary-size(i + 2), rest::binary>> = buf
            {:ok, f, rest}

          n ->
            frame(buf, i + 2 + n)
        end
    end
  end

  # If the line ending at index `cr` ends with a literal header, return its size.
  defp literal_size(buf, cr) when cr > 0 do
    if :binary.at(buf, cr - 1) == ?} do
      start = max(0, cr - 24)
      tail = binary_part(buf, start, cr - start)

      case Regex.run(~r/\{(\d+)\+?\}\z/, tail) do
        [_, n] -> String.to_integer(n)
        nil -> nil
      end
    end
  end

  defp literal_size(_buf, _cr), do: nil

  # ---------------------------------------------------------------------------
  # Response parsing

  @doc """
  Parses one framed response (as returned by `frame/2`).

  Untagged `data` is one of:

    * `{:status, :ok | :no | :bad | :bye | :preauth, code, text}`
    * `{:capability, [String.t]}`, `{:enabled, [String.t]}`
    * `{:exists, n}`, `{:recent, n}`, `{:expunge, n}`
    * `{:fetch, %ExImap.Message{}}`
    * `{:list, %ExImap.ListData{}}`, `{:lsub, %ExImap.ListData{}}`
    * `{:status_data, %ExImap.StatusData{}}`
    * `{:flags, [flag]}`
    * `{:search, [n], modseq | nil}`, `{:sort, [n]}`
    * `{:esearch, tag | nil, %ExImap.SearchData{}}`
    * `{:id, map | nil}`, `{:namespace, %ExImap.NamespaceData{}}`
    * `{:vanished, earlier? :: boolean, %ExImap.NumSet{}}`
    * `{:acl, %ExImap.GetACLData{}}`, `{:myrights, %ExImap.MyRightsData{}}`
    * `{:quota, %ExImap.QuotaData{}}`, `{:quotaroot, mailbox, [root]}`
    * `{:metadata, mailbox, entries_map, entry_list}` - the parenthesised
      entry/value form fills `entries_map` (`%{name => value | nil}`); the
      unsolicited entry list form fills `entry_list` with names
    * `{:thread, [%ExImap.ThreadData{}]}`
    * `{:unknown, name, tokens_or_raw}`
  """
  @spec parse(binary) :: {:ok, term} | {:error, term}
  def parse(frame) when is_binary(frame) do
    {:ok, do_parse(frame)}
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  catch
    {:parse_error, reason} -> {:error, reason}
  end

  defp do_parse(<<"+", rest::binary>>) do
    {:continue, rest |> strip_leading_sp() |> chomp()}
  end

  defp do_parse(<<"* ", rest::binary>>), do: {:untagged, parse_untagged(rest)}

  defp do_parse(line) do
    {tag, rest} = read_atom(line)
    if tag == "", do: fail(:missing_tag, line)
    {typ, rest} = read_atom(skip_sp(rest))

    case Map.fetch(@status_types, String.upcase(typ)) do
      {:ok, st} when st in [:ok, :no, :bad] ->
        {code, text} = parse_resp_text(rest)
        {:tagged, tag, st, code, text}

      _ ->
        fail(:bad_tagged_status, line)
    end
  end

  defp parse_untagged(rest) do
    {word, after_word} = read_atom(rest)
    up = String.upcase(word)

    cond do
      word != "" and digits?(word) ->
        n = String.to_integer(word)
        {typ, rest2} = read_atom(skip_sp(after_word))

        case String.upcase(typ) do
          "EXISTS" ->
            {:exists, n}

          "RECENT" ->
            {:recent, n}

          "EXPUNGE" ->
            {:expunge, n}

          "FETCH" ->
            case tokens(rest2) do
              [items] when is_list(items) -> {:fetch, Fetch.decode_message(n, items)}
              other -> fail(:bad_fetch, other)
            end

          other ->
            {:unknown, other, safe_tokens(rest2)}
        end

      Map.has_key?(@status_types, up) ->
        {code, text} = parse_resp_text(after_word)
        {:status, @status_types[up], code, text}

      true ->
        parse_data(up, after_word)
    end
  end

  defp parse_data("CAPABILITY", rest), do: {:capability, caps(tokens(rest))}
  defp parse_data("ENABLED", rest), do: {:enabled, caps(tokens(rest))}

  defp parse_data("FLAGS", rest) do
    case tokens(rest) do
      [flags] when is_list(flags) -> {:flags, flags(flags)}
      other -> fail(:bad_flags, other)
    end
  end

  defp parse_data(kind, rest) when kind in ["LIST", "LSUB"] do
    {if(kind == "LIST", do: :list, else: :lsub), decode_list(tokens(rest))}
  end

  defp parse_data("STATUS", rest), do: {:status_data, decode_status(tokens(rest))}
  defp parse_data("SEARCH", rest), do: decode_search(tokens(rest))
  defp parse_data("SORT", rest), do: {:sort, Enum.map(tokens(rest), &int!/1)}
  defp parse_data("ESEARCH", rest), do: decode_esearch(tokens(rest))
  defp parse_data("ID", rest), do: {:id, decode_id(tokens(rest))}
  defp parse_data("NAMESPACE", rest), do: {:namespace, decode_namespace(tokens(rest))}
  defp parse_data("ACL", rest), do: {:acl, decode_acl(tokens(rest))}
  defp parse_data("MYRIGHTS", rest), do: {:myrights, decode_my_rights(tokens(rest))}
  defp parse_data("QUOTA", rest), do: {:quota, decode_quota(tokens(rest))}
  defp parse_data("QUOTAROOT", rest), do: decode_quotaroot(tokens(rest))
  defp parse_data("METADATA", rest), do: decode_metadata(tokens(rest))
  defp parse_data("THREAD", rest), do: {:thread, Enum.map(tokens(rest), &decode_thread_list/1)}

  defp parse_data("VANISHED", rest) do
    case tokens(rest) do
      [[earlier], set] when is_binary(earlier) ->
        {:vanished, String.upcase(earlier) == "EARLIER", NumSet.parse!(set)}

      [set] ->
        {:vanished, false, NumSet.parse!(set)}

      other ->
        fail(:bad_vanished, other)
    end
  end

  defp parse_data(other, rest), do: {:unknown, other, safe_tokens(rest)}

  # ---------------------------------------------------------------------------
  # resp-text and response codes

  # `rest` is what follows the status word: "", " text", " [CODE args] text".
  defp parse_resp_text(rest) do
    case chomp(rest) do
      <<" [", r::binary>> -> parse_code(r)
      <<"[", r::binary>> -> parse_code(r)
      <<" ", text::binary>> -> {nil, text}
      text -> {nil, text}
    end
  end

  defp parse_code(r) do
    case find_code_end(r, 0, false) do
      nil ->
        {nil, "[" <> r}

      i ->
        inner = binary_part(r, 0, i)
        text = r |> binary_part(i + 1, byte_size(r) - i - 1) |> strip_leading_sp()

        {name, args} =
          case :binary.split(inner, " ") do
            [name] -> {name, nil}
            [name, args] -> {name, args}
          end

        {decode_code(String.upcase(name), args), text}
    end
  end

  defp find_code_end(b, i, in_quote) do
    case b do
      <<_::binary-size(i), ?\\, _, _::binary>> when in_quote -> find_code_end(b, i + 2, true)
      <<_::binary-size(i), ?", _::binary>> -> find_code_end(b, i + 1, not in_quote)
      <<_::binary-size(i), ?], _::binary>> when not in_quote -> i
      <<_::binary-size(i), _, _::binary>> -> find_code_end(b, i + 1, in_quote)
      _ -> nil
    end
  end

  @simple_codes %{
    "ALERT" => :alert,
    "PARSE" => :parse,
    "READ-ONLY" => :read_only,
    "READ-WRITE" => :read_write,
    "TRYCREATE" => :trycreate,
    "UIDNOTSTICKY" => :uidnotsticky,
    "CLOSED" => :closed,
    "NOMODSEQ" => :nomodseq,
    "UNAVAILABLE" => :unavailable,
    "AUTHENTICATIONFAILED" => :authenticationfailed,
    "AUTHORIZATIONFAILED" => :authorizationfailed,
    "EXPIRED" => :expired,
    "PRIVACYREQUIRED" => :privacyrequired,
    "CONTACTADMIN" => :contactadmin,
    "NOPERM" => :noperm,
    "INUSE" => :inuse,
    "EXPUNGEISSUED" => :expungeissued,
    "CORRUPTION" => :corruption,
    "SERVERBUG" => :serverbug,
    "CLIENTBUG" => :clientbug,
    "CANNOT" => :cannot,
    "LIMIT" => :limit,
    "OVERQUOTA" => :overquota,
    "ALREADYEXISTS" => :alreadyexists,
    "NONEXISTENT" => :nonexistent,
    "HASCHILDREN" => :haschildren,
    "NOTSAVED" => :notsaved,
    "TOOBIG" => :toobig,
    "COMPRESSIONACTIVE" => :compressionactive,
    "NOTIFICATIONOVERFLOW" => :notificationoverflow,
    "UNKNOWN-CTE" => :unknown_cte
  }

  # A malformed code must not hide the response: without its tagged response a
  # command would wait until it times out.
  @doc false
  def decode_code(name, args) do
    do_decode_code(name, args)
  rescue
    _ -> {:other, name, args}
  catch
    {:parse_error, _} -> {:other, name, args}
  end

  defp do_decode_code(name, args) do
    case {name, args && safe_tokens(args)} do
      {"UIDVALIDITY", [n]} -> {:uidvalidity, int!(n)}
      {"UIDNEXT", [n]} -> {:uidnext, int!(n)}
      {"UNSEEN", [n]} -> {:unseen, int!(n)}
      {"HIGHESTMODSEQ", [n]} -> {:highestmodseq, int!(n)}
      {"APPENDLIMIT", [n]} -> {:appendlimit, int!(n)}
      {"PERMANENTFLAGS", [flags]} when is_list(flags) -> {:permanentflags, flags(flags)}
      {"CAPABILITY", toks} when is_list(toks) -> {:capability, caps(toks)}
      {"BADCHARSET", nil} -> {:badcharset, []}
      {"BADCHARSET", [l]} when is_list(l) -> {:badcharset, Enum.map(l, &str/1)}
      {"APPENDUID", [v, uids]} -> {:appenduid, int!(v), NumSet.parse!(uids)}
      {"COPYUID", [v, src, dst]} -> {:copyuid, int!(v), NumSet.parse!(src), NumSet.parse!(dst)}
      {"MODIFIED", [set]} -> {:modified, NumSet.parse!(set)}
      {name, nil} when is_map_key(@simple_codes, name) -> @simple_codes[name]
      {name, _} -> {:other, name, args}
    end
  end

  # ---------------------------------------------------------------------------
  # Data decoders

  defp caps(toks), do: Enum.map(toks, fn t -> t |> str() |> String.upcase() end)

  defp decode_list([attrs, delim, name | ext]) when is_list(attrs) do
    base = %ListData{
      attrs: Enum.map(attrs, &str/1),
      delim: str(delim),
      mailbox: mailbox(name)
    }

    decode_list_ext(ext, base)
  end

  defp decode_list(other), do: fail(:bad_list, other)

  defp decode_list_ext([ext], acc) when is_list(ext), do: list_ext_pairs(ext, acc)
  defp decode_list_ext(_, acc), do: acc

  defp list_ext_pairs([k, v | rest], acc) do
    acc =
      case String.upcase(str(k)) do
        "CHILDINFO" when is_list(v) -> %{acc | child_info: Enum.map(v, &String.upcase(str(&1)))}
        "OLDNAME" when is_list(v) -> %{acc | old_name: mailbox(hd(v))}
        _ -> acc
      end

    list_ext_pairs(rest, acc)
  end

  defp list_ext_pairs(_, acc), do: acc

  defp decode_status([name, items]) when is_list(items) do
    status_pairs(items, %StatusData{mailbox: mailbox(name)})
  end

  defp decode_status(other), do: fail(:bad_status, other)

  defp status_pairs([k, v | rest], acc) do
    acc =
      case String.upcase(k) do
        "MESSAGES" -> %{acc | messages: int!(v)}
        "UIDNEXT" -> %{acc | uid_next: int!(v)}
        "UIDVALIDITY" -> %{acc | uid_validity: int!(v)}
        "UNSEEN" -> %{acc | unseen: int!(v)}
        "DELETED" -> %{acc | deleted: int!(v)}
        "SIZE" -> %{acc | size: int!(v)}
        "RECENT" -> %{acc | recent: int!(v)}
        "HIGHESTMODSEQ" -> %{acc | highest_modseq: int!(v)}
        "APPENDLIMIT" -> %{acc | append_limit: v && int!(v)}
        _ -> acc
      end

    status_pairs(rest, acc)
  end

  defp status_pairs(_, acc), do: acc

  defp decode_search(toks) do
    {nums, modseq} =
      Enum.reduce(toks, {[], nil}, fn
        [m, v], {ns, _} when is_binary(m) -> {ns, if(String.upcase(m) == "MODSEQ", do: int!(v))}
        n, {ns, ms} -> {[int!(n) | ns], ms}
      end)

    {:search, Enum.reverse(nums), modseq}
  end

  defp decode_esearch(toks) do
    {tag, toks} =
      case toks do
        [[t, v] | rest] when is_binary(t) ->
          if String.upcase(t) == "TAG", do: {str(v), rest}, else: {nil, toks}

        _ ->
          {nil, toks}
      end

    {uid, toks} =
      case toks do
        [u | rest] when is_binary(u) ->
          if String.upcase(u) == "UID", do: {true, rest}, else: {false, toks}

        _ ->
          {false, toks}
      end

    {:esearch, tag, esearch_pairs(toks, %SearchData{uid: uid})}
  end

  defp esearch_pairs([k, v | rest], acc) do
    acc =
      case String.upcase(k) do
        "MIN" -> %{acc | min: int!(v)}
        "MAX" -> %{acc | max: int!(v)}
        "COUNT" -> %{acc | count: int!(v)}
        "ALL" -> %{acc | all: NumSet.parse!(v)}
        "MODSEQ" -> %{acc | modseq: int!(v)}
        _ -> acc
      end

    esearch_pairs(rest, acc)
  end

  defp esearch_pairs(_, acc), do: acc

  defp decode_id([nil]), do: nil

  defp decode_id([l]) when is_list(l) do
    l |> Enum.chunk_every(2) |> Map.new(fn [k, v] -> {str(k), str(v)} end)
  end

  defp decode_id(other), do: fail(:bad_id, other)

  defp decode_namespace([p, o, s]) do
    %NamespaceData{personal: ns_descs(p), other: ns_descs(o), shared: ns_descs(s)}
  end

  defp decode_namespace(other), do: fail(:bad_namespace, other)

  defp ns_descs(nil), do: []

  defp ns_descs(l) when is_list(l) do
    Enum.map(l, fn [prefix, delim | _ext] ->
      %{prefix: utf7_or_raw(str(prefix)), delim: str(delim)}
    end)
  end

  defp decode_acl([mbox | rest]) do
    if rem(length(rest), 2) != 0, do: fail(:bad_acl, rest)

    rights =
      rest
      |> Enum.chunk_every(2)
      |> Map.new(fn [identifier, r] -> {str(identifier), str(r)} end)

    %GetACLData{mailbox: mailbox(mbox), rights: rights}
  end

  defp decode_acl(other), do: fail(:bad_acl, other)

  defp decode_my_rights([mbox, rights]) do
    %MyRightsData{mailbox: mailbox(mbox), rights: str(rights)}
  end

  defp decode_my_rights(other), do: fail(:bad_myrights, other)

  defp decode_quota([root, resources]) when is_list(resources) do
    %QuotaData{root: str(root), resources: decode_quota_resources(resources)}
  end

  defp decode_quota(other), do: fail(:bad_quota, other)

  defp decode_quota_resources(resources) do
    if rem(length(resources), 3) != 0, do: fail(:bad_quota_resource, resources)

    resources
    |> Enum.chunk_every(3)
    |> Enum.reduce(%{}, fn
      [name, usage, limit], acc ->
        Map.put(acc, str(name), %QuotaResourceData{
          usage: int!(usage),
          limit: int!(limit)
        })

      other, _acc ->
        fail(:bad_quota_resource, other)
    end)
  end

  defp decode_quotaroot([mbox | roots]) do
    {:quotaroot, mailbox(mbox), Enum.map(roots, &str/1)}
  end

  defp decode_quotaroot(other), do: fail(:bad_quotaroot, other)

  defp decode_metadata([mbox, entries]) when is_list(entries) do
    data =
      entries
      |> Enum.chunk_every(2)
      |> Enum.reduce(%{}, fn
        [name, value], acc -> Map.put(acc, str(name), metadata_value(value))
        other, _acc -> fail(:bad_metadata_entry, other)
      end)

    {:metadata, mailbox(mbox), data, []}
  end

  defp decode_metadata([mbox | names]) when names != [] do
    {:metadata, mailbox(mbox), %{}, Enum.map(names, &str/1)}
  end

  defp decode_metadata(other), do: fail(:bad_metadata, other)

  defp metadata_value(nil), do: nil
  defp metadata_value(value) when is_list(value), do: fail(:bad_metadata_value, value)
  defp metadata_value(value), do: str(value)

  defp decode_thread_list(toks) when is_list(toks) do
    {nums, rest} = Enum.split_while(toks, &is_binary/1)

    %ThreadData{
      chain: Enum.map(nums, &int!/1),
      sub_threads: Enum.map(rest, &decode_thread_list/1)
    }
  end

  defp decode_thread_list(other), do: fail(:bad_thread, other)

  # ---------------------------------------------------------------------------
  # Generic value tokenizer

  @doc """
  Tokenizes a sequence of space-separated values (up to CRLF or end of input).
  """
  @spec tokens(binary) :: [token]
  def tokens(b), do: read_tokens(b, [])

  defp safe_tokens(b) do
    tokens(b)
  catch
    {:parse_error, _} -> b
  end

  defp read_tokens(<<>>, acc), do: Enum.reverse(acc)
  defp read_tokens(<<"\r\n", _::binary>>, acc), do: Enum.reverse(acc)
  defp read_tokens(<<?\s, rest::binary>>, acc), do: read_tokens(rest, acc)

  defp read_tokens(b, acc) do
    {v, rest} = read_value(b)
    read_tokens(rest, [v | acc])
  end

  @doc false
  def read_value(<<?(, rest::binary>>), do: read_list(rest, [])
  def read_value(<<?", rest::binary>>), do: read_quoted(rest, [])
  def read_value(<<?{, _::binary>> = b), do: read_literal(b)
  def read_value(<<?~, ?{, rest::binary>>), do: read_literal(<<?{, rest::binary>>)

  def read_value(b) do
    case read_atom(b) do
      {"", _} ->
        fail(:unexpected_char, b)

      {atom, rest} ->
        if byte_size(atom) == 3 and String.upcase(atom) == "NIL",
          do: {nil, rest},
          else: {atom, rest}
    end
  end

  defp read_list(<<?), rest::binary>>, acc), do: {Enum.reverse(acc), rest}
  defp read_list(<<?\s, rest::binary>>, acc), do: read_list(rest, acc)
  defp read_list(<<>>, _acc), do: fail(:unterminated_list, "")
  defp read_list(<<?\r, _::binary>> = b, _acc), do: fail(:unterminated_list, b)

  defp read_list(b, acc) do
    {v, rest} = read_value(b)
    read_list(rest, [v | acc])
  end

  defp read_quoted(b, acc) do
    case :binary.match(b, ["\"", "\\"]) do
      :nomatch ->
        fail(:unterminated_quoted, b)

      {i, 1} ->
        <<chunk::binary-size(i), c, rest::binary>> = b

        case c do
          ?" ->
            {{:str, IO.iodata_to_binary(Enum.reverse([chunk | acc]))}, rest}

          ?\\ ->
            case rest do
              <<e, rest2::binary>> -> read_quoted(rest2, [e, chunk | acc])
              _ -> fail(:unterminated_quoted, b)
            end
        end
    end
  end

  defp read_literal(<<?{, rest::binary>> = b) do
    data =
      case Integer.parse(rest) do
        {n, <<"}\r\n", data::binary>>} -> {n, data}
        {n, <<"+}\r\n", data::binary>>} -> {n, data}
        _ -> fail(:bad_literal, b)
      end

    {n, data} = data

    case data do
      <<lit::binary-size(n), rest::binary>> -> {{:str, lit}, rest}
      _ -> fail(:short_literal, b)
    end
  end

  @atom_specials [?\s, ?(, ?), ?", ?{, ?\r, ?\n, ?]]

  # Reads an atom. A "[...]" section inside the atom (e.g. BODY[1.HEADER])
  # is consumed verbatim up to the closing bracket, then the atom continues
  # (so "<0>" origins are included).
  defp read_atom(b) do
    n = atom_len(b, 0)
    <<atom::binary-size(n), rest::binary>> = b
    {atom, rest}
  end

  defp atom_len(b, i) do
    case b do
      <<_::binary-size(i), c, _::binary>> when c in @atom_specials ->
        i

      <<_::binary-size(i), ?[, _::binary>> ->
        case :binary.match(b, "]", scope: {i, byte_size(b) - i}) do
          :nomatch -> fail(:unterminated_section, b)
          {j, 1} -> atom_len(b, j + 1)
        end

      <<_::binary-size(i), _, _::binary>> ->
        atom_len(b, i + 1)

      _ ->
        i
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers (also used by ExImap.Fetch)

  @system_flags Map.new(
                  ~w(\\Seen \\Answered \\Flagged \\Deleted \\Draft \\Recent),
                  &{String.downcase(&1), &1}
                )

  @doc """
  Normalises a flag list: system flags (`\\Seen`, `\\Answered`, ...) are
  case-insensitive and returned in their canonical RFC spelling; keywords are
  returned as sent by the server.
  """
  @spec flags([token]) :: [String.t()]
  def flags(list), do: Enum.map(list, &canonical_flag(str(&1)))

  @doc false
  def canonical_flag("\\" <> _ = f), do: Map.get(@system_flags, String.downcase(f), f)
  def canonical_flag(f), do: f

  @doc false
  def str(nil), do: nil
  def str({:str, s}), do: s
  def str(s) when is_binary(s), do: s
  def str(other), do: fail(:expected_string, other)

  @doc false
  def int!(n) when is_binary(n) do
    case Integer.parse(n) do
      {i, ""} -> i
      _ -> fail(:expected_number, n)
    end
  end

  def int!({:str, n}), do: int!(n)
  def int!(other), do: fail(:expected_number, other)

  @doc false
  # Decodes a mailbox name: INBOX is case-insensitive, others are modified UTF-7.
  def mailbox(tok) do
    name = str(tok)

    if String.upcase(name) == "INBOX" do
      "INBOX"
    else
      case UTF7.decode(name) do
        {:ok, decoded} -> decoded
        {:error, _} -> fail(:invalid_mailbox_name, name)
      end
    end
  end

  defp utf7_or_raw(nil), do: nil

  defp utf7_or_raw(s) do
    case UTF7.decode(s) do
      {:ok, d} -> d
      _ -> s
    end
  end

  @doc false
  def fail(reason, data) do
    snippet = if is_binary(data), do: binary_part(data, 0, min(byte_size(data), 80)), else: data
    throw({:parse_error, {reason, snippet}})
  end

  defp digits?(s), do: s =~ ~r/\A[0-9]+\z/

  defp skip_sp(<<?\s, rest::binary>>), do: skip_sp(rest)
  defp skip_sp(b), do: b

  defp strip_leading_sp(<<?\s, rest::binary>>), do: rest
  defp strip_leading_sp(b), do: b

  defp chomp(b) do
    size = byte_size(b)

    if size >= 2 and binary_part(b, size - 2, 2) == "\r\n",
      do: binary_part(b, 0, size - 2),
      else: b
  end
end
