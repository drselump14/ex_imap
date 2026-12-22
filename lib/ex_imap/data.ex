defmodule ExImap.Error do
  @moduledoc """
  An IMAP `NO`/`BAD` (or `BYE`) status response returned for a command, or a
  client-side failure.

  `type` is `:no`, `:bad`, `:bye` for server responses. `code` is the decoded
  response code (see `ExImap.Parser`) or `nil`.
  """
  defexception [:type, :code, :text]

  @type t :: %__MODULE__{type: :no | :bad | :bye | atom, code: term, text: String.t() | nil}

  @impl true
  def message(%__MODULE__{type: type, code: code, text: text}) do
    code_str = if code, do: " [#{inspect(code)}]", else: ""
    "imap: #{type |> to_string() |> String.upcase()}#{code_str} #{text}"
  end
end

defmodule ExImap.Address do
  @moduledoc "An address from an ENVELOPE."
  defstruct [:name, :mailbox, :host]

  @type t :: %__MODULE__{
          name: String.t() | nil,
          mailbox: String.t() | nil,
          host: String.t() | nil
        }

  @doc "Returns `mailbox@host`."
  @spec addr(t) :: String.t() | nil
  def addr(%__MODULE__{mailbox: nil}), do: nil
  def addr(%__MODULE__{mailbox: m, host: nil}), do: m
  def addr(%__MODULE__{mailbox: m, host: h}), do: m <> "@" <> h
end

defmodule ExImap.Envelope do
  @moduledoc """
  A message ENVELOPE. `subject` and address names have RFC 2047 encoded words
  decoded. `date` is a UTC `DateTime` (or `nil` if missing or unparseable,
  in which case `date_raw` still holds the original string).
  """
  defstruct [
    :date,
    :date_raw,
    :subject,
    from: [],
    sender: [],
    reply_to: [],
    to: [],
    cc: [],
    bcc: [],
    in_reply_to: [],
    message_id: nil
  ]

  @type t :: %__MODULE__{}
end

defmodule ExImap.BodyStructure.SinglePart do
  @moduledoc """
  A non-multipart body part from BODY/BODYSTRUCTURE. `params` keys are
  lower-cased. `message_envelope`/`message_body`/`message_lines` are set for
  `message/rfc822` (and `message/global`) parts.
  """
  defstruct [
    :type,
    :subtype,
    :id,
    :description,
    :encoding,
    :size,
    :lines,
    :message_envelope,
    :message_body,
    :md5,
    :disposition,
    :language,
    :location,
    params: %{},
    extended: false
  ]

  @type t :: %__MODULE__{}
end

defmodule ExImap.BodyStructure.MultiPart do
  @moduledoc "A multipart body from BODY/BODYSTRUCTURE."
  defstruct [
    :subtype,
    :disposition,
    :language,
    :location,
    children: [],
    params: %{},
    extended: false
  ]

  @type t :: %__MODULE__{}
end

defmodule ExImap.BodyStructure do
  @moduledoc "Helpers for BODYSTRUCTURE trees."
  alias ExImap.BodyStructure.{MultiPart, SinglePart}

  @type t :: SinglePart.t() | MultiPart.t()

  @doc """
  Flattens a body structure into `{part_path, part}` pairs, where `part_path`
  is the list of integers to use as a FETCH `part:` (e.g. `[1, 2]`).

  A non-multipart message is part `[1]`, like IMAP numbers it.
  """
  @spec parts(t) :: [{[pos_integer], t}]
  def parts(%SinglePart{} = p), do: [{[1], p}]
  def parts(%MultiPart{} = m), do: walk(m, [])

  defp walk(%MultiPart{children: children} = m, path) do
    self = if path == [], do: [], else: [{path, m}]

    self ++
      (children
       |> Enum.with_index(1)
       |> Enum.flat_map(fn
         {%MultiPart{} = c, i} -> walk(c, path ++ [i])
         {c, i} -> [{path ++ [i], c}]
       end))
  end

  @doc "MIME type string, e.g. `\"text/plain\"` or `\"multipart/mixed\"`."
  @spec mime_type(t) :: String.t()
  def mime_type(%SinglePart{type: t, subtype: s}), do: String.downcase("#{t}/#{s}")
  def mime_type(%MultiPart{subtype: s}), do: String.downcase("multipart/#{s}")
end

defmodule ExImap.Message do
  @moduledoc """
  Data returned by FETCH (also by STORE without `.SILENT`, and unilateral
  FETCH updates).

  Body sections are stored in `body` keyed by their canonical section string,
  see `ExImap.Fetch.section_key/1`: `""` for `BODY[]`, `"HEADER"`,
  `"1.2.TEXT"`, `"HEADER.FIELDS (FROM SUBJECT)"`, with `"<offset>"` appended
  for partial fetches. Use `body_section/2` to look one up from the same
  options you passed to FETCH.
  """
  defstruct [
    :seq,
    :uid,
    :flags,
    :internal_date,
    :rfc822_size,
    :envelope,
    :body_structure,
    :modseq,
    body: %{},
    binary: %{},
    binary_size: %{},
    other: %{}
  ]

  @type t :: %__MODULE__{}

  @doc "Looks up a fetched body section by the options used to request it."
  @spec body_section(t, keyword | String.t()) :: binary | nil
  def body_section(%__MODULE__{body: body}, opts),
    do: Map.get(body, ExImap.Fetch.section_key(opts))

  @doc "Looks up a fetched BINARY section by part path."
  @spec binary_section(t, [pos_integer]) :: binary | nil
  def binary_section(%__MODULE__{binary: b}, part), do: Map.get(b, Enum.join(part, "."))

  @doc false
  def merge(%__MODULE__{} = a, %__MODULE__{} = b) do
    Map.merge(a, b, fn
      k, va, vb when k in [:body, :binary, :binary_size, :other] -> Map.merge(va, vb)
      _k, va, nil -> va
      _k, _va, vb -> vb
    end)
  end
end

defmodule ExImap.SelectData do
  @moduledoc """
  Result of SELECT/EXAMINE. With QRESYNC, `vanished` holds the UIDs reported
  in `VANISHED (EARLIER)` and `changed` the FETCH responses sent during select.
  """
  defstruct [
    :mailbox,
    :num_messages,
    :num_recent,
    :uid_next,
    :uid_validity,
    :highest_modseq,
    :first_unseen,
    nomodseq: false,
    read_only: false,
    flags: [],
    permanent_flags: [],
    vanished: nil,
    changed: []
  ]

  @type t :: %__MODULE__{}
end

defmodule ExImap.ListData do
  @moduledoc """
  A LIST response. `delim` is `nil` for a flat hierarchy. `status` is filled
  when LIST-STATUS was requested.
  """
  defstruct [:mailbox, :delim, :old_name, :status, attrs: [], child_info: []]

  @type t :: %__MODULE__{}
end

defmodule ExImap.StatusData do
  @moduledoc "A STATUS response."
  defstruct [
    :mailbox,
    :messages,
    :uid_next,
    :uid_validity,
    :unseen,
    :deleted,
    :deleted_storage,
    :size,
    :recent,
    :highest_modseq,
    :append_limit
  ]

  @type t :: %__MODULE__{}
end

defmodule ExImap.SearchData do
  @moduledoc """
  Result of SEARCH / UID SEARCH (classic `* SEARCH` or `* ESEARCH`).

  `all` is an `ExImap.NumSet`; use `nums/1` to get a list of integers.
  `min`, `max`, `count` are set when requested via `return:` (ESEARCH).
  """
  defstruct [:min, :max, :count, :modseq, all: %ExImap.NumSet{}, uid: false]

  @type t :: %__MODULE__{}

  @doc "All matching numbers as a sorted list."
  @spec nums(t) :: [pos_integer]
  def nums(%__MODULE__{all: all}), do: ExImap.NumSet.to_list!(all)
end

defmodule ExImap.AppendData do
  @moduledoc "Result of APPEND. Fields are `nil` unless the server supports UIDPLUS."
  defstruct [:uid, :uid_validity]
  @type t :: %__MODULE__{}
end

defmodule ExImap.CopyData do
  @moduledoc "Result of COPY/MOVE (from the UIDPLUS `COPYUID` response code)."
  defstruct [:uid_validity, :source_uids, :dest_uids]
  @type t :: %__MODULE__{}
end

defmodule ExImap.NamespaceData do
  @moduledoc "NAMESPACE response: lists of `%{prefix: String.t, delim: String.t | nil}`."
  defstruct personal: [], other: [], shared: []
  @type t :: %__MODULE__{}
end
