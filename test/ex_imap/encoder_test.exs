defmodule ExImap.EncoderTest do
  use ExUnit.Case, async: true

  alias ExImap.{Encoder, MimeWords, SASL, Search}

  defp bin(parts), do: parts |> Encoder.segments() |> Enum.map(&seg/1) |> Enum.join()
  defp seg({:literal, d}), do: "{#{byte_size(d)}}" <> d
  defp seg(b), do: b

  test "atom / quoted / literal selection" do
    assert Encoder.astring("INBOX", false) == "INBOX"
    assert Encoder.astring("a b", false) == ~S|"a b"|
    assert Encoder.astring("", false) == ~S|""|
    assert Encoder.astring("q\"\\", false) == "\"q\\\"\\\\\""
    assert Encoder.astring("é", false) == {:literal, "é"}
    assert Encoder.astring("é", true) == ~S|"é"|
    assert Encoder.astring("a\r\nb", true) == {:literal, "a\r\nb"}

    assert Encoder.string(String.duplicate("x", 5000), true) ==
             {:literal, String.duplicate("x", 5000)}
  end

  test "mailbox encoding" do
    assert Encoder.mailbox("inbox", false) == "INBOX"
    assert Encoder.mailbox("日本語", false) == ~S|"&ZeVnLIqe-"|
    assert Encoder.mailbox("A&B", true) == ~S|"A&-B"|
    assert Encoder.mailbox("日本語", true) == ~S|"日本語"|
  end

  test "flags" do
    assert IO.iodata_to_binary(Encoder.flag_list(["\\Seen", "$Foo", "\\*"])) ==
             ~S|(\Seen $Foo \*)|

    assert_raise ArgumentError, fn -> Encoder.flag_list(["a b"]) end
    assert_raise ArgumentError, fn -> Encoder.flag_list(["a\\b"]) end
  end

  test "number sets" do
    assert Encoder.num_set(1..3) == "1:3"
    assert Encoder.num_set(:all) == "1:*"
    assert_raise ArgumentError, fn -> Encoder.num_set([]) end
  end

  describe "search criteria (port of go-imap writeSearchKey)" do
    test "empty criteria is ALL" do
      assert bin(Search.key([], false)) == "ALL"
    end

    test "dates, headers, flags, sizes" do
      c = [
        since: ~D[2024-01-02],
        before: ~D[2024-02-03],
        sent_on: ~D[2024-03-04],
        header: [{"From", "alice"}, {"X-Mailer", "foo bar"}],
        body: "hello",
        text: "x",
        flag: ["\\Seen", "\\answered", "$Work"],
        not_flag: "\\Deleted",
        larger: 10,
        smaller: 2000,
        uid: [1, 5..7],
        seq: "1:*"
      ]

      assert bin(Search.key(c, false)) ==
               ~S|SINCE 2-Jan-2024 BEFORE 3-Feb-2024 SENTON 4-Mar-2024 FROM "alice" HEADER "X-Mailer" "foo bar" | <>
                 ~S|BODY "hello" TEXT "x" SEEN ANSWERED KEYWORD $Work UNDELETED LARGER 10 SMALLER 2000 UID 1,5:7 1:*|
    end

    test "NOT, OR, MODSEQ" do
      c = [not: [flag: "\\Seen"], or: {[from: "a"], [to: "b", cc: "c"]}, modseq: 5]
      assert bin(Search.key(c, false)) == ~S|NOT (SEEN) OR (FROM "a") (TO "b" CC "c") MODSEQ 5|
    end

    test "charset and return options" do
      assert bin(Search.encode([subject: "é"], [return: [:all, :count]], false)) ==
               ~S|RETURN (ALL COUNT) CHARSET UTF-8 SUBJECT {2}é|

      assert bin(Search.encode([subject: "é"], [], true)) == ~S|SUBJECT "é"|
    end

    test "unknown criteria raise" do
      assert_raise ArgumentError, fn -> Search.key([bogus: 1], false) end
    end
  end

  describe "SASL" do
    test "PLAIN" do
      assert SASL.plain("u", "p").initial_response == "\0u\0p"
      assert SASL.plain("u", "p", "admin").initial_response == "admin\0u\0p"
    end

    test "XOAUTH2 and OAUTHBEARER" do
      x = SASL.xoauth2("me@x.com", "tok")
      assert x.initial_response == "user=me@x.com\x01auth=Bearer tok\x01\x01"
      assert x.step.("{}") == {:ok, ""}

      o = SASL.oauthbearer("a,b=c", "tok")
      assert o.initial_response == "n,a=a=2Cb=3Dc,\x01auth=Bearer tok\x01\x01"
      assert o.step.("{}") == {:ok, "\x01"}
    end
  end

  describe "MIME encoded words" do
    test "B and Q, adjacent words, unknown charset" do
      assert MimeWords.decode("=?UTF-8?B?w6k=?=") == "é"
      assert MimeWords.decode("=?utf-8?q?a_b=3D?=") == "a b="
      assert MimeWords.decode("=?utf-8?q?a?= =?utf-8?q?b?=") == "ab"
      assert MimeWords.decode("x =?utf-8?q?a?= y") == "x a y"
      assert MimeWords.decode("=?koi8-r?q?abc?=") == "=?koi8-r?q?abc?="
      assert MimeWords.decode("plain") == "plain"
      assert MimeWords.decode(nil) == nil
    end
  end
end
