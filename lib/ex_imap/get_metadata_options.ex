defmodule ExImap.GetMetadataOptions do
  @moduledoc """
  Options for `ExImap.Client.get_metadata/4`: `max_size` (non-negative
  integer or `nil`) and `depth` (see `ExImap.GetMetadataDepth`).
  """
  defstruct max_size: nil, depth: 0

  @type t :: %__MODULE__{
          max_size: non_neg_integer | nil,
          depth: ExImap.GetMetadataDepth.t()
        }

  @doc "Builds options from a keyword list or map."
  @spec new(keyword | map | t) :: t
  def new(%__MODULE__{} = opts), do: opts
  def new(nil), do: %__MODULE__{}

  def new(opts) when is_list(opts) or is_map(opts) do
    pairs = if is_map(opts), do: Map.to_list(opts), else: opts
    %__MODULE__{max_size: get(pairs, :max_size, nil), depth: get(pairs, :depth, 0)}
  end

  def new(other), do: raise(ArgumentError, "invalid GETMETADATA options #{inspect(other)}")

  defp get(pairs, key, default) do
    case List.keyfind(pairs, key, 0) do
      {^key, value} -> value
      nil -> default
    end
  end
end
