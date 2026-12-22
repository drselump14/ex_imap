defmodule ExImap.RandomMessage do
  @moduledoc false
  # Random messages for comparing servers: all kinds of header values, and
  # nested multipart and message/rfc822 parts. Seed :rand to repeat a run.
  #
  # Multiparts are always closed and embedded messages always have a header,
  # because go-imap returns nothing for the broken ones.

  @addresses [
    "a@example.com",
    "Bob <bob@example.com>",
    "\"Doe, Jane\" <jane@example.com>",
    "=?utf-8?q?J=C3=B6rg?= <j@example.com>",
    "=?iso-8859-1?B?SvZyZw==?= <j@example.com>",
    "group: a@example.org, b@example.org;",
    "undisclosed-recipients:;",
    "bad address",
    "a@example.com (comment)",
    "\"a b\"@example.com",
    "Bob\r\n <folded@example.com>",
    ""
  ]
  @texts [
    "hello",
    "=?utf-8?q?Gr=C3=BC=C3=9Fe?=",
    "=?utf-8?B?5pel5pys?= =?utf-8?B?6Kqe?=",
    "folded\r\n subject",
    "a \"quoted\" \\ back",
    "=?bogus?x?abc?=",
    "raw é utf8",
    ""
  ]
  @dates [
    "Tue, 03 Dec 2024 10:00:00 +0000",
    "3 Dec 2024 10:00 -0330",
    "Tue, 03 Dec 2024 10:00:00 +0900 (JST)",
    "garbage",
    ""
  ]
  @ids ["<m1@example.com>", "<a@b> <c@d>", "no-brackets", "<x@y>\r\n <z@w>", ""]
  @types [
    "text/plain; charset=utf-8; format=flowed",
    "TEXT/HTML; charset=\"us-ascii\"",
    "image/png; name=\"a b.png\"",
    "a/b; name=\"q\\\"uote\"",
    "text",
    ""
  ]
  @dispositions [
    "inline",
    "ATTACHMENT; filename=b.txt; size=3",
    "attachment; filename*=utf-8''na%C3%AFve.txt",
    ""
  ]
  @bodies ["", "hello", "one\r\ntwo\r\n\r\nthree", "\r\n\r\n", "x\ny\n"]

  def generate do
    headers = [
      {"From", @addresses, 85},
      {"Sender", @addresses, 15},
      {"Reply-To", @addresses, 15},
      {"To", @addresses, 70},
      {"Cc", @addresses, 30},
      {"Bcc", @addresses, 15},
      {"Subject", @texts, 85},
      {"Date", @dates, 80},
      {"Message-ID", @ids, 60},
      {"In-Reply-To", @ids, 30}
    ]

    headers(headers) <> entity(3)
  end

  defp entity(depth) do
    case if(depth > 0, do: :rand.uniform(5), else: 5) do
      n when n in 1..2 -> multipart(depth)
      3 -> "Content-Type: message/rfc822\r\n\r\nSubject: inner\r\n" <> entity(depth - 1)
      _ -> single_part()
    end
  end

  defp multipart(depth) do
    boundary = "=_ #{depth}"
    subtype = Enum.random(["mixed", "alternative", "RELATED"])
    parts = for _ <- 1..:rand.uniform(3), do: "--#{boundary}\r\n#{entity(depth - 1)}\r\n"

    "Content-Type: multipart/#{subtype}; boundary=\"#{boundary}\"\r\n\r\n" <>
      Enum.random(["", "preamble\r\n"]) <>
      Enum.join(parts) <> "--#{boundary}--" <> Enum.random(["", "\r\n", "\r\nepilogue\r\n"])
  end

  defp single_part do
    headers([
      {"Content-Type", @types, 75},
      {"Content-Transfer-Encoding", ["7bit", "8BIT", ""], 40},
      {"Content-Disposition", @dispositions, 40},
      {"Content-ID", @ids, 20},
      {"Content-Description", @texts, 15},
      {"Content-Language", ["en", "en, de"], 10},
      {"Content-Location", ["http://example.com/"], 10}
    ]) <> "\r\n" <> Enum.random(@bodies)
  end

  defp headers(specs) do
    for {name, values, percent} <- specs, :rand.uniform(100) <= percent, into: "" do
      "#{name}: #{Enum.random(values)}\r\n"
    end
  end
end
