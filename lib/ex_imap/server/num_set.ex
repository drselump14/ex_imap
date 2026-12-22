defmodule ExImap.Server.NumSet do
  @moduledoc """
  A sequence or UID set together with its interpretation.

  `ExImap.NumSet` only stores ranges; IMAP callbacks need to know whether a
  set contains sequence numbers or UIDs. This struct carries that bit. `set` is
  `:searchres` when the client sent `$`, the saved result of its last search.
  """
  defstruct kind: :seq, set: %ExImap.NumSet{}

  @type kind :: :seq | :uid
  @type t :: %__MODULE__{kind: kind(), set: ExImap.NumSet.t() | :searchres}

  @spec new(kind(), term()) :: t()
  def new(kind, set) do
    %__MODULE__{kind: kind, set: ExImap.NumSet.new(set)}
  end

  @spec contains?(t(), non_neg_integer()) :: boolean()
  def contains?(%__MODULE__{set: set}, n), do: ExImap.NumSet.contains?(set, n)

  @spec dynamic?(t()) :: boolean()
  def dynamic?(%__MODULE__{set: set}), do: ExImap.NumSet.dynamic?(set)

  @spec search_res?() :: :searchres
  def search_res?, do: :searchres
end
