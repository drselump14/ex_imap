defmodule ExImap.RightsIdentifier do
  @moduledoc """
  ACL rights identifiers (RFC 4314).

  The identifier `"anyone"` is special and usernames starting with `"-"` are
  reserved. Use `username/1` to validate a username identifier.
  """

  @anyone "anyone"

  @type t :: String.t()

  @doc "The universal `\"anyone\"` identifier."
  @spec anyone() :: t
  def anyone, do: @anyone

  @doc "True if `identifier` is the universal `\"anyone\"` identifier."
  @spec anyone?(t) :: boolean
  def anyone?(identifier), do: identifier == @anyone

  @doc """
  Validates a username rights identifier. Returns `{:ok, username}` or
  `{:error, :reserved}` for `"anyone"` and identifiers starting with `"-"`.
  """
  @spec username(String.t()) :: {:ok, t} | {:error, :reserved}
  def username(username) when is_binary(username) do
    if anyone?(username) or String.starts_with?(username, "-") do
      {:error, :reserved}
    else
      {:ok, username}
    end
  end
end
