defmodule ExImap.Server.ListWriter do
  @moduledoc "Writer for LIST/LSUB responses used by `list/6`."

  alias ExImap.ListData
  alias ExImap.Server.{ListOptions, StatusOptions, Wire}

  defstruct sink: nil, options: %ListOptions{}, lsub: false, utf8?: false

  @type t :: %__MODULE__{
          sink: term(),
          options: ListOptions.t(),
          lsub: boolean(),
          utf8?: boolean()
        }

  @doc "Writes a `* LIST` (or `* LSUB`) response and optional LIST-STATUS."
  @spec write_list(t(), ListData.t()) :: :ok
  def write_list(%__MODULE__{lsub: true} = writer, %ListData{} = data) do
    Wire.write(writer.sink, lsub_line(writer, data))
  end

  def write_list(%__MODULE__{} = writer, %ListData{} = data) do
    Wire.write(writer.sink, list_line(writer, data))

    if match?(%StatusOptions{}, writer.options.return_status) and data.status != nil do
      Wire.write(writer.sink, status_line(writer, data.status, writer.options.return_status))
    else
      :ok
    end
  end

  @doc false
  def list_line(%__MODULE__{} = writer, %ListData{} = data) do
    [
      "* LIST ",
      attrs(data.attrs),
      " ",
      delim(data.delim),
      " ",
      Wire.mailbox(data.mailbox, writer.utf8?),
      ext(data),
      "\r\n"
    ]
  end

  defp lsub_line(%__MODULE__{} = writer, %ListData{} = data) do
    attrs = data.attrs || []

    attrs =
      if data.child_info != [] and subscribed?(data) and "\\Subscribed" not in attrs and
           "\\Noselect" not in attrs do
        attrs ++ ["\\Noselect"]
      else
        attrs
      end

    [
      "* LSUB ",
      attrs(attrs),
      " ",
      delim(data.delim),
      " ",
      Wire.mailbox(data.mailbox, writer.utf8?),
      "\r\n"
    ]
  end

  defp subscribed?(%ListData{child_info: child_info}) do
    Enum.any?(List.wrap(child_info), fn
      item when is_binary(item) ->
        String.upcase(item) == "SUBSCRIBED"

      item when is_list(item) ->
        Enum.any?(item, &(to_string(&1) |> String.upcase() == "SUBSCRIBED"))

      _ ->
        false
    end)
  end

  defp attrs(attrs), do: ["(", Enum.intersperse(Enum.map(attrs || [], &to_string/1), " "), ")"]
  defp delim(nil), do: "NIL"
  defp delim(value), do: Wire.quoted(to_string(value))

  defp ext(%ListData{child_info: [], old_name: old_name}) when old_name in [nil, ""], do: []

  defp ext(%ListData{child_info: child_info, old_name: old_name}) do
    items =
      []
      |> maybe_child_info(child_info)
      |> maybe_old_name(old_name)

    [" (", Enum.intersperse(items, " "), ")"]
  end

  defp maybe_child_info(acc, child_info) when child_info in [nil, []], do: acc

  defp maybe_child_info(acc, _child_info) do
    acc ++ [["CHILDINFO ", "(\"SUBSCRIBED\")"]]
  end

  defp maybe_old_name(acc, old_name) when old_name in [nil, ""], do: acc

  defp maybe_old_name(acc, old_name) do
    acc ++ [["OLDNAME (", Wire.mailbox(old_name, false), ")"]]
  end

  @doc false
  def status_line(%__MODULE__{} = writer, status, %StatusOptions{} = options) do
    items =
      []
      |> add_status(options.num_messages, "MESSAGES", status.messages)
      |> add_status(options.uid_next, "UIDNEXT", status.uid_next)
      |> add_status(options.uid_validity, "UIDVALIDITY", status.uid_validity)
      |> add_status(options.num_unseen, "UNSEEN", status.unseen)
      |> add_status(options.num_deleted, "DELETED", status.deleted)
      |> add_status(options.size, "SIZE", status.size)
      |> add_status(options.append_limit, "APPENDLIMIT", status.append_limit || "NIL")
      |> add_status(options.deleted_storage, "DELETED-STORAGE", status.deleted_storage)
      |> add_status(options.num_recent, "RECENT", status.recent)

    [
      "* STATUS ",
      Wire.mailbox(status.mailbox, writer.utf8?),
      " ",
      ["(", Enum.intersperse(items, " "), ")"],
      "\r\n"
    ]
  end

  # Items the backend has no value for are left out.
  defp add_status(items, requested?, _name, value) when not requested? or is_nil(value), do: items
  defp add_status(items, true, name, value), do: items ++ [[name, " ", to_string(value)]]
end
