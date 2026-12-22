defmodule ExImap.Sort do
  @moduledoc """
  SORT/UID SORT sort criteria encoding (RFC 5256).

  Criteria are a list whose elements may be:

    * a key atom/string (`:date`, `"FROM"`, ...)
    * `{key, reverse?}` or `{:reverse, key}`
    * a `%ExImap.SortCriterion{}` or a map `%{key: key, reverse: bool}`
  """
  alias ExImap.SortCriterion

  @keys ~w(ARRIVAL CC DATE FROM SIZE SUBJECT TO)

  @type key :: atom | String.t()
  @type criterion :: key | {key, boolean} | {:reverse, key} | SortCriterion.t() | map

  @doc "Supported SORT key names."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "Formats a sort key atom or string as an IMAP atom."
  @spec key(key) :: String.t()
  def key(key) when is_atom(key), do: key |> Atom.to_string() |> key()

  def key(key) when is_binary(key) do
    up = String.upcase(key)

    if up in @keys do
      up
    else
      raise ArgumentError, "invalid SORT key #{inspect(key)}"
    end
  end

  def key(other), do: raise(ArgumentError, "invalid SORT key #{inspect(other)}")

  @doc "Encodes a list of sort criteria for the parenthesised SORT list."
  @spec encode_criteria([criterion] | nil) :: [iodata]
  def encode_criteria(nil), do: encode_criteria([])

  def encode_criteria(criteria) when is_list(criteria) do
    criteria
    |> Enum.map(&encode_criterion/1)
    |> Enum.intersperse(" ")
  end

  def encode_criteria(other),
    do: raise(ArgumentError, "invalid SORT criteria #{inspect(other)}")

  defp encode_criterion(%SortCriterion{key: key, reverse: reverse}),
    do: criterion_parts(key, reverse)

  defp encode_criterion({:reverse, key}), do: criterion_parts(key, true)

  defp encode_criterion({key, reverse}) when is_boolean(reverse),
    do: criterion_parts(key, reverse)

  defp encode_criterion({key, :reverse}), do: criterion_parts(key, true)

  defp encode_criterion(%{key: key} = map),
    do: criterion_parts(key, Map.get(map, :reverse, false))

  defp encode_criterion(key) when is_atom(key) or is_binary(key),
    do: criterion_parts(key, false)

  defp encode_criterion(other),
    do: raise(ArgumentError, "invalid SORT criterion #{inspect(other)}")

  defp criterion_parts(key, true), do: ["REVERSE ", key(key)]
  defp criterion_parts(key, false), do: [key(key)]
end
