defmodule ExImap.ServerMessageTest do
  use ExUnit.Case, async: true

  alias ExImap.Server.{MIME, Message}

  defp envelope(header), do: Message.extract_envelope(header <> "\r\n\r\n")

  defp addresses(value),
    do: for(a <- envelope("To: " <> value).to, do: {a.name, a.mailbox <> "@" <> a.host})

  test "addresses" do
    for {value, expected} <- [
          {"a@x.org, Bob <b@x.org>", [{"", "a@x.org"}, {"Bob", "b@x.org"}]},
          {"\"Doe, Jane\" <j@x.org>", [{"Doe, Jane", "j@x.org"}]},
          {"\"a < b\" <j@x.org>", [{"a < b", "j@x.org"}]},
          {"\"a b\"@x.org", [{"", "a b@x.org"}]},
          {"b@x.org (Bob)", [{"Bob", "b@x.org"}]},
          {"Bob (work, or (home)) <b@x.org>", [{"Bob", "b@x.org"}]},
          {"team: a@x.org, B <b@x.org>;, c@x.org",
           [{"", "a@x.org"}, {"B", "b@x.org"}, {"", "c@x.org"}]},
          {"undisclosed-recipients:;", []},
          {"a@[IPv6:::1]", [{"", "a@[IPv6:::1]"}]},
          {"no address", []},
          {"(unclosed", []},
          {"\"unclosed <a@x.org>", [{"unclosed", "a@x.org"}]}
        ],
        do: assert({value, addresses(value)} == {value, expected})
  end

  test "message IDs need angle brackets" do
    envelope = envelope("Message-ID: <a@b> <c@d>\r\nIn-Reply-To: <a@b>\r\n <c@d> e@f")
    assert envelope.message_id == "a@b"
    assert envelope.in_reply_to == ["a@b", "c@d"]
    assert envelope("Message-ID: a@b").message_id == ""
  end

  test "the header ends at the first empty line" do
    for {raw, expected} <- [
          {"A: b\r\n\r\nc\n\nd", {"A: b\r", "c\n\nd"}},
          {"A: b\n\nc\r\n\r\nd", {"A: b", "c\r\n\r\nd"}},
          {"\r\nbody\r\n\r\nmore", {"", "body\r\n\r\nmore"}},
          {"\nbody", {"", "body"}}
        ],
        do: assert(MIME.split_head_body(raw) == expected)
  end
end
