defmodule ExImap.Dates do
  @moduledoc false
  # Date helpers: IMAP date-time (INTERNALDATE / APPEND), IMAP date (SEARCH),
  # and lenient RFC 5322 date parsing (ENVELOPE).

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  @month_num @months |> Enum.with_index(1) |> Map.new(fn {m, i} -> {String.downcase(m), i} end)

  @zones %{
    "UT" => 0,
    "UTC" => 0,
    "GMT" => 0,
    "Z" => 0,
    "EST" => -300,
    "EDT" => -240,
    "CST" => -360,
    "CDT" => -300,
    "MST" => -420,
    "MDT" => -360,
    "PST" => -480,
    "PDT" => -420
  }

  # The parse functions return UTC, or with `:keep_offset` a DateTime with the
  # UTC offset of the text. The server needs the latter, because IMAP compares
  # dates without regard to the time zone.

  @doc "Parses `17-Jul-1996 02:44:25 -0700` into a DateTime."
  def parse_date_time(s, mode \\ :utc)
  def parse_date_time(nil, _mode), do: nil

  def parse_date_time(s, mode) do
    case Regex.run(
           ~r/^\s*(\d{1,2})-([A-Za-z]{3})-(\d{4}) (\d{2}):(\d{2}):(\d{2}) ([+-])(\d{2})(\d{2})\s*$/,
           s
         ) do
      [_, d, mon, y, hh, mm, ss, sign, zh, zm] ->
        build(y, mon, d, hh, mm, ss, offset_minutes(sign, zh, zm), mode)

      _ ->
        nil
    end
  end

  @doc "Lenient RFC 5322 date parsing. Returns a DateTime or nil."
  def parse_rfc5322(s, mode \\ :utc)
  def parse_rfc5322(nil, _mode), do: nil

  def parse_rfc5322(s, mode) do
    re =
      ~r/^\s*(?:[A-Za-z]{3},?\s*)?(\d{1,2})\s+([A-Za-z]{3})[a-z]*\s+(\d{2,4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*(?:([+-])(\d{2})(\d{2})|([A-Za-z]+))?/

    case Regex.run(re, s) do
      [_, d, mon, y, hh, mm | rest] ->
        ss = Enum.at(rest, 0, "")
        ss = if ss == "", do: "0", else: ss

        offset =
          case rest do
            [_, sign, zh, zm | _] when sign != "" -> offset_minutes(sign, zh, zm)
            [_, _, _, _, zone] -> Map.get(@zones, String.upcase(zone), 0)
            _ -> 0
          end

        y = String.to_integer(y)

        y =
          cond do
            y < 50 -> y + 2000
            y < 100 -> y + 1900
            true -> y
          end

        build(Integer.to_string(y), mon, d, hh, mm, ss, offset, mode)

      _ ->
        nil
    end
  end

  defp offset_minutes(sign, zh, zm) do
    v = String.to_integer(zh) * 60 + String.to_integer(zm)
    if sign == "-", do: -v, else: v
  end

  defp build(y, mon, d, hh, mm, ss, offset, mode) do
    with {:ok, month} <- Map.fetch(@month_num, String.downcase(mon)),
         {:ok, date} <- Date.new(String.to_integer(y), month, String.to_integer(d)),
         {:ok, time} <-
           Time.new(String.to_integer(hh), String.to_integer(mm), min(String.to_integer(ss), 59)),
         {:ok, ndt} <- NaiveDateTime.new(date, time) do
      zoned = with_offset(ndt, offset)
      if mode == :utc, do: DateTime.shift_zone!(zoned, "Etc/UTC"), else: zoned
    else
      _ -> nil
    end
  end

  defp with_offset(ndt, 0), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp with_offset(ndt, minutes) do
    name = format_offset(minutes * 60)

    %{
      DateTime.from_naive!(ndt, "Etc/UTC")
      | utc_offset: minutes * 60,
        zone_abbr: name,
        time_zone: name
    }
  end

  defp format_offset(seconds) do
    minutes = div(abs(seconds), 60)
    sign = if seconds < 0, do: "-", else: "+"
    sign <> two_digits(div(minutes, 60)) <> two_digits(rem(minutes, 60))
  end

  defp two_digits(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  @doc "The UTC offset of a date as `+hhmm`. A NaiveDateTime is taken as UTC."
  def offset(%DateTime{} = dt), do: format_offset(dt.utc_offset + dt.std_offset)
  def offset(%NaiveDateTime{}), do: "+0000"

  @doc "Formats a DateTime/NaiveDateTime as an IMAP date-time, keeping its offset."
  def format_date_time_with_offset(date) do
    "#{two_digits(date.day)}-#{Enum.at(@months, date.month - 1)}-#{date.year} " <>
      "#{two_digits(date.hour)}:#{two_digits(date.minute)}:#{two_digits(date.second)} " <>
      offset(date)
  end

  @doc "Formats a DateTime/NaiveDateTime as an IMAP date-time (in UTC)."
  def format_date_time(%DateTime{} = dt),
    do: dt |> DateTime.shift_zone!("Etc/UTC") |> format_date_time_with_offset()

  def format_date_time(%NaiveDateTime{} = dt), do: format_date_time_with_offset(dt)

  @doc "Formats a date for SEARCH (`1-Feb-1994`)."
  def format_date(%Date{} = d), do: "#{d.day}-#{Enum.at(@months, d.month - 1)}-#{d.year}"
  def format_date(%DateTime{} = d), do: format_date(DateTime.to_date(d))
  def format_date(%NaiveDateTime{} = d), do: format_date(NaiveDateTime.to_date(d))
end
