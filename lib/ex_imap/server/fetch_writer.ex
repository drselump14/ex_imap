defmodule ExImap.Server.FetchWriter do
  @moduledoc """
  Factory for FETCH responses used by `fetch/4` and `store/5` callbacks.

  Each message response is built with `create_message/2`, which returns a
  `ExImap.Server.FetchResponseWriter`; items are added with its `write_*`
  functions and the response is flushed with `close/1`.
  """

  alias ExImap.Server.FetchResponseWriter

  defstruct sink: nil, options: %{}

  @type t :: %__MODULE__{
          sink: term(),
          options: map()
        }

  @doc "Starts a FETCH response for the message with sequence number `seq`."
  @spec create_message(t(), pos_integer()) :: FetchResponseWriter.t()
  def create_message(%__MODULE__{} = writer, seq) do
    %FetchResponseWriter{
      sink: writer.sink,
      seq: seq,
      options: writer.options
    }
  end
end
