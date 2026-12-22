# Test vectors ported from go-imap internal/utf7/{encoder,decoder}_test.go
defmodule ExImap.UTF7Test do
  use ExUnit.Case, async: true

  alias ExImap.UTF7

  @encode [
    {"", "", true},
    {"a", "a", true},
    {"ab", "ab", true},
    {"-", "-", true},
    {"&", "&-", true},
    {"&&", "&-&-", true},
    {"&&&-&", "&-&-&--&-", true},
    {"-&*&-", "-&-*&--", true},
    {"a&b", "a&-b", true},
    {"a&", "a&-", true},
    {"&b", "&-b", true},
    {"-a&", "-a&-", true},
    {"&b-", "&-b-", true},
    {"\u0000", "&AAA-", true},
    {"\n", "&AAo-", true},
    {"\r", "&AA0-", true},
    {"\u001F", "&AB8-", true},
    {" ", " ", true},
    {"%", "%", true},
    {"&", "&-", true},
    {"'", "'", true},
    {"~", "~", true},
    {"\u007F", "&AH8-", true},
    {"\u0080", "&AIA-", true},
    {"ÿ", "&AP8-", true},
    {"߿", "&B,8-", true},
    {"ࠀ", "&CAA-", true},
    {"￯", "&,+8-", true},
    {"￿", "&,,8-", true},
    {"\u{10000}", "&2ADcAA-", true},
    {"\u{10FFFF}", "&2,,f,w-", true},
    {"\x00\x1F", "&AAAAHw-", true},
    {"\x00\x1F\x7F", "&AAAAHwB,-", true},
    {"\x00\x1F\x7F\u0080", "&AAAAHwB,AIA-", true},
    {"\x00\x1F\x7F\u0080ÿ", "&AAAAHwB,AIAA,w-", true},
    {"a\x00", "a&AAA-", true},
    {"\x00a", "&AAA-a", true},
    {"&\x00", "&-&AAA-", true},
    {"\x00&", "&AAA-&-", true},
    {"a\x00&", "a&AAA-&-", true},
    {"a&\x00", "a&-&AAA-", true},
    {"&a\x00", "&-a&AAA-", true},
    {"&\x00a", "&-&AAA-a", true},
    {"\x00&a", "&AAA-&-a", true},
    {"\x00a&", "&AAA-a&-", true},
    {"ab&￿", "ab&-&,,8-", true},
    {"a&b￿", "a&-b&,,8-", true},
    {"&ab￿", "&-ab&,,8-", true},
    {"ab￿&", "ab&,,8-&-", true},
    {"a￿b&", "a&,,8-b&-", true},
    {"￿ab&", "&,,8-ab&-", true},
    {"\x20\x25&\x27\x7E", " %&-'~", true},
    {"\x1F\x20&\x7E\x7F", "&AB8- &-~&AH8-", true},
    {"&\x00\x19\x7F\u0080", "&-&AAAAGQB,AIA-", true},
    {"\x00&\x19\x7F\u0080", "&AAA-&-&ABkAfwCA-", true},
    {"\x00\x19&\x7F\u0080", "&AAAAGQ-&-&AH8AgA-", true},
    {"\x00\x19\x7F&\u0080", "&AAAAGQB,-&-&AIA-", true},
    {"\x00\x19\x7F\u0080&", "&AAAAGQB,AIA-&-", true},
    {"&\x00\x1F\x7F\u0080", "&-&AAAAHwB,AIA-", true},
    {"\x00&\x1F\x7F\u0080", "&AAA-&-&AB8AfwCA-", true},
    {"\x00\x1F&\x7F\u0080", "&AAAAHw-&-&AH8AgA-", true},
    {"\x00\x1F\x7F&\u0080", "&AAAAHwB,-&-&AIA-", true},
    {"\x00\x1F\x7F\u0080&", "&AAAAHwB,AIA-&-", true},
    {"Максим Хитров", "&BBwEMAQ6BEEEOAQ8- &BCUEOARCBEAEPgQy-", true},
    {"~peter/mail/台北/日本語", "~peter/mail/&U,BTFw-/&ZeVnLIqe-", true},
    {"☺!", "&Jjo-!", true},
    {"台北日本語", "&U,BTF2XlZyyKng-", true},
    {"A≢Α.", "A&ImIDkQ-.", true},
    {"Hi Mom -☺-!", "Hi Mom -&Jjo--!", true},
    {"日本語", "&ZeVnLIqe-", true},
    {"\u0000\u0001\u0002\u0003\u0004\u0005\u0006\u0007", "&AAAAAQACAAMABAAFAAYABw-", true},
    {"ࠀࠁࠂࠃࠄࠅࠆࠇ", "&CAAIAQgCCAMIBAgFCAYIBw-", true},
    # Invalid UTF-8 input: each bad byte becomes U+FFFD
    {"\xC0\x80", "&,,3,,Q-", false},
    {"\xF4\x90\x80\x80", "&,,3,,f,9,,0-", false},
    {"\xF7\xBF\xBF\xBF", "&,,3,,f,9,,0-", false},
    {"\xF8\x88\x80\x80\x80", "&,,3,,f,9,,3,,Q-", false},
    {"\xF4\x8F\xBF\x3F", "&,,3,,f,9-?", false},
    {"\xF4\x8F\xBF", "&,,3,,f,9-", false},
    {"\xF4\x8F", "&,,3,,Q-", false},
    {"\xF4", "&,,0-", false},
    {"\x00\xF4\x00", "&AAD,,QAA-", false}
  ]

  @decode [
    {"", "", true},
    {"abc", "abc", true},
    {"&-abc", "&abc", true},
    {"abc&-", "abc&", true},
    {"a&-b&-c", "a&b&c", true},
    {"&ABk-", "\x19", true},
    {"&AB8-", "\x1F", true},
    {"ABk-", "ABk-", true},
    {"&-,&-&AP8-&-", "&,&ÿ&", true},
    {"&-&-,&AP8-&-", "&&,ÿ&", true},
    {"abc &- &AP8A,wD,- &- xyz", "abc & ÿÿÿ & xyz", true},
    {"\x00", "", false},
    {"\x1F", "", false},
    {"abc\n", "", false},
    {"abc\x7Fxyz", "", false},
    {"\xc3\x28", "", false},
    {"\xe2\x82\x28", "", false},
    {"&/+8-", "", false},
    {"&*-", "", false},
    {"&ZeVnLIqe -", "", false},
    {"&ZeVnLIqe\r\n-", "", false},
    {"&ZeVnLIqe\r\n\r\n-", "", false},
    {"&ZeVn\r\n\r\nLIqe-", "", false},
    {"&AAAAHw=-", "", false},
    {"&AAAAHw==-", "", false},
    {"&AAAAHwB,AIA=-", "", false},
    {"&AAAAHwB,AIA==-", "", false},
    {"&2A-", "", false},
    {"&2ADc-", "", false},
    {"&AAAAHwB,A-", "", false},
    {"&AAAAHwB,A=-", "", false},
    {"&AAAAHwB,A==-", "", false},
    {"&AAAAHwB,A===-", "", false},
    {"&AAAAHwB,AI-", "", false},
    {"&AAAAHwB,AI=-", "", false},
    {"&AAAAHwB,AI==-", "", false},
    {"&", "", false},
    {"&Jjo", "", false},
    {"Jjo&", "", false},
    {"&Jjo&", "", false},
    {"&Jjo!", "", false},
    {"&Jjo+", "", false},
    {"abc&Jjo", "", false},
    {"&AGE-&Jjo-", "", false},
    {"&U,BTFw-&ZeVnLIqe-", "", false},
    {String.duplicate("a", 114) <> " &2D3eCg- &2D3eCw- &2D3eDg-",
     String.duplicate("a", 114) <> " \u{1F60A} \u{1F60B} \u{1F60E}", true},
    {"00000000000000000000 &MEIwQjBCMEIwQjBCMEIwQjBCMEIwQjBCMEIwQjBCMEIwQjBCMEIwQjBCMEIwQjBCMEIwQjBCMEIwQjBCMEIwQjBCMEIwQjBCMEI- 00000000000000000000",
     "00000000000000000000 " <> String.duplicate("あ", 37) <> " 00000000000000000000", true},
    # ASCII in base64 is invalid
    {"&AGE-", "", false},
    {"&ACY-", "", false},
    {"&AGgAZQBsAGwAbw-", "", false},
    {"&JjoAIQ-", "", false},
    # Unpaired surrogates
    {"&2AA-", "", false},
    {"&2AD-", "", false},
    {"&3AA-", "", false},
    {"&2AAAQQ-", "", false},
    {"&2AD,,w-", "", false},
    {"&3ADYAA-", "", false}
  ]

  test "encode (go-imap vectors)" do
    for {input, out, _ok} <- @encode do
      assert UTF7.encode(input) == out, "encode(#{inspect(input)})"
    end
  end

  test "decode (go-imap vectors)" do
    for {input, out, ok} <- @decode do
      result = UTF7.decode(input)

      if ok do
        assert result == {:ok, out}, "decode(#{inspect(input)}) => #{inspect(result)}"
      else
        assert result == {:error, :invalid_utf7},
               "decode(#{inspect(input)}) => #{inspect(result)}"
      end
    end
  end

  test "round trip of valid encode vectors" do
    for {input, out, true} <- @encode do
      assert UTF7.decode(out) == {:ok, input}
    end
  end

  test "raw UTF-8 passes through decode" do
    assert UTF7.decode("Entwürfe") == {:ok, "Entwürfe"}
  end

  test "escape" do
    assert UTF7.escape("a&b") == "a&-b"
    assert UTF7.escape("日本") == "日本"
  end
end
