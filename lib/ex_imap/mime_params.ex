defmodule ExImap.MimeParams do
  @moduledoc """
  Decodes MIME header parameters that use RFC 2231, which adds a charset with
  percent-encoding (`name*=utf-8''na%C3%AFve.txt`) and splits long values
  (`name*0=...; name*1=...`).

  Values that cannot be decoded keep their original name.
  """

  alias ExImap.MimeWords

  @doc """
  Turns `{name, value}` pairs into a map with lower-case names.

      iex> ExImap.MimeParams.decode([{"filename*", "utf-8''na%C3%AFve.txt"}])
      %{"filename" => "naïve.txt"}

      iex> ExImap.MimeParams.decode([{"Name*1", "b.txt"}, {"Name*0", "a"}])
      %{"name" => "ab.txt"}
  """
  @spec decode([{String.t(), String.t() | nil}]) :: %{String.t() => String.t() | nil}
  def decode(pairs) do
    pairs = for {name, value} <- pairs, do: {String.downcase(name), value}
    {extended, plain} = Enum.split_with(pairs, fn {name, value} -> value && name =~ "*" end)

    # An extended parameter wins over a plain one, which is there for old software.
    extended
    |> Enum.group_by(fn {name, _value} -> name |> String.split("*") |> hd() end)
    |> Enum.reduce(Map.new(plain), fn {name, segments}, params ->
      case join(name, Map.new(segments)) do
        {:ok, value} -> Map.put(params, name, value)
        :error -> Enum.into(segments, params)
      end
    end)
  end

  defp join(name, segments) do
    case segments[name <> "*"] do
      nil -> join_numbered(name, segments)
      value -> decode_value(value)
    end
  end

  # Only the first segment names the charset, and each segment tells with a
  # trailing "*" whether it is percent-encoded.
  defp join_numbered(name, segments) do
    values =
      0
      |> Stream.iterate(&(&1 + 1))
      |> Stream.map(&segment(segments, "#{name}*#{&1}"))
      |> Enum.take_while(& &1)

    case values do
      [] ->
        :error

      [{:encoded, first} | rest] ->
        decode_value(first, Enum.map_join(rest, &raw/1))

      values ->
        {:ok, Enum.map_join(values, &raw/1)}
    end
  end

  defp segment(segments, key) do
    case segments do
      %{^key => value} -> {:plain, value}
      _ -> if value = segments[key <> "*"], do: {:encoded, value}
    end
  end

  defp raw({:plain, value}), do: value
  defp raw({:encoded, value}), do: unescape(value)

  defp decode_value(value, rest \\ "") do
    case String.split(value, "'", parts: 3) do
      [charset, _language, text] -> MimeWords.to_utf8(charset, unescape(text) <> rest)
      _ -> :error
    end
  end

  defp unescape(text) do
    Regex.replace(~r/%([0-9a-fA-F]{2})/, text, fn _, hex -> <<String.to_integer(hex, 16)>> end)
  end
end
