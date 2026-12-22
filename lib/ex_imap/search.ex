defmodule ExImap.Search do
  @moduledoc """
  SEARCH criteria encoding (port of go-imap's `writeSearchKey`).

  Criteria are a keyword list (or map); multiple keys are ANDed. Keys may be
  repeated in a keyword list.

    * `all: true`
    * `seq: set`, `uid: set` - anything `ExImap.NumSet.new/1` accepts, or `:searchres`
    * `since:`, `before:`, `on:`, `sent_since:`, `sent_before:`, `sent_on:` -
      a `Date` (or `DateTime`)
    * `from:`, `to:`, `cc:`, `bcc:`, `subject:` - string
    * `header: {name, value}` (or a list of such tuples)
    * `body:`, `text:` - string
    * `flag:` / `not_flag:` - a flag or list of flags (`"\\\\Seen"`,
      `"$Label"`); system flags map to `SEEN`/`UNSEEN`..., others to
      `KEYWORD`/`UNKEYWORD`
    * `larger:`, `smaller:` - integer octets
    * `modseq:` - integer (CONDSTORE)
    * `not:` - nested criteria
    * `or: {criteria_a, criteria_b}`

  Search options (`opts` of `ExImap.Client.search/3`):

    * `return: [:min, :max, :all, :count, :save]` - ESEARCH result options
    * `charset:` - force a charset; by default `CHARSET UTF-8` is added when
      a non-ASCII string is used and the server lacks UTF-8 support.
  """

  alias ExImap.{Dates, Encoder}

  @flag_keys %{
    "\\answered" => "ANSWERED",
    "\\deleted" => "DELETED",
    "\\draft" => "DRAFT",
    "\\flagged" => "FLAGGED",
    "\\seen" => "SEEN"
  }

  @doc "Encodes a full search command argument list (after `SEARCH`)."
  @spec encode(keyword | map, keyword, boolean) :: [Encoder.part()]
  def encode(criteria, opts, utf8?) do
    criteria = Enum.to_list(criteria)

    ret =
      case Keyword.get(opts, :return) do
        nil ->
          []

        [] ->
          []

        r ->
          [
            "RETURN (",
            r |> Enum.map(&(&1 |> to_string() |> String.upcase())) |> Enum.join(" "),
            ") "
          ]
      end

    charset =
      cond do
        c = Keyword.get(opts, :charset) -> ["CHARSET ", c, " "]
        not utf8? and not ascii_criteria?(criteria) -> "CHARSET UTF-8 "
        true -> []
      end

    [ret, charset, key(criteria, utf8?)]
  end

  @doc "Encodes search keys only."
  @spec key(keyword | map, boolean) :: [Encoder.part()]
  def key(criteria, utf8?) do
    items = criteria |> Enum.to_list() |> Enum.flat_map(&item(&1, utf8?))
    if items == [], do: ["ALL"], else: Encoder.join(items)
  end

  defp item({:all, true}, _), do: [["ALL"]]
  defp item({:seq, set}, _), do: [[Encoder.num_set(set)]]
  defp item({:uid, set}, _), do: [["UID ", Encoder.num_set(set)]]

  defp item({k, %{} = d}, _)
       when k in [:since, :before, :on, :sent_since, :sent_before, :sent_on] do
    name = k |> Atom.to_string() |> String.replace("_", "") |> String.upcase()
    [[name, " ", Dates.format_date(d)]]
  end

  defp item({k, v}, utf8?) when k in [:from, :to, :cc, :bcc, :subject],
    do: [[k |> Atom.to_string() |> String.upcase(), " ", Encoder.string(v, utf8?)]]

  defp item({:header, list}, utf8?) when is_list(list),
    do: Enum.flat_map(list, &item({:header, &1}, utf8?))

  defp item({:header, {name, value}}, utf8?) do
    case String.upcase(name) do
      k when k in ["BCC", "CC", "FROM", "SUBJECT", "TO"] ->
        [[k, " ", Encoder.string(value, utf8?)]]

      _ ->
        [["HEADER ", Encoder.string(name, utf8?), " ", Encoder.string(value, utf8?)]]
    end
  end

  defp item({k, v}, utf8?) when k in [:body, :text],
    do: [[k |> Atom.to_string() |> String.upcase(), " ", Encoder.string(v, utf8?)]]

  defp item({k, flags}, _) when k in [:flag, :not_flag] do
    prefix = if k == :not_flag, do: "UN", else: ""

    flags
    |> List.wrap()
    |> Enum.map(fn f ->
      case Map.fetch(@flag_keys, String.downcase(f)) do
        {:ok, key} -> [prefix, key]
        :error -> [prefix, "KEYWORD ", Encoder.flag(f)]
      end
    end)
  end

  defp item({:larger, n}, _), do: [["LARGER ", Integer.to_string(n)]]
  defp item({:smaller, n}, _), do: [["SMALLER ", Integer.to_string(n)]]
  defp item({:modseq, n}, _), do: [["MODSEQ ", Integer.to_string(n)]]
  defp item({:not, c}, utf8?), do: [["NOT (", key(c, utf8?), ")"]]

  defp item({:or, {a, b}}, utf8?),
    do: [["OR (", key(a, utf8?), ") (", key(b, utf8?), ")"]]

  defp item(other, _), do: raise(ArgumentError, "unsupported search criterion #{inspect(other)}")

  defp ascii_criteria?(criteria) do
    criteria
    |> Enum.to_list()
    |> Enum.all?(fn
      {_k, v} when is_binary(v) ->
        Encoder.ascii?(v)

      {:header, {a, b}} ->
        Encoder.ascii?(a) and Encoder.ascii?(b)

      {:header, l} when is_list(l) ->
        Enum.all?(l, fn {a, b} -> Encoder.ascii?(a) and Encoder.ascii?(b) end)

      {:not, c} ->
        ascii_criteria?(c)

      {:or, {a, b}} ->
        ascii_criteria?(a) and ascii_criteria?(b)

      _ ->
        true
    end)
  end
end
