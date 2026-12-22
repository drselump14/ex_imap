defmodule ExImap.GetMetadataDepth do
  @moduledoc """
  Depth for GETMETADATA (RFC 5464). `:zero`/`0` is the default and is omitted
  from the command; `:one`/`1` and `:infinity`/`-1` are sent as `1` and
  `infinity`.
  """

  @type t :: 0 | 1 | -1 | :zero | :one | :infinity | String.t()

  @doc "Formats a depth as it appears in a GETMETADATA command."
  @spec format(t) :: String.t()
  def format(0), do: "0"
  def format(1), do: "1"
  def format(-1), do: "infinity"
  def format(:zero), do: "0"
  def format(:one), do: "1"
  def format(:infinity), do: "infinity"
  def format("0"), do: "0"
  def format("1"), do: "1"
  def format("infinity"), do: "infinity"

  def format(other),
    do: raise(ArgumentError, "invalid GETMETADATA depth #{inspect(other)}")

  @doc "True if `depth` is a valid GETMETADATA depth."
  @spec valid?(term) :: boolean
  def valid?(depth) do
    format(depth)
    true
  rescue
    ArgumentError -> false
  end
end
