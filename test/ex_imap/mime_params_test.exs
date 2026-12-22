defmodule ExImap.MimeParamsTest do
  use ExUnit.Case, async: true

  alias ExImap.{Fetch, MimeParams, MimeWords}

  doctest MimeParams

  test "segments: only the marked ones are percent-encoded" do
    params = [
      {"title*0*", "us-ascii'en'This%20is%20even%20more%20"},
      {"title*1*", "%2A%2A%2Afun%2A%2A%2A%20"},
      {"title*2", "isn't it!"},
      {"charset", "utf-8"}
    ]

    assert MimeParams.decode(params) ==
             %{"title" => "This is even more ***fun*** isn't it!", "charset" => "utf-8"}
  end

  test "a character can be split over two segments" do
    assert MimeParams.decode([{"n*0*", "utf-8''%C3"}, {"n*1*", "%AF"}]) == %{"n" => "ï"}
  end

  test "an extended value wins over a plain one" do
    assert MimeParams.decode([{"filename", "na_ve"}, {"filename*", "iso-8859-1''na%EFve"}]) ==
             %{"filename" => "naïve"}
  end

  test "values that cannot be decoded keep their name" do
    for params <- [%{"n*" => "x"}, %{"n*" => "koi8-r''%C1"}, %{"n*1" => "x"}, %{"*" => "x"}],
        do: assert(MimeParams.decode(Map.to_list(params)) == params)
  end

  test "the client decodes BODYSTRUCTURE parameters" do
    part = ["TEXT", "PLAIN", ["NAME*", "utf-8''na%C3%AFve.txt"], nil, nil, "7BIT", "5", "1"]
    assert %{params: %{"name" => "naïve.txt"}} = Fetch.decode_body_structure(part)
  end

  test "Windows-1252" do
    assert MimeWords.to_utf8("Windows-1252", <<0x93, ?a, 0x94, 0x80, 0xE9>>) == {:ok, "“a”€é"}
    assert MimeWords.decode("=?windows-1252?Q?=80_5?=") == "€ 5"
  end

  test "encoded words are limited to 75 characters and decode to the same text" do
    text = String.duplicate("日本語 ü = ? _ ", 20)
    encoded = MimeWords.encode(text)
    assert encoded |> String.split(" ") |> Enum.all?(&(byte_size(&1) <= 75))
    assert MimeWords.decode(encoded) == text
  end
end
