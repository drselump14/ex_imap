defmodule ExImap.Server.SearchParser do
  @moduledoc false
  # Parses the arguments of a SEARCH command.

  import ExImap.Server.Args

  alias ExImap.Error
  alias ExImap.Server.{Decoder, SearchCriteria, SearchOptions}

  @doc """
  Returns the result options, whether the command had RETURN (which asks for an
  ESEARCH response), and the criteria.
  """
  @spec parse([term()]) ::
          {:ok, SearchOptions.t(), boolean(), SearchCriteria.t()}
          | {:error, Error.t() | String.t()}
  def parse(args) do
    with {:ok, options, extended, rest} <- parse_search_return(args),
         {:ok, rest} <- parse_search_charset(rest),
         {:ok, criteria, []} <- parse_search_keys(rest, %SearchCriteria{}) do
      {:ok, options, extended, criteria}
    end
  end

  defp parse_search_return([token | rest]) do
    case token_string(token) do
      nil ->
        {:ok, %SearchOptions{}, false, [token | rest]}

      value ->
        if String.upcase(value) == "RETURN" do
          case rest do
            [list | tail] when is_list(list) ->
              with {:ok, options} <- apply_search_return_options(list, %SearchOptions{}) do
                if tail == [] do
                  {:error, "in search-return-opts: expected search key"}
                else
                  {:ok, options, true, tail}
                end
              end

            _ ->
              {:error, "in search-return-opts: expected list"}
          end
        else
          {:ok, %SearchOptions{}, false, [token | rest]}
        end
    end
  end

  defp parse_search_return([]), do: {:error, "expected search key"}

  defp apply_search_return_options([], options), do: {:ok, options}

  defp apply_search_return_options([token | rest], options) do
    case token_string(token) do
      nil ->
        {:error, "in search-return-opts: expected option"}

      value ->
        case String.upcase(value) do
          "MIN" -> apply_search_return_options(rest, %{options | return_min: true})
          "MAX" -> apply_search_return_options(rest, %{options | return_max: true})
          "ALL" -> apply_search_return_options(rest, %{options | return_all: true})
          "COUNT" -> apply_search_return_options(rest, %{options | return_count: true})
          "SAVE" -> apply_search_return_options(rest, %{options | return_save: true})
          _ -> {:error, client_bug("unknown SEARCH RETURN option")}
        end
    end
  end

  defp parse_search_charset([token | rest]) do
    case token_string(token) do
      nil ->
        {:ok, [token | rest]}

      value ->
        if String.upcase(value) == "CHARSET" do
          case rest do
            [charset_token | tail] ->
              case token_string(charset_token) do
                nil ->
                  {:error, "expected search charset"}

                charset ->
                  if String.upcase(charset) in ["US-ASCII", "UTF-8"] do
                    if tail == [] do
                      {:error, "expected search key"}
                    else
                      {:ok, tail}
                    end
                  else
                    {:error,
                     %Error{
                       type: :no,
                       code: :badcharset,
                       text: "Only US-ASCII and UTF-8 are supported SEARCH charsets"
                     }}
                  end
              end

            [] ->
              {:error, "expected search charset"}
          end
        else
          {:ok, [token | rest]}
        end
    end
  end

  defp parse_search_charset([]), do: {:error, "expected search key"}

  defp parse_search_keys([], criteria), do: {:ok, criteria, []}

  defp parse_search_keys(tokens, criteria) do
    with {:ok, criteria, rest} <- parse_search_key(tokens, criteria) do
      parse_search_keys(rest, criteria)
    end
  end

  # Reads exactly one key. A parenthesised list counts as a single key.
  defp parse_search_key([[] | _rest], _criteria), do: {:error, "expected search key"}

  defp parse_search_key([list | rest], criteria) when is_list(list) do
    with {:ok, criteria, []} <- parse_search_keys(list, criteria) do
      {:ok, criteria, rest}
    end
  end

  defp parse_search_key([token | rest], criteria) do
    case token_string(token) do
      nil ->
        {:error, "expected search key"}

      raw_key ->
        key = String.upcase(raw_key)
        parse_search_key_with_atom(key, rest, criteria)
    end
  end

  defp parse_search_key([], _criteria), do: {:error, "expected search key"}

  defp parse_search_key_with_atom(key, rest, criteria) do
    cond do
      key == "ALL" ->
        {:ok, criteria, rest}

      key == "UID" ->
        with {:ok, set, rest} <- search_num_set(rest, "expected UID set") do
          {:ok, %{criteria | uid: criteria.uid ++ [set]}, rest}
        end

      key in ["ANSWERED", "DELETED", "DRAFT", "FLAGGED", "RECENT", "SEEN"] ->
        {:ok, %{criteria | flag: criteria.flag ++ [search_flag(key)]}, rest}

      key in ["UNANSWERED", "UNDELETED", "UNDRAFT", "UNFLAGGED", "UNSEEN"] ->
        base = binary_part(key, 2, byte_size(key) - 2)
        {:ok, %{criteria | not_flag: criteria.not_flag ++ [search_flag(base)]}, rest}

      key == "NEW" ->
        {:ok,
         %{
           criteria
           | flag: criteria.flag ++ ["\\Recent"],
             not_flag: criteria.not_flag ++ ["\\Seen"]
         }, rest}

      key == "OLD" ->
        {:ok, %{criteria | not_flag: criteria.not_flag ++ ["\\Recent"]}, rest}

      key in ["KEYWORD", "UNKEYWORD"] ->
        case rest do
          [flag_token | tail] ->
            case token_string(flag_token) do
              nil ->
                {:error, "expected flag"}

              value ->
                case Decoder.flag([value]) do
                  {:ok, flag, []} ->
                    if key == "KEYWORD" do
                      {:ok, %{criteria | flag: criteria.flag ++ [flag]}, tail}
                    else
                      {:ok, %{criteria | not_flag: criteria.not_flag ++ [flag]}, tail}
                    end

                  {:error, message} ->
                    {:error, message}
                end
            end

          [] ->
            {:error, "expected flag"}
        end

      key in ["BCC", "CC", "FROM", "SUBJECT", "TO"] ->
        with {:ok, value, tail} <- take_search_string(rest) do
          header_entry = %{key: search_header_key(key), value: value}
          {:ok, %{criteria | header: criteria.header ++ [header_entry]}, tail}
        end

      key == "HEADER" ->
        with {:ok, header_key, rest1} <- take_search_string(rest),
             {:ok, value, tail} <- take_search_string(rest1) do
          header_entry = %{key: header_key, value: value}
          {:ok, %{criteria | header: criteria.header ++ [header_entry]}, tail}
        end

      key in ["SINCE", "BEFORE", "ON", "SENTSINCE", "SENTBEFORE", "SENTON"] ->
        with {:ok, date_token, tail} <- take_token(rest, "expected date"),
             {:ok, date, []} <- Decoder.date([date_token]) do
          {:ok, apply_search_date(criteria, key, date), tail}
        else
          {:error, _} -> {:error, "expected date"}
        end

      key == "BODY" ->
        with {:ok, value, tail} <- take_search_string(rest) do
          {:ok, %{criteria | body: criteria.body ++ [value]}, tail}
        end

      key == "TEXT" ->
        with {:ok, value, tail} <- take_search_string(rest) do
          {:ok, %{criteria | text: criteria.text ++ [value]}, tail}
        end

      key in ["LARGER", "SMALLER"] ->
        with {:ok, number_token, tail} <- take_token(rest, "expected number"),
             {:ok, number, []} <- Decoder.number([number_token]) do
          {:ok, apply_search_size(criteria, key, number), tail}
        else
          {:error, _} -> {:error, "expected number"}
        end

      key == "NOT" ->
        with {:ok, sub, tail} <- parse_search_key(rest, %SearchCriteria{}) do
          {:ok, %{criteria | not: criteria.not ++ [sub]}, tail}
        end

      key == "OR" ->
        with {:ok, left, rest1} <- parse_search_key(rest, %SearchCriteria{}),
             {:ok, right, tail} <- parse_search_key(rest1, %SearchCriteria{}) do
          {:ok, %{criteria | or: criteria.or ++ [[left, right]]}, tail}
        end

      key == "$" ->
        {:ok, %{criteria | uid: criteria.uid ++ [:searchres]}, rest}

      true ->
        case ExImap.NumSet.parse(key) do
          {:ok, set} ->
            {:ok, %{criteria | seq_num: criteria.seq_num ++ [set]}, rest}

          {:error, _} ->
            {:error,
             %Error{
               type: :bad,
               code: :clientbug,
               text: "invalid search-key \"#{key}\""
             }}
        end
    end
  end

  defp search_num_set([token | rest], _message) do
    case Decoder.num_set([token]) do
      {:ok, set, []} -> {:ok, set, rest}
      {:error, message} -> {:error, message}
    end
  end

  defp search_num_set([], message), do: {:error, message}

  defp take_search_string([token | rest]) do
    case token_string(token) do
      nil -> {:error, "expected string"}
      value -> {:ok, value, rest}
    end
  end

  defp take_search_string([]), do: {:error, "expected string"}

  defp search_flag(key) do
    base = key |> String.downcase() |> String.capitalize()
    "\\" <> base
  end

  @search_header_keys %{
    "BCC" => "Bcc",
    "CC" => "Cc",
    "FROM" => "From",
    "SUBJECT" => "Subject",
    "TO" => "To"
  }

  defp search_header_key(key), do: Map.fetch!(@search_header_keys, key)

  defp apply_search_date(criteria, "SINCE", date) do
    %{criteria | since: intersect_since(criteria.since, date)}
  end

  defp apply_search_date(criteria, "BEFORE", date) do
    %{criteria | before: intersect_before(criteria.before, date)}
  end

  defp apply_search_date(criteria, "ON", date) do
    %{
      criteria
      | since: intersect_since(criteria.since, date),
        before: intersect_before(criteria.before, Date.add(date, 1))
    }
  end

  defp apply_search_date(criteria, "SENTSINCE", date) do
    %{criteria | sent_since: intersect_since(criteria.sent_since, date)}
  end

  defp apply_search_date(criteria, "SENTBEFORE", date) do
    %{criteria | sent_before: intersect_before(criteria.sent_before, date)}
  end

  defp apply_search_date(criteria, "SENTON", date) do
    %{
      criteria
      | sent_since: intersect_since(criteria.sent_since, date),
        sent_before: intersect_before(criteria.sent_before, Date.add(date, 1))
    }
  end

  defp intersect_since(nil, date), do: date

  defp intersect_since(existing, date),
    do: if(Date.compare(date, existing) == :gt, do: date, else: existing)

  defp intersect_before(nil, date), do: date

  defp intersect_before(existing, date),
    do: if(Date.compare(date, existing) == :lt, do: date, else: existing)

  defp apply_search_size(criteria, "LARGER", number) do
    if criteria.larger == 0 or number > criteria.larger do
      %{criteria | larger: number}
    else
      criteria
    end
  end

  defp apply_search_size(criteria, "SMALLER", number) do
    if criteria.smaller == 0 or number < criteria.smaller do
      %{criteria | smaller: number}
    else
      criteria
    end
  end
end
