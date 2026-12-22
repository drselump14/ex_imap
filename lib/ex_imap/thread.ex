defmodule ExImap.Thread do
  @moduledoc """
  Helpers for IMAP THREAD (RFC 5256): supported threading algorithms are
  `:orderedsubject`/`"ORDEREDSUBJECT"` and `:references`/`"REFERENCES"`.
  """

  @algorithms ~w(ORDEREDSUBJECT REFERENCES)

  @type algorithm :: :orderedsubject | :ordered_subject | :references | String.t()

  @doc "Supported THREAD algorithm names."
  @spec algorithms() :: [String.t()]
  def algorithms, do: @algorithms

  @doc "Formats a thread algorithm as an IMAP atom."
  @spec algorithm(algorithm) :: String.t()
  def algorithm(:orderedsubject), do: "ORDEREDSUBJECT"
  def algorithm(:ordered_subject), do: "ORDEREDSUBJECT"
  def algorithm(:references), do: "REFERENCES"

  def algorithm(name) when is_binary(name) do
    up = String.upcase(name)

    if up in @algorithms do
      up
    else
      raise ArgumentError, "invalid THREAD algorithm #{inspect(name)}"
    end
  end

  def algorithm(other),
    do: raise(ArgumentError, "invalid THREAD algorithm #{inspect(other)}")
end
