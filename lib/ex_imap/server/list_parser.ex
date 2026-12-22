defmodule ExImap.Server.ListParser do
  @moduledoc false
  # Parses the arguments of LIST, and the data items of STATUS.

  import ExImap.Server.Args

  alias ExImap.Error
  alias ExImap.Server.{ListOptions, StatusOptions}

  @doc "Returns the options, and the reference and patterns as sent by the client."
  @spec parse([term()]) ::
          {:ok, ListOptions.t(), String.t(), [String.t()]} | {:error, Error.t() | String.t()}
  def parse(args) do
    with {:ok, options, rest} <- parse_list_select_opts(args),
         {:ok, ref, rest} <- take_string(rest, "expected mailbox"),
         {:ok, patterns, rest} <- parse_list_patterns(rest),
         {:ok, options} <- parse_list_return(rest, options),
         :ok <- validate_list_options(options) do
      {:ok, options, ref, patterns}
    end
  end

  @doc "Parses the list of STATUS data items."
  @spec parse_status_items(term()) :: {:ok, StatusOptions.t()} | {:error, Error.t()}
  def parse_status_items(list) when is_list(list) do
    status_items(list, %StatusOptions{})
  end

  def parse_status_items(_), do: {:error, syntax("expected STATUS data item list")}

  defp status_items([], options), do: {:ok, options}

  defp status_items([token | rest], options) do
    case token_string(token) do
      nil ->
        {:error, syntax("expected STATUS data item")}

      name ->
        case status_item(String.upcase(name), options) do
          {:ok, options} -> status_items(rest, options)
          {:error, _} = error -> error
        end
    end
  end

  defp status_item("MESSAGES", options), do: {:ok, %{options | num_messages: true}}
  defp status_item("UIDNEXT", options), do: {:ok, %{options | uid_next: true}}
  defp status_item("UIDVALIDITY", options), do: {:ok, %{options | uid_validity: true}}
  defp status_item("UNSEEN", options), do: {:ok, %{options | num_unseen: true}}
  defp status_item("DELETED", options), do: {:ok, %{options | num_deleted: true}}
  defp status_item("SIZE", options), do: {:ok, %{options | size: true}}
  defp status_item("APPENDLIMIT", options), do: {:ok, %{options | append_limit: true}}
  defp status_item("DELETED-STORAGE", options), do: {:ok, %{options | deleted_storage: true}}
  defp status_item("RECENT", options), do: {:ok, %{options | num_recent: true}}

  defp status_item(_name, _options),
    do: {:error, %Error{type: :bad, text: "Unknown STATUS data item"}}

  defp parse_list_select_opts([first | rest]) when is_list(first) do
    with {:ok, options} <- apply_select_options(first, %ListOptions{}) do
      {:ok, options, rest}
    end
  end

  defp parse_list_select_opts(args), do: {:ok, %ListOptions{}, args}

  defp apply_select_options([], options), do: {:ok, options}

  defp apply_select_options([token | rest], options) do
    case token_string(token) do
      nil ->
        {:error, syntax("expected list-select-opt")}

      value ->
        case String.upcase(value) do
          "SUBSCRIBED" ->
            apply_select_options(rest, %{options | select_subscribed: true})

          "REMOTE" ->
            apply_select_options(rest, %{options | select_remote: true})

          "RECURSIVEMATCH" ->
            apply_select_options(rest, %{options | select_recursive_match: true})

          "SPECIAL-USE" ->
            apply_select_options(rest, %{options | select_special_use: true})

          _ ->
            {:error, %Error{type: :bad, code: :clientbug, text: "Unknown LIST select option"}}
        end
    end
  end

  defp parse_list_patterns([list | rest]) when is_list(list) do
    patterns =
      Enum.reduce_while(list, {:ok, []}, fn token, {:ok, acc} ->
        case token_string(token) do
          nil -> {:halt, {:error, syntax("expected list pattern")}}
          "" -> {:cont, {:ok, acc}}
          value -> {:cont, {:ok, acc ++ [value]}}
        end
      end)

    case patterns do
      {:ok, []} ->
        {:error,
         %Error{
           type: :bad,
           code: :clientbug,
           text: "LIST-EXTENDED requires a non-empty parenthesized pattern list"
         }}

      {:ok, list_patterns} ->
        {:ok, list_patterns, rest}

      {:error, _} = error ->
        error
    end
  end

  defp parse_list_patterns([token | rest]) do
    case token_string(token) do
      nil ->
        {:error, syntax("expected list pattern")}

      "" ->
        {:ok, [], rest}

      value ->
        {:ok, [value], rest}
    end
  end

  defp parse_list_patterns([]), do: {:error, syntax("expected list pattern")}

  defp parse_list_return([], options), do: {:ok, options}

  defp parse_list_return([keyword_token, list_token | rest], options) when is_list(list_token) do
    case token_string(keyword_token) do
      nil ->
        {:error, syntax("expected RETURN")}

      keyword ->
        if String.upcase(keyword) != "RETURN" do
          {:error, syntax("expected RETURN")}
        else
          with {:ok, options} <- apply_return_options(list_token, options) do
            if rest == [] do
              {:ok, options}
            else
              {:error, syntax("unexpected arguments")}
            end
          end
        end
    end
  end

  defp parse_list_return(_rest, _options),
    do: {:error, syntax("in list-return-opts: expected RETURN list")}

  defp apply_return_options([], options), do: {:ok, options}

  defp apply_return_options([token | rest], options) do
    case token_string(token) do
      nil ->
        {:error, syntax("in list-return-opts: expected return option")}

      value ->
        case String.upcase(value) do
          "SUBSCRIBED" ->
            apply_return_options(rest, %{options | return_subscribed: true})

          "CHILDREN" ->
            apply_return_options(rest, %{options | return_children: true})

          "SPECIAL-USE" ->
            apply_return_options(rest, %{options | return_special_use: true})

          "STATUS" ->
            case rest do
              [status_list | tail] when is_list(status_list) ->
                with {:ok, status_options} <- parse_status_items(status_list) do
                  apply_return_options(tail, %{options | return_status: status_options})
                end

              _ ->
                {:error, syntax("in list-return-opts: expected STATUS data item list")}
            end

          _ ->
            {:error, %Error{type: :bad, code: :clientbug, text: "Unknown LIST RETURN options"}}
        end
    end
  end

  defp validate_list_options(options) do
    if options.select_recursive_match and not options.select_subscribed do
      {:error,
       %Error{
         type: :bad,
         code: :clientbug,
         text: "The LIST RECURSIVEMATCH select option requires SUBSCRIBED"
       }}
    else
      :ok
    end
  end
end
