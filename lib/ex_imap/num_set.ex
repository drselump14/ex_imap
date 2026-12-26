defmodule ExImap.NumSet do
  @moduledoc """
  A set of message sequence numbers or UIDs (the IMAP `sequence-set` rule).

  Ported from go-imap's `internal/imapnum`. The set is kept as a sorted,
  merged list of `{start, stop}` ranges. Internally `0` stands for `*` (the
  largest number in use), which is safe because sequence numbers and UIDs are
  non-zero. `"n:*"` is stored as `{n, 0}`.

  Whether a set holds UIDs or sequence numbers is decided by the function it
  is passed to (`ExImap.Client.uid_fetch/4` vs `ExImap.Client.fetch/4`).

      iex> ExImap.NumSet.new([1, 2, 3, 7, 9..11]) |> to_string()
      "1:3,7,9:11"
      iex> ExImap.NumSet.parse!("1:*") |> ExImap.NumSet.dynamic?()
      true
  """

  defstruct ranges: []

  @type range :: {non_neg_integer, non_neg_integer}
  @type t :: %__MODULE__{ranges: [range]}

  @max 0xFFFFFFFF

  @doc """
  Builds a set from an integer, a `Range`, a list of integers/ranges, a
  string such as `"1:3,5"`, the atom `:all` (`1:*`) or an existing set.
  """
  @spec new(term) :: t
  def new(%__MODULE__{} = s), do: s
  def new(:all), do: add_range(%__MODULE__{}, 1, 0)
  def new(n) when is_integer(n), do: add_num(%__MODULE__{}, n)
  def new(b) when is_binary(b), do: parse!(b)
  def new(%Range{} = r), do: new([r])

  def new(list) when is_list(list) do
    ranges =
      Enum.map(list, fn
        n when is_integer(n) -> {n, n}
        %Range{first: a, last: b} -> ordered(a, b)
        {a, b} -> ordered(star(a), star(b))
        :* -> {0, 0}
      end)

    insert(%__MODULE__{}, ranges)
  end

  defp star(:*), do: 0
  defp star(n), do: n

  @doc "True if the set has no values."
  @spec empty?(t) :: boolean
  def empty?(%__MODULE__{ranges: r}), do: r == []

  @doc "Adds numbers to the set (`0` means `*`)."
  @spec add_num(t, non_neg_integer | [non_neg_integer]) :: t
  def add_num(set, nums) when is_list(nums), do: insert(set, Enum.map(nums, &{&1, &1}))
  def add_num(%__MODULE__{} = set, n) when is_integer(n), do: insert(set, [{n, n}])

  @doc "Adds the range `start:stop` (either bound may be `0` meaning `*`)."
  @spec add_range(t, non_neg_integer, non_neg_integer) :: t
  def add_range(%__MODULE__{} = set, start, stop), do: insert(set, [ordered(start, stop)])

  defp ordered(start, stop) when (stop < start and stop != 0) or start == 0, do: {stop, start}
  defp ordered(start, stop), do: {start, stop}

  @doc "Union of two sets."
  @spec add_set(t, t) :: t
  def add_set(%__MODULE__{} = s, %__MODULE__{ranges: t}), do: insert(s, t)

  @doc "True if the set contains `*` or `n:*`."
  @spec dynamic?(t) :: boolean
  def dynamic?(%__MODULE__{ranges: []}), do: false
  def dynamic?(%__MODULE__{ranges: r}), do: elem(List.last(r), 1) == 0

  @doc """
  True if the non-zero number `q` is in the set. `n:*` contains every `q >= n`;
  a bare `*` never matches (its value is unknown to the client).
  """
  @spec contains?(t, non_neg_integer) :: boolean
  def contains?(_set, 0), do: false
  def contains?(%__MODULE__{ranges: r}, q), do: Enum.any?(r, &range_contains?(&1, q))

  @doc """
  Expands the set into a sorted list of numbers. Returns `:error` for dynamic
  sets.
  """
  @spec to_list(t) :: {:ok, [pos_integer]} | :error
  def to_list(%__MODULE__{ranges: r} = s) do
    if dynamic?(s) or Enum.any?(r, fn {a, _} -> a == 0 end) do
      :error
    else
      {:ok, Enum.flat_map(r, fn {a, b} -> Enum.to_list(a..b) end)}
    end
  end

  @doc "Like `to_list/1` but raises for dynamic sets."
  @spec to_list!(t) :: [pos_integer]
  def to_list!(s) do
    case to_list(s) do
      {:ok, l} -> l
      :error -> raise ArgumentError, "cannot expand dynamic number set #{s}"
    end
  end

  @doc "Returns the `sequence-set` wire representation."
  @spec to_string(t) :: String.t()
  def to_string(%__MODULE__{ranges: r}), do: Enum.map_join(r, ",", &range_to_string/1)

  @doc false
  def range_to_string({0, _}), do: "*"
  def range_to_string({a, a}), do: Integer.to_string(a)
  def range_to_string({a, 0}), do: "#{a}:*"
  def range_to_string({a, b}), do: "#{a}:#{b}"

  @doc "Parses a `sequence-set` string."
  @spec parse(String.t()) :: {:ok, t} | {:error, {:bad_num_set, String.t()}}
  def parse(str) when is_binary(str) do
    str
    |> String.split(",")
    |> Enum.reduce_while([], fn part, ranges ->
      case parse_range(part) do
        {:ok, range} -> {:cont, [range | ranges]}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> {:error, {:bad_num_set, str}}
      ranges -> {:ok, insert(%__MODULE__{}, ranges)}
    end
  end

  @doc "Like `parse/1` but raises."
  @spec parse!(String.t()) :: t
  def parse!(str) do
    case parse(str) do
      {:ok, s} -> s
      {:error, _} -> raise ArgumentError, "invalid sequence set: #{inspect(str)}"
    end
  end

  @doc false
  # Parses "n" or "n:m" (either may be "*") into a normalised range.
  def parse_range(v) do
    case String.split(v, ":") do
      [a] ->
        with {:ok, n} <- parse_num(a), do: {:ok, {n, n}}

      [a, b] ->
        with {:ok, x} <- parse_num(a), {:ok, y} <- parse_num(b) do
          if (y < x and y != 0) or x == 0, do: {:ok, {y, x}}, else: {:ok, {x, y}}
        end

      _ ->
        :error
    end
  end

  defp parse_num("*"), do: {:ok, 0}
  defp parse_num(<<?0, _::binary>>), do: :error

  defp parse_num(s) do
    if s =~ ~r/\A[0-9]{1,10}\z/ do
      n = String.to_integer(s)
      if n <= @max, do: {:ok, n}, else: :error
    else
      :error
    end
  end

  ## Range primitives (go-imap Range.Contains / Less / Merge)

  @doc false
  def range_contains?({_a, b}, 0), do: b == 0
  def range_contains?({a, b}, q), do: a != 0 and a <= q and (q <= b or b == 0)

  @doc false
  # s precedes and does not contain q
  def range_less?({_a, b}, q), do: (b < q or q == 0) and b != 0

  @doc false
  def merge(s, s), do: {:ok, s}

  def merge({sa, _} = s, {ta, _} = t) when sa != 0 and ta != 0 do
    {s, t} = if sa > ta, do: {t, s}, else: {s, t}
    {sa, sb} = s
    {ta, tb} = t

    cond do
      (sb >= tb and tb != 0) or sb == 0 -> {:ok, s}
      sb + 1 >= ta -> {:ok, {sa, tb}}
      true -> :error
    end
  end

  def merge({0, _}, {_, 0} = t), do: {:ok, t}
  def merge({_, 0} = s, {0, _}), do: {:ok, s}
  def merge(_, _), do: :error

  # Inserting: keep ranges sorted (with "*" last) and merge neighbours.
  # Takes all new ranges at once: sorting for each one is far too slow for the
  # UIDs of a large mailbox.
  defp insert(%__MODULE__{ranges: r}, new) do
    sorted = Enum.sort_by(new ++ r, &sort_key/1)
    %__MODULE__{ranges: merge_all(sorted, [])}
  end

  defp sort_key({0, _}), do: {@max + 1, 0}
  defp sort_key({a, b}), do: {a, if(b == 0, do: @max + 1, else: b)}

  defp merge_all([], acc), do: Enum.reverse(acc)
  defp merge_all([x | rest], []), do: merge_all(rest, [x])

  defp merge_all([x | rest], [prev | acc]) do
    case merge(prev, x) do
      {:ok, m} -> merge_all(rest, [m | acc])
      :error -> merge_all(rest, [x, prev | acc])
    end
  end

  defimpl String.Chars do
    def to_string(s), do: ExImap.NumSet.to_string(s)
  end

  defimpl Inspect do
    def inspect(s, _opts), do: "#ExImap.NumSet<#{ExImap.NumSet.to_string(s)}>"
  end
end
