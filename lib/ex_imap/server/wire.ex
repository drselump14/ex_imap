defmodule ExImap.Server.Wire do
  @moduledoc """
  Encoding helpers for server-to-client IMAP responses.

  All functions return iodata (or binaries), ready to be written to the
  connection. Strings are quoted when safe and written as literals otherwise.
  """

  alias ExImap.{BodyStructure, Dates, Encoder, MimeWords, UTF7}
  alias ExImap.BodyStructure.{MultiPart, SinglePart}

  @spec write(term(), iodata()) :: :ok
  def write(sink, iodata) when is_function(sink, 1), do: sink.(IO.iodata_to_binary(iodata))

  def write(sink, iodata) when is_pid(sink),
    do: send(sink, {:server_write, IO.iodata_to_binary(iodata)})

  @spec atom?(binary()) :: boolean()
  def atom?(value), do: Encoder.atom?(value)

  @spec quoted(binary()) :: binary()
  def quoted(value), do: Encoder.quoted(value)

  @spec string(binary() | nil) :: iodata()
  def string(nil), do: "NIL"

  def string(value) when is_binary(value) do
    if literal?(value) do
      ["{", Integer.to_string(byte_size(value)), "}\r\n", value]
    else
      quoted(value)
    end
  end

  @spec nstring(binary() | nil) :: iodata()
  def nstring(nil), do: "NIL"
  def nstring(""), do: "NIL"
  def nstring(value) when is_binary(value), do: string(value)

  @spec astring(binary()) :: iodata()
  def astring(value) when is_binary(value) do
    if atom?(value), do: value, else: string(value)
  end

  @spec mailbox(binary(), boolean()) :: iodata()
  def mailbox(name, utf8?) when is_binary(name) do
    if String.upcase(name) == "INBOX" do
      "INBOX"
    else
      if utf8?, do: quoted(UTF7.escape(name)), else: string(UTF7.encode(name))
    end
  end

  @spec decode_mailbox(binary(), boolean()) :: binary()
  def decode_mailbox(name, _utf8?) when is_binary(name) do
    if String.upcase(name) == "INBOX" do
      "INBOX"
    else
      case UTF7.decode(name) do
        {:ok, decoded} -> decoded
        {:error, _} -> name
      end
    end
  end

  @spec flag_list([binary()]) :: iodata()
  def flag_list(flags) when is_list(flags) do
    ["(", Enum.intersperse(Enum.map(flags, &flag/1), " "), ")"]
  end

  @spec flag(binary()) :: binary()
  def flag(flag) when is_binary(flag), do: flag

  @spec list_strings([binary()]) :: iodata()
  def list_strings(values) do
    ["(", Enum.intersperse(Enum.map(values, &string/1), " "), ")"]
  end

  @spec status_line(binary() | nil, atom() | binary(), binary() | nil, binary()) :: iodata()
  def status_line(tag, type, code, text) do
    tag = if tag in [nil, ""], do: "*", else: tag
    type = type |> to_string() |> String.upcase()
    code_part = if code in [nil, ""], do: [], else: [" [", code, "]"]
    [tag, " ", type, code_part, " ", text || "", "\r\n"]
  end

  @spec capability_code([binary()]) :: binary()
  def capability_code(caps), do: ["CAPABILITY ", Enum.join(caps, " ")] |> IO.iodata_to_binary()

  @spec code(binary()) :: binary()
  def code(value), do: value

  @spec date_time(DateTime.t() | NaiveDateTime.t() | nil) :: iodata()
  def date_time(nil), do: "NIL"
  def date_time(value), do: string(Dates.format_date_time(value))

  @spec date(DateTime.t() | NaiveDateTime.t() | Date.t()) :: binary()
  def date(value), do: Dates.format_date(value)

  @spec envelope(ExImap.Envelope.t() | nil) :: iodata()
  def envelope(nil), do: "(" <> String.duplicate("NIL ", 9) <> "NIL)"

  def envelope(envelope) do
    sender = if envelope.sender in [nil, []], do: envelope.from, else: envelope.sender
    reply_to = if envelope.reply_to in [nil, []], do: envelope.from, else: envelope.reply_to

    date_part =
      case envelope.date do
        nil -> "NIL"
        %DateTime{} = dt -> string(format_envelope_date(dt))
        %NaiveDateTime{} = dt -> string(format_envelope_date(dt))
      end

    in_reply_to =
      case envelope.in_reply_to do
        nil -> "NIL"
        [] -> "NIL"
        list -> string("<" <> Enum.join(list, "> <") <> ">")
      end

    message_id =
      case envelope.message_id do
        id when id in [nil, ""] -> "NIL"
        id -> string("<" <> id <> ">")
      end

    [
      "(",
      date_part,
      " ",
      encoded_words(envelope.subject),
      " ",
      address_list(envelope.from),
      " ",
      address_list(sender),
      " ",
      address_list(reply_to),
      " ",
      address_list(envelope.to),
      " ",
      address_list(envelope.cc),
      " ",
      address_list(envelope.bcc),
      " ",
      in_reply_to,
      " ",
      message_id,
      ")"
    ]
  end

  defp format_envelope_date(%DateTime{} = dt) do
    dt = DateTime.shift_zone!(dt, "Etc/UTC")
    format_envelope_date(DateTime.to_naive(dt))
  end

  defp format_envelope_date(%NaiveDateTime{} = dt) do
    days = ~w(Mon Tue Wed Thu Fri Sat Sun)
    months = ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
    day = Enum.at(days, Date.day_of_week(NaiveDateTime.to_date(dt)) - 1)
    month = Enum.at(months, dt.month - 1)
    pad = &String.pad_leading(Integer.to_string(&1), 2, "0")

    "#{day}, #{pad.(dt.day)} #{month} #{dt.year} #{pad.(dt.hour)}:#{pad.(dt.minute)}:#{pad.(dt.second)} +0000"
  end

  defp encoded_words(nil), do: "NIL"
  defp encoded_words(text), do: text |> MimeWords.encode() |> nstring()

  defp address_list(nil), do: "NIL"
  defp address_list([]), do: "NIL"

  defp address_list(addresses) do
    items =
      Enum.map(addresses, fn address ->
        [
          "(",
          encoded_words(address.name),
          " NIL ",
          nstring(address.mailbox),
          " ",
          nstring(address.host),
          ")"
        ]
      end)

    ["(", Enum.intersperse(items, " "), ")"]
  end

  @spec body_structure(BodyStructure.t(), boolean()) :: iodata()
  def body_structure(%SinglePart{} = part, extended) do
    params = params(part.params)
    encoding = if part.encoding in [nil, ""], do: "7bit", else: String.downcase(part.encoding)
    size = part.size || 0

    tail =
      cond do
        part.message_body != nil ->
          [
            " ",
            envelope(part.message_envelope),
            " ",
            body_structure(part.message_body, extended),
            " ",
            Integer.to_string(part.lines || 0)
          ]

        String.downcase(part.type || "") == "text" ->
          [" ", Integer.to_string(part.lines || 0)]

        true ->
          []
      end

    ext =
      if extended do
        dsp = disposition(part.disposition)
        lang = language(part.language)

        [
          " ",
          nstring(part.md5),
          " ",
          dsp,
          " ",
          lang,
          " ",
          nstring(part.location)
        ]
      else
        []
      end

    [
      "(",
      string(part.type || "application"),
      " ",
      string(part.subtype || "octet-stream"),
      " ",
      params,
      " ",
      nstring(part.id),
      " ",
      nstring(part.description),
      " ",
      string(encoding),
      " ",
      Integer.to_string(size),
      tail,
      ext,
      ")"
    ]
  end

  def body_structure(%MultiPart{} = part, extended) do
    children =
      case part.children do
        [] -> [body_structure(%SinglePart{type: "text", subtype: "plain", size: 0}, extended)]
        list -> Enum.map(list, &body_structure(&1, extended))
      end

    ext =
      if extended do
        [
          " ",
          params(part.params),
          " ",
          disposition(part.disposition),
          " ",
          language(part.language),
          " ",
          nstring(part.location)
        ]
      else
        []
      end

    ["(", children, " ", string(part.subtype || "mixed"), ext, ")"]
  end

  defp params(nil), do: "NIL"
  defp params(map) when map_size(map) == 0, do: "NIL"

  defp params(map) do
    items =
      map
      |> Enum.sort_by(fn {key, _} -> key end)
      |> Enum.map(fn {key, value} -> [string(to_string(key)), " ", string(to_string(value))] end)

    ["(", Enum.intersperse(items, " "), ")"]
  end

  defp disposition(nil), do: "NIL"

  defp disposition({value, params}) do
    ["(", string(to_string(value)), " ", params(params), ")"]
  end

  defp language(nil), do: "NIL"
  defp language([]), do: "NIL"
  defp language(list) when is_list(list), do: list_strings(list)
  defp language(value), do: string(to_string(value))

  @spec body_section_key(map() | struct()) :: binary()
  def body_section_key(section) do
    part = Map.get(section, :part, []) |> Enum.map(&Integer.to_string/1) |> Enum.join(".")
    specifier = Map.get(section, :specifier, :none)
    fields = Map.get(section, :header_fields, [])
    not_fields = Map.get(section, :header_fields_not, [])

    spec =
      cond do
        fields not in [nil, []] ->
          "HEADER.FIELDS " <> header_list(fields)

        not_fields not in [nil, []] ->
          "HEADER.FIELDS.NOT " <> header_list(not_fields)

        specifier == :header ->
          "HEADER"

        specifier == :text ->
          "TEXT"

        specifier == :mime ->
          "MIME"

        true ->
          ""
      end

    cond do
      part == "" -> spec
      spec == "" -> part
      true -> part <> "." <> spec
    end
  end

  defp header_list(fields), do: "(" <> Enum.map_join(fields, " ", &quoted/1) <> ")"

  @spec body_section_origin(struct() | map()) :: binary()
  def body_section_origin(section) do
    case Map.get(section, :partial) do
      nil -> ""
      {offset, _size} -> "<#{offset}>"
    end
  end

  @spec body_section_item(struct() | map()) :: iodata()
  def body_section_item(section) do
    ["BODY[", body_section_key(section), "]", body_section_origin(section)]
  end

  @spec binary_section_part(struct() | map()) :: binary()
  def binary_section_part(section) do
    section |> Map.get(:part, []) |> Enum.map(&Integer.to_string/1) |> Enum.join(".")
  end

  @spec literal(binary(), boolean()) :: iodata()
  def literal(data, literal8?) do
    prefix = if literal8?, do: "~", else: ""
    [prefix, "{", Integer.to_string(byte_size(data)), "}\r\n", data]
  end

  defp literal?(value) do
    byte_size(value) > 1024 or not ascii?(value) or
      String.contains?(value, ["\0", "\r", "\n"])
  end

  defp ascii?(value), do: not (value =~ ~r/[\x80-\xff]/)
end
