defmodule ExImap.Server.Args do
  @moduledoc false
  # Helpers for reading command arguments from the tokens of
  # ExImap.Server.Decoder, and for the errors to answer with.

  alias ExImap.Error

  def syntax(message) do
    %Error{type: :bad, code: :clientbug, text: "Syntax error: " <> message}
  end

  def client_bug(text), do: %Error{type: :bad, code: :clientbug, text: text}

  @doc "The text of an atom or string token, or nil for other tokens."
  def token_string({:str, value}) when is_binary(value), do: value
  def token_string(value) when is_binary(value), do: value
  def token_string(nil), do: "NIL"
  def token_string(_), do: nil

  @doc "Like `token_string/1`, in upper case for comparing with keywords."
  def keyword(token) do
    with text when is_binary(text) <- token_string(token), do: String.upcase(text)
  end

  def take_token([token | rest], _message), do: {:ok, token, rest}
  def take_token([], message), do: {:error, message}

  def token_to_string_result(token, message) do
    case token_string(token) do
      nil -> {:error, message}
      value -> {:ok, value}
    end
  end

  def take_string([token | rest], message) do
    case token_string(token) do
      nil -> {:error, message}
      value -> {:ok, value, rest}
    end
  end

  def take_string([], message), do: {:error, message}
end
