defmodule ExImap.RightSet do
  @moduledoc """
  Helpers for IMAP ACL right sets (RFC 4314, port of go-imap's `RightSet`).

  A right set is a string of right characters in any order. Standard rights are
  `"lrswipcda"` (see `all/0`).

  Right modifications for `ExImap.Client.set_acl/6` are `:replace`, `:add` and
  `:remove`.
  """

  @all "lrswipcda"

  @type t :: String.t()
  @type modification :: :replace | :add | :remove

  @doc "All standard rights (`\"lrswipcda\"`)."
  @spec all() :: t
  def all, do: @all

  @doc "Returns a new set with the rights of `set` plus those in `rights`."
  @spec add(t | nil, t | nil) :: t
  def add(set, rights) when is_binary(set) and is_binary(rights),
    do: reduce_bytes(rights, set, &add_byte/2)

  def add(set, rights) when set == nil, do: add("", rights)
  def add(set, rights) when rights == nil, do: set

  @doc "Returns a new set with the rights of `set` minus those in `rights`."
  @spec remove(t | nil, t | nil) :: t
  def remove(set, rights) when is_binary(set) and is_binary(rights),
    do: reduce_bytes(set, "", fn ch, acc -> if member?(rights, ch), do: acc, else: acc <> ch end)

  def remove(set, rights) when set == nil, do: remove("", rights)
  def remove(set, rights) when rights == nil, do: set

  @doc "True if both sets contain exactly the same rights (ignoring order)."
  @spec equal?(t | nil, t | nil) :: boolean
  def equal?(a, b) do
    a = a || ""
    b = b || ""
    set_of(a) == set_of(b)
  end

  @doc """
  Formats rights for a SETACL command: a `+`/`-` prefix for `:add`/`:remove`,
  and no prefix for `:replace`.
  """
  @spec format(modification, t | nil) :: String.t()
  def format(:replace, rights), do: rights || ""
  def format(:add, rights), do: "+" <> (rights || "")
  def format(:remove, rights), do: "-" <> (rights || "")
  def format(nil, rights), do: format(:replace, rights)

  def format(other, _rights),
    do: raise(ArgumentError, "invalid ACL right modification #{inspect(other)}")

  defp add_byte(ch, acc) do
    if member?(acc, ch), do: acc, else: acc <> ch
  end

  defp member?(set, ch), do: :binary.match(set, ch) != :nomatch

  defp reduce_bytes(<<>>, acc, _fun), do: acc

  defp reduce_bytes(<<ch, rest::binary>>, acc, fun),
    do: reduce_bytes(rest, fun.(<<ch>>, acc), fun)

  defp set_of(s), do: s |> :binary.bin_to_list() |> MapSet.new()
end
