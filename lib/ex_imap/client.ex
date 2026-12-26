defmodule ExImap.Client do
  @moduledoc """
  An IMAP client connection (port of go-imap v2's `imapclient`).

  Each client is a `GenServer` that owns the socket (in `active: :once`
  mode), generates command tags, keeps a table of pending commands and runs
  the incremental `ExImap.Parser` over received bytes. Commands may be
  issued concurrently from several processes; they are pipelined.

  ## Connecting

      {:ok, c} = ExImap.Client.start_link(host: "imap.example.com", port: 993, tls: true)
      :ok = ExImap.Client.login(c, "user", "pass")

  Options for `start_link/1` / `start/1`:

    * `:host` (required), `:port` (default 993 with `tls: true`, else 143)
    * `:tls` - `true` for implicit TLS, `:starttls` to upgrade a plain
      connection with STARTTLS, `false` (default) for plain TCP
    * `:ssl_opts` - extra `:ssl` options (default verifies the peer with the
      OS CA store and checks the hostname)
    * `:connect_timeout` (default 30s), `:timeout` default command timeout
      (default 60s; per-call `timeout:` overrides)
    * `:subscriber` - pid that receives unilateral data (see below)
    * `:idle_restart` - how long an IDLE runs before it is transparently
      restarted (default 28 minutes; RFC 2177 servers may drop at 30)
    * `:idle_restart_timeout` - how long the server may take to answer each
      step of such a restart (default 30s). After that the connection counts
      as dead and closes with reason `:idle_timeout`
    * `:keepalive` - TCP keepalive: `true` (default), `false`, or times in
      seconds such as `[idle: 30, interval: 10, count: 3]` (the defaults)
    * `:debug` - log raw protocol traffic via `Logger.debug/1`
    * `:name` - GenServer name

  The greeting is read, STARTTLS performed and the initial capabilities
  fetched before `start_link/1` returns.

  ## Unilateral data

  Server data not consumed by a pending command is sent to the subscriber
  as `{:ex_imap, client_pid, event}` where `event` is one of:

    * `{:exists, n}`, `{:recent, n}`, `{:expunge, seq}`
    * `{:fetch, %ExImap.Message{}}` (e.g. flag changes)
    * `{:vanished, earlier?, %ExImap.NumSet{}}` (QRESYNC)
    * `{:flags, flags}`, `{:status_data, %ExImap.StatusData{}}`
    * `{:metadata, mailbox, entry_names}` - unsolicited METADATA entry list
    * `{:notificationoverflow}` - NOTIFICATIONOVERFLOW (NOTIFY disabled)
    * `{:alert, text}`, `{:bye, text}`, `{:status, type, code, text}`
    * `{:closed, reason}` when the connection goes away

  `EXPUNGE` responses are claimed by a running `expunge/2`; FETCH responses
  by a running FETCH/STORE whose number set matches.

  ## Results

  Commands return `:ok`, `{:ok, result}` or `{:error, reason}` where
  `reason` is an `%ExImap.Error{}` for NO/BAD responses, `:closed` when the
  connection was lost, `:idling` if IDLE is active, etc.
  """

  use GenServer
  require Logger

  alias ExImap.{
    AppendData,
    CopyData,
    Dates,
    Encoder,
    Error,
    Fetch,
    GetACLData,
    GetMetadataData,
    GetMetadataDepth,
    GetMetadataOptions,
    Keepalive,
    Message,
    MyRightsData,
    Notify,
    NumSet,
    Parser,
    QuotaData,
    RightSet,
    SASL,
    Search,
    SearchData,
    SelectData,
    Sort,
    Thread,
    UTF7
  }

  @default_timeout 60_000
  @default_idle_restart :timer.minutes(28)
  @default_idle_restart_timeout :timer.seconds(30)

  @imap4rev2_caps ~w(NAMESPACE UNSELECT UIDPLUS ESEARCH SEARCHRES ENABLE IDLE SASL-IR
                     LIST-EXTENDED LIST-STATUS MOVE LITERAL- STATUS=SIZE CHILDREN)

  @type client :: GenServer.server()
  @typedoc """
  A message set. `:searchres` is the result saved by the last
  `search(c, criteria, return: [:save])` (RFC 5182).
  """
  @type set ::
          NumSet.t()
          | integer
          | Range.t()
          | [integer | Range.t()]
          | String.t()
          | :all
          | :searchres

  # ===========================================================================
  # Lifecycle

  @doc "Connects and links. See the module docs for options."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, gen_opts(opts))

  @doc "Connects without linking."
  @spec start(keyword) :: GenServer.on_start()
  def start(opts), do: GenServer.start(__MODULE__, opts, gen_opts(opts))

  defp gen_opts(opts) do
    t = Keyword.get(opts, :connect_timeout, 30_000) + 5_000
    [timeout: t] ++ if(n = opts[:name], do: [name: n], else: [])
  end

  @doc "Closes the connection immediately without LOGOUT."
  @spec close(client) :: :ok
  def close(c), do: GenServer.stop(c, :normal)

  # ===========================================================================
  # Introspection

  @doc "Current capabilities (upper-cased strings)."
  @spec capabilities(client) :: [String.t()]
  def capabilities(c), do: GenServer.call(c, :capabilities)

  @doc """
  True if the server supports `cap`. Capabilities implied by IMAP4rev2 (and
  LITERAL+ implying LITERAL-, QRESYNC implying CONDSTORE) are honoured.
  """
  @spec has_cap?(client, String.t()) :: boolean
  def has_cap?(c, cap), do: GenServer.call(c, {:has_cap, String.upcase(cap)})

  @doc "Connection state: `:not_authenticated | :authenticated | :selected | :logout`."
  @spec state(client) :: atom
  def state(c), do: GenServer.call(c, :conn_state)

  @doc "The selected mailbox (name, read_only, num_messages, ...) or nil."
  @spec mailbox(client) :: map | nil
  def mailbox(c), do: GenServer.call(c, :mailbox)

  @doc "Sets (or clears with nil) the process receiving unilateral data."
  @spec subscribe(client, pid | nil) :: :ok
  def subscribe(c, pid), do: GenServer.call(c, {:subscribe, pid})

  # ===========================================================================
  # Any state

  @doc "CAPABILITY. Refreshes and returns the capability list."
  def capability(c, opts \\ []), do: cmd(c, :capability, nil, opts)

  @doc "NOOP. Unilateral data received meanwhile goes to the subscriber."
  def noop(c, opts \\ []), do: cmd(c, :noop, nil, opts)

  @doc "LOGOUT. The client process stops afterwards."
  def logout(c, opts \\ []), do: cmd(c, :logout, nil, opts)

  @doc """
  Waits for the server's initial greeting. The greeting is already read
  before `start_link/1` and `start/1` return, so this is `:ok` for a live
  client (it exists for parity with go-imap's `WaitGreeting`).
  """
  @spec wait_greeting(client, keyword) :: :ok
  def wait_greeting(c, opts \\ []),
    do: GenServer.call(c, :wait_greeting, Keyword.get(opts, :timeout, @default_timeout))

  @doc """
  Blocks until the client/connection closes. Returns `:ok` (including when the
  client is already stopped), or `{:error, :timeout}` after `:timeout`
  milliseconds (default `:infinity`).
  """
  @spec await_closed(client, keyword) :: :ok | {:error, :timeout}
  def await_closed(c, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, :infinity)
    ref = Process.monitor(c)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end

  @doc "ID (RFC 2971). Pass a map of fields, or nil. Returns the server's map or nil."
  def id(c, fields \\ nil, opts \\ []), do: cmd(c, :id, fields, opts)

  @doc "ENABLE (RFC 5161). Returns the list of capabilities the server enabled."
  def enable(c, caps, opts \\ []), do: cmd(c, :enable, List.wrap(caps), opts)

  @doc """
  NOTIFY (RFC 5465). Pass `nil` (or an empty item list) for `NOTIFY NONE`, or
  an `%ExImap.NotifyOptions{}`/keyword/map with `status:` and `items:` (each an
  `%ExImap.NotifyItem{}`/keyword/map). Unsolicited `NOTIFICATIONOVERFLOW`
  responses are delivered to the subscriber as `{:notificationoverflow}`.
  """
  def notify(c, options \\ nil, opts \\ []), do: cmd(c, :notify, options, opts)

  # ===========================================================================
  # Not authenticated

  @doc "LOGIN."
  def login(c, user, pass, opts \\ []), do: cmd(c, :login, {user, pass}, opts)

  @doc """
  AUTHENTICATE with a SASL mechanism, e.g.
  `authenticate(c, ExImap.SASL.plain("user", "pass"))` or
  `ExImap.SASL.xoauth2(email, token)`. Uses SASL-IR when available.
  """
  def authenticate(c, %SASL{} = mech, opts \\ []), do: cmd(c, :authenticate, mech, opts)

  @doc "UNAUTHENTICATE (RFC 8437), returning to the not-authenticated state."
  def unauthenticate(c, opts \\ []), do: cmd(c, :unauthenticate, nil, opts)

  # ===========================================================================
  # Authenticated

  @doc """
  SELECT a mailbox. Options:

    * `read_only: true` - use EXAMINE
    * `condstore: true` - request CONDSTORE (`HIGHESTMODSEQ`)
    * `qresync: {uid_validity, modseq}` or `{uid_validity, modseq, known_uids}`
      (requires `enable(c, "QRESYNC")`)
  """
  def select(c, mailbox, opts \\ []), do: cmd(c, :select, {mailbox, opts}, opts)

  @doc "EXAMINE (read-only SELECT)."
  def examine(c, mailbox, opts \\ []), do: select(c, mailbox, Keyword.put(opts, :read_only, true))

  @doc "UNSELECT (RFC 3691)."
  def unselect(c, opts \\ []), do: cmd(c, :unselect, nil, opts)

  @doc "CLOSE (expunges `\\\\Deleted` messages and deselects)."
  def close_mailbox(c, opts \\ []), do: cmd(c, :close, nil, opts)

  @doc "CLOSE, the `UnselectAndExpunge` alias (expunges and deselects)."
  def unselect_and_expunge(c, opts \\ []), do: close_mailbox(c, opts)

  @doc "CREATE. `special_use: [\"\\\\Drafts\"]` uses CREATE-SPECIAL-USE."
  def create(c, mailbox, opts \\ []), do: cmd(c, :create, {mailbox, opts}, opts)

  @doc "DELETE."
  def delete(c, mailbox, opts \\ []), do: cmd(c, :delete, mailbox, opts)

  @doc "RENAME."
  def rename(c, from, to, opts \\ []), do: cmd(c, :rename, {from, to}, opts)

  @doc "SUBSCRIBE."
  def subscribe_mailbox(c, mailbox, opts \\ []), do: cmd(c, :subscribe, mailbox, opts)

  @doc "UNSUBSCRIBE."
  def unsubscribe_mailbox(c, mailbox, opts \\ []), do: cmd(c, :unsubscribe, mailbox, opts)

  @doc """
  LIST. `pattern` may be a string or a list of patterns (LIST-EXTENDED).
  Options:

    * `select: [:subscribed, :remote, :recursive_match, :special_use]`
    * `return: [:subscribed, :children, :special_use, {:status, items}]`
      (`{:status, items}` needs LIST-STATUS; items as in `status/3`)
  """
  def list(c, ref \\ "", pattern \\ "*", opts \\ []),
    do: cmd(c, :list, {ref, pattern, opts}, opts)

  @doc """
  GETACL (RFC 4314). Returns `{:ok, %ExImap.GetACLData{}}` with a map of
  rights identifiers to right sets.
  """
  def get_acl(c, mailbox, opts \\ []), do: cmd(c, :getacl, mailbox, opts)

  @doc """
  SETACL (RFC 4314). `modification` is `:replace`, `:add` or `:remove`; see
  `ExImap.RightSet`.
  """
  def set_acl(c, mailbox, identifier, modification, rights, opts \\ []),
    do: cmd(c, :setacl, {mailbox, identifier, modification, rights}, opts)

  @doc "MYRIGHTS (RFC 4314). Returns `{:ok, %ExImap.MyRightsData{}}`."
  def my_rights(c, mailbox, opts \\ []), do: cmd(c, :myrights, mailbox, opts)

  @doc "GETQUOTA (RFC 9208). Returns `{:ok, %ExImap.QuotaData{}}`."
  def get_quota(c, root, opts \\ []), do: cmd(c, :getquota, root, opts)

  @doc """
  GETQUOTAROOT (RFC 9208). Returns `{:ok, [%ExImap.QuotaData{}]}` for the
  roots reported by the server.
  """
  def get_quota_root(c, mailbox, opts \\ []), do: cmd(c, :getquotaroot, mailbox, opts)

  @doc """
  SETQUOTA (RFC 9208). `limits` is a map or list of `{resource, limit}` pairs,
  e.g. `%{"STORAGE" => 1024}` or `%{storage: 1024}`.
  """
  def set_quota(c, root, limits, opts \\ []),
    do: cmd(c, :setquota, {root, limits}, opts)

  @doc """
  GETMETADATA (RFC 5464). `entries` is a list of metadata entry names.
  Options: `max_size:` and `depth:` (`0`, `1`, `:infinity`/`-1`), plus
  `:timeout`; see `ExImap.GetMetadataOptions` and `ExImap.GetMetadataDepth`.
  Returns `{:ok, %ExImap.GetMetadataData{}}`.
  """
  def get_metadata(c, mailbox, entries, opts \\ []),
    do: cmd(c, :getmetadata, {mailbox, entries, opts}, opts)

  @doc """
  SETMETADATA (RFC 5464). `entries` maps metadata entry names to string values;
  a `nil` value removes the entry.
  """
  def set_metadata(c, mailbox, entries, opts \\ []),
    do: cmd(c, :setmetadata, {mailbox, entries}, opts)

  @doc "NAMESPACE (RFC 2342)."
  def namespace(c, opts \\ []), do: cmd(c, :namespace, nil, opts)

  @doc """
  STATUS. `items` from `:messages, :uid_next, :uid_validity, :unseen,
  :deleted, :size, :recent, :highest_modseq, :append_limit`.
  """
  def status(c, mailbox, items \\ [:messages, :uid_next, :uid_validity, :unseen], opts \\ []),
    do: cmd(c, :status, {mailbox, items}, opts)

  @doc """
  APPEND a message. Options: `flags: [...]`, `internal_date: DateTime`.
  Returns `{:ok, %ExImap.AppendData{}}` (uid fields set with UIDPLUS).
  The message is sent as a literal (synchronising unless LITERAL+/LITERAL-
  allow otherwise).
  """
  def append(c, mailbox, message, opts \\ []),
    do: cmd(c, :append, {mailbox, IO.iodata_to_binary(message), opts}, opts)

  @doc """
  IDLE. Returns `:ok` once the server accepted IDLE; unilateral data then
  flows to the subscriber until `idle_done/1`. IDLE is transparently
  restarted every `:idle_restart` (default 28 min). Other commands return
  `{:error, :idling}` while IDLE is active.
  """
  def idle(c, opts \\ []), do: cmd(c, :idle, nil, opts)

  @doc "Stops IDLE (sends DONE and waits for the tagged OK)."
  def idle_done(c, opts \\ []),
    do: GenServer.call(c, :idle_done, Keyword.get(opts, :timeout, @default_timeout))

  # ===========================================================================
  # Selected

  @doc """
  FETCH by sequence numbers. `items` are described in `ExImap.Fetch`.
  Options: `changed_since: modseq` (CONDSTORE), `vanished: true` (QRESYNC,
  UID FETCH only). Returns `{:ok, [%ExImap.Message{}]}`.
  """
  def fetch(c, set, items, opts \\ []), do: cmd(c, :fetch, {false, set, items, opts}, opts)

  @doc "UID FETCH. See `fetch/4`. With `vanished: true` returns `{:ok, msgs, vanished_set}`."
  def uid_fetch(c, set, items, opts \\ []), do: cmd(c, :fetch, {true, set, items, opts}, opts)

  @doc """
  STORE flags. `op` is `:add`, `:remove` or `:set`. Options:
  `silent: true` (`.SILENT`), `unchanged_since: modseq` (CONDSTORE).
  Returns `{:ok, msgs}`; with `unchanged_since:` returns
  `{:ok, msgs, modified_set_or_nil}`.
  """
  def store(c, set, op, flags, opts \\ []),
    do: cmd(c, :store, {false, set, op, flags, opts}, opts)

  @doc "UID STORE. See `store/5`."
  def uid_store(c, set, op, flags, opts \\ []),
    do: cmd(c, :store, {true, set, op, flags, opts}, opts)

  @doc "SEARCH. See `ExImap.Search` for criteria and options. Returns `{:ok, %ExImap.SearchData{}}`."
  def search(c, criteria, opts \\ []), do: cmd(c, :search, {false, criteria, opts}, opts)

  @doc "UID SEARCH. See `search/3`."
  def uid_search(c, criteria, opts \\ []), do: cmd(c, :search, {true, criteria, opts}, opts)

  @doc """
  SORT (RFC 5256). `criteria` is a list of sort keys/criteria (see
  `ExImap.Sort`). The search criteria are passed in `opts[:search]` (or other
  search keys directly in `opts`). Returns `{:ok, [integer]}`.
  """
  def sort(c, criteria, opts \\ []), do: cmd(c, :sort, {false, criteria, opts}, opts)

  @doc "UID SORT. See `sort/3`."
  def uid_sort(c, criteria, opts \\ []), do: cmd(c, :sort, {true, criteria, opts}, opts)

  @doc """
  THREAD (RFC 5256). `algorithm` is `:orderedsubject` or `:references` (or the
  string form). Search criteria are passed in `opts[:search]` (or directly in
  `opts`). Returns `{:ok, [%ExImap.ThreadData{}]}`.
  """
  def thread(c, algorithm, opts \\ []), do: cmd(c, :thread, {false, algorithm, opts}, opts)

  @doc "UID THREAD. See `thread/3`."
  def uid_thread(c, algorithm, opts \\ []), do: cmd(c, :thread, {true, algorithm, opts}, opts)

  @doc "COPY. Returns `{:ok, %ExImap.CopyData{} | nil}`."
  def copy(c, set, mailbox, opts \\ []), do: cmd(c, :copy, {false, set, mailbox}, opts)

  @doc "UID COPY."
  def uid_copy(c, set, mailbox, opts \\ []), do: cmd(c, :copy, {true, set, mailbox}, opts)

  @doc """
  MOVE (RFC 6851). Without the MOVE capability falls back to COPY +
  STORE `\\\\Deleted` + (UID) EXPUNGE, like go-imap.
  """
  def move(c, set, mailbox, opts \\ []), do: do_move(c, false, set, mailbox, opts)

  @doc "UID MOVE. See `move/4`."
  def uid_move(c, set, mailbox, opts \\ []), do: do_move(c, true, set, mailbox, opts)

  defp do_move(c, uid?, set, mailbox, opts) do
    if has_cap?(c, "MOVE") do
      cmd(c, :move, {uid?, set, mailbox}, opts)
    else
      kind = if uid?, do: :uid_expunge, else: :expunge

      with {:ok, data} <- cmd(c, :copy, {uid?, set, mailbox}, opts),
           {:ok, _} <- cmd(c, :store, {uid?, set, :add, ["\\Deleted"], [silent: true]}, opts),
           {:ok, _} <- expunge_after_move(c, kind, uid?, set, opts) do
        {:ok, data}
      end
    end
  end

  defp expunge_after_move(c, :uid_expunge, true, set, opts) do
    if has_cap?(c, "UIDPLUS"), do: cmd(c, :expunge, set, opts), else: cmd(c, :expunge, nil, opts)
  end

  defp expunge_after_move(c, _, _, _, opts), do: cmd(c, :expunge, nil, opts)

  @doc """
  EXPUNGE. Returns `{:ok, [seq]}` with the expunged sequence numbers (in the
  order received; each is relative to the mailbox at that moment).
  """
  def expunge(c, opts \\ []), do: cmd(c, :expunge, nil, opts)

  @doc """
  UID EXPUNGE (UIDPLUS). Returns `{:ok, [seq]}`, or `{:ok, %NumSet{}}` of
  UIDs when the server answers with VANISHED (QRESYNC enabled).
  """
  def uid_expunge(c, set, opts \\ []), do: cmd(c, :expunge, set, opts)

  defp cmd(c, kind, args, opts),
    do: GenServer.call(c, {:cmd, kind, args}, Keyword.get(opts || [], :timeout, @default_timeout))

  # ===========================================================================
  # GenServer

  defstruct [
    :socket,
    :transport,
    :subscriber,
    :idle,
    :blocked,
    buf: "",
    scan: 0,
    tag_n: 0,
    caps: MapSet.new(),
    enabled: MapSet.new(),
    conn_state: :not_authenticated,
    mailbox: nil,
    pending: [],
    outbox: :queue.new(),
    caps_pending: nil,
    opts: []
  ]

  @impl true
  def init(opts) do
    host = Keyword.fetch!(opts, :host)
    tls = Keyword.get(opts, :tls, false)
    port = Keyword.get(opts, :port, if(tls == true, do: 993, else: 143))
    timeout = Keyword.get(opts, :connect_timeout, 30_000)

    st = %__MODULE__{subscriber: opts[:subscriber], opts: opts}
    host_cl = if is_binary(host), do: String.to_charlist(host), else: host

    with {:ok, st} <- connect(st, host_cl, port, tls, timeout),
         {:ok, st} <- read_greeting(st, timeout),
         {:ok, st} <- maybe_starttls(st, tls, host_cl, timeout),
         {:ok, st} <- ensure_caps(st, timeout) do
      :ok = setopts(st, active: :once)
      {:ok, st}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp connect(st, host, port, true, timeout) do
    case :ssl.connect(host, port, ssl_opts(st, host) ++ keepalive_opts(st), timeout) do
      {:ok, s} -> {:ok, %{st | socket: s, transport: :ssl}}
      err -> err
    end
  end

  defp connect(st, host, port, _plain_or_starttls, timeout) do
    case :gen_tcp.connect(
           host,
           port,
           [:binary, active: false, packet: :raw, nodelay: true] ++ keepalive_opts(st),
           timeout
         ) do
      {:ok, s} -> {:ok, %{st | socket: s, transport: :gen_tcp}}
      err -> err
    end
  end

  defp keepalive_opts(st), do: st.opts |> Keyword.get(:keepalive, true) |> Keepalive.socket_opts()

  defp ssl_opts(st, host) do
    base =
      if is_list(host) and :inet.parse_address(host) == {:error, :einval} do
        [server_name_indication: host]
      else
        []
      end

    defaults =
      [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
        alpn_advertised_protocols: ["imap"]
      ] ++ base

    [:binary, active: false] ++ Keyword.merge(defaults, Keyword.get(st.opts, :ssl_opts, []))
  end

  defp read_greeting(st, timeout) do
    case recv_response(st, timeout) do
      {:ok, {:untagged, {:status, :ok, code, _}}, st} ->
        {:ok, %{apply_code(st, code) | conn_state: :not_authenticated}}

      {:ok, {:untagged, {:status, :preauth, code, _}}, st} ->
        {:ok, %{apply_code(st, code) | conn_state: :authenticated}}

      {:ok, {:untagged, {:status, type, code, text}}, _st} ->
        {:error, %Error{type: type, code: code, text: text}}

      {:ok, other, _} ->
        {:error, {:unexpected_greeting, other}}

      err ->
        err
    end
  end

  defp maybe_starttls(st, :starttls, host, timeout) do
    if st.conn_state != :not_authenticated do
      {:error, :preauth_on_unencrypted_connection}
    else
      tag = "S1"
      :ok = sync_send(st, tag <> " STARTTLS\r\n")

      with {:ok, st} <- sync_until_tagged(st, tag, timeout),
           {:ok, ssl} <- :ssl.connect(st.socket, ssl_opts(st, host), timeout) do
        # Any capabilities learned before TLS must be discarded.
        {:ok, %{st | socket: ssl, transport: :ssl, caps: MapSet.new(), buf: "", scan: 0}}
      end
    end
  end

  defp maybe_starttls(st, _, _, _), do: {:ok, st}

  defp ensure_caps(st, timeout) do
    if MapSet.size(st.caps) > 0 do
      {:ok, st}
    else
      :ok = sync_send(st, "C0 CAPABILITY\r\n")
      sync_until_tagged(st, "C0", timeout)
    end
  end

  # Synchronous helpers used only during init (socket in passive mode).
  defp sync_send(st, data) do
    debug(st, "C", data)
    st.transport.send(st.socket, data)
  end

  defp sync_until_tagged(st, tag, timeout) do
    case recv_response(st, timeout) do
      {:ok, {:tagged, ^tag, :ok, code, _}, st} ->
        {:ok, apply_code(st, code)}

      {:ok, {:tagged, ^tag, type, code, text}, _} ->
        {:error, %Error{type: type, code: code, text: text}}

      {:ok, {:untagged, {:capability, caps}}, st} ->
        sync_until_tagged(%{st | caps: MapSet.new(caps)}, tag, timeout)

      {:ok, {:untagged, {:status, _, code, _}}, st} ->
        sync_until_tagged(apply_code(st, code), tag, timeout)

      {:ok, _other, st} ->
        sync_until_tagged(st, tag, timeout)

      err ->
        err
    end
  end

  defp recv_response(st, timeout) do
    case Parser.frame(st.buf, st.scan) do
      {:ok, frame, rest} ->
        debug(st, "S", frame)

        case Parser.parse(frame) do
          {:ok, resp} -> {:ok, resp, %{st | buf: rest, scan: 0}}
          {:error, reason} -> {:error, {:parse_error, reason}}
        end

      {:more, pos} ->
        case st.transport.recv(st.socket, 0, timeout) do
          {:ok, data} -> recv_response(%{st | buf: st.buf <> data, scan: pos}, timeout)
          err -> err
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Calls

  @impl true
  def handle_call(:capabilities, _from, st), do: {:reply, MapSet.to_list(st.caps), st}
  def handle_call({:has_cap, cap}, _from, st), do: {:reply, has?(st, cap), st}
  def handle_call(:conn_state, _from, st), do: {:reply, st.conn_state, st}
  def handle_call(:mailbox, _from, st), do: {:reply, st.mailbox, st}
  def handle_call(:wait_greeting, _from, st), do: {:reply, :ok, st}
  def handle_call({:subscribe, pid}, _from, st), do: {:reply, :ok, %{st | subscriber: pid}}

  def handle_call(:idle_done, from, st) do
    case st.idle do
      nil ->
        {:reply, {:error, :not_idling}, st}

      %{phase: :idling} = idle ->
        cancel_idle_timer(idle)
        st = send_data(st, "DONE\r\n")
        {:noreply, %{st | idle: %{idle | phase: :stopping, stop_from: from}}}

      %{phase: phase} = idle when phase in [:starting, :restarting, :stopping] ->
        # :starting - DONE is sent as soon as the continuation arrives.
        # :restarting - DONE already sent; do not re-issue IDLE.
        {:noreply, %{st | idle: %{idle | stop_from: from, phase: stop_phase(phase)}}}
    end
  end

  def handle_call({:cmd, _kind, _args}, _from, %{idle: idle} = st) when idle != nil do
    {:reply, {:error, :idling}, st}
  end

  def handle_call({:cmd, kind, args}, from, st) do
    {:noreply, submit(st, kind, args, from)}
  end

  defp stop_phase(:starting), do: :starting
  defp stop_phase(_), do: :stopping

  # ---------------------------------------------------------------------------
  # Submitting and writing commands

  defp submit(st, kind, args, from) do
    tag = "T#{st.tag_n + 1}"

    cmd = %{
      tag: tag,
      kind: kind,
      args: args,
      from: from,
      acc: init_acc(kind, args),
      segments: [],
      sasl_started: false
    }

    st = %{st | tag_n: st.tag_n + 1}

    if st.blocked != nil or st.caps_pending != nil do
      %{st | outbox: :queue.in(cmd, st.outbox)}
    else
      start_command(st, cmd)
    end
  end

  defp start_command(st, cmd) do
    ctx = %{utf8: utf8?(st), caps: st.caps, st: st}

    try do
      parts = [cmd.tag, " ", encode(cmd.kind, cmd.args, ctx), "\r\n"]
      cmd = %{cmd | args: parse_set(cmd.kind, cmd.args), segments: Encoder.segments(parts)}
      st = %{st | pending: st.pending ++ [cmd]}

      st =
        case cmd.kind do
          :idle -> %{st | idle: new_idle(cmd.from)}
          _ -> st
        end

      write_segments(st, cmd.tag)
    rescue
      e in ArgumentError ->
        reply(cmd.from, {:error, {:invalid_argument, Exception.message(e)}})
        st
    end
  end

  # Every FETCH response is compared with the set, so build it only once.
  defp parse_set(kind, args) when kind in [:fetch, :store] and elem(args, 1) != :searchres,
    do: put_elem(args, 1, NumSet.new(elem(args, 1)))

  defp parse_set(_kind, args), do: args

  defp new_idle(from), do: %{phase: :starting, from: from, stop_from: nil, timer: nil}

  # Writes as much of the command as possible; stops at a synchronising literal.
  defp write_segments(st, tag) do
    cmd = find_cmd(st, tag)
    {st, remaining, blocked?} = do_write(st, cmd.segments, [])
    st = update_cmd(st, tag, &%{&1 | segments: remaining})

    cond do
      blocked? -> %{st | blocked: tag}
      cmd.kind in [:authenticate, :idle] -> %{st | blocked: tag}
      true -> flush_outbox(%{st | blocked: nil})
    end
  end

  defp do_write(st, [], acc), do: {send_data(st, Enum.reverse(acc)), [], false}
  defp do_write(st, [b | rest], acc) when is_binary(b), do: do_write(st, rest, [b | acc])

  defp do_write(st, [{:literal, data} | rest], acc) do
    n = byte_size(data)

    if has?(st, "LITERAL+") or (has?(st, "LITERAL-") and n <= 4096) do
      do_write(st, rest, [data, "{#{n}+}\r\n" | acc])
    else
      st = send_data(st, Enum.reverse(["{#{n}}\r\n" | acc]))
      {st, [{:literal_data, data} | rest], true}
    end
  end

  defp flush_outbox(%{blocked: nil, caps_pending: nil, idle: nil} = st) do
    case :queue.out(st.outbox) do
      {{:value, cmd}, q} -> flush_outbox(start_command(%{st | outbox: q}, cmd))
      {:empty, _} -> st
    end
  end

  defp flush_outbox(st), do: st

  defp send_data(st, data) do
    debug(st, "C", data)

    case st.transport.send(st.socket, data) do
      :ok -> st
      {:error, reason} -> send(self(), {:send_error, reason}) && st
    end
  end

  # ---------------------------------------------------------------------------
  # Socket messages

  @impl true
  def handle_info({proto, _sock, data}, st) when proto in [:tcp, :ssl] do
    st = process_buffer(%{st | buf: st.buf <> data})
    if st.socket, do: setopts(st, active: :once)

    case st do
      %{conn_state: :logout, pending: []} -> {:stop, :normal, st}
      _ -> {:noreply, st}
    end
  end

  def handle_info({closed, _sock}, st) when closed in [:tcp_closed, :ssl_closed] do
    {:stop, :normal, shutdown(st, :closed)}
  end

  def handle_info({err, _sock, reason}, st) when err in [:tcp_error, :ssl_error] do
    {:stop, :normal, shutdown(st, {:socket_error, reason})}
  end

  def handle_info({:send_error, reason}, st),
    do: {:stop, :normal, shutdown(st, {:send_error, reason})}

  def handle_info({:idle_restart, tag}, %{idle: %{phase: :idling}} = st) do
    if Enum.any?(st.pending, &(&1.tag == tag)) do
      st = send_data(st, "DONE\r\n")
      {:noreply, start_idle_deadline(%{st | idle: %{st.idle | phase: :restarting}}, tag)}
    else
      {:noreply, st}
    end
  end

  def handle_info({:idle_restart, _}, st), do: {:noreply, st}

  # The server did not answer a restart. A deadline that fired just before the
  # answer arrived is stale: its command is done, or is idling again.
  def handle_info({:idle_deadline, tag}, %{idle: %{phase: phase}} = st) when phase != :idling do
    case find_cmd(st, tag) do
      nil -> {:noreply, st}
      _cmd -> {:stop, :normal, shutdown(st, :idle_timeout)}
    end
  end

  def handle_info({:idle_deadline, _tag}, st), do: {:noreply, st}
  def handle_info(_msg, st), do: {:noreply, st}

  # Crash reports and :sys.get_status/1 must not show passwords or tokens.
  @impl true
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &redact_state/1)
    |> Map.replace_lazy(:message, &redact_message/1)
  end

  defp redact_state(%__MODULE__{} = st) do
    outbox = :queue.filtermap(&{true, redact_cmd(&1)}, st.outbox)
    %{st | pending: Enum.map(st.pending, &redact_cmd/1), outbox: outbox}
  end

  defp redact_state(state), do: state

  defp redact_cmd(%{kind: kind} = cmd) when kind in [:login, :authenticate],
    do: %{cmd | args: :redacted, segments: []}

  defp redact_cmd(cmd), do: cmd

  defp redact_message({:"$gen_call", from, {:cmd, kind, _args}})
       when kind in [:login, :authenticate],
       do: {:"$gen_call", from, {:cmd, kind, :redacted}}

  defp redact_message(message), do: message

  @impl true
  def terminate(_reason, st) do
    if st.socket, do: st.transport.close(st.socket)
    :ok
  end

  defp shutdown(st, reason) do
    for cmd <- st.pending, do: reply(cmd.from, {:error, reason})
    for cmd <- :queue.to_list(st.outbox), do: reply(cmd.from, {:error, reason})
    if st.idle, do: reply(st.idle.stop_from, {:error, reason})
    notify_event(st, {:closed, reason})
    if st.socket, do: st.transport.close(st.socket)
    %{st | socket: nil, pending: [], outbox: :queue.new(), conn_state: :logout}
  end

  defp process_buffer(st) do
    case Parser.frame(st.buf, st.scan) do
      {:more, pos} ->
        %{st | scan: pos}

      {:ok, frame, rest} ->
        debug(st, "S", frame)
        st = %{st | buf: rest, scan: 0}

        st =
          case Parser.parse(frame) do
            {:ok, resp} ->
              handle_response(resp, st)

            {:error, reason} ->
              Logger.warning("ex_imap: skipping unparseable response #{inspect(reason)}")
              st
          end

        if st.socket, do: process_buffer(st), else: st
    end
  end

  # ---------------------------------------------------------------------------
  # Response dispatch

  defp handle_response({:continue, text}, st) do
    case st.blocked && find_cmd(st, st.blocked) do
      nil ->
        Logger.warning("ex_imap: unexpected continuation request #{inspect(text)}")
        st

      %{kind: :idle} = cmd ->
        idle_continued(st, cmd)

      %{kind: :authenticate} = cmd ->
        sasl_continue(st, cmd, text)

      %{segments: [{:literal_data, data} | rest]} = cmd ->
        st = update_cmd(st, cmd.tag, &%{&1 | segments: [data | rest]})
        write_segments(st, cmd.tag)

      _ ->
        Logger.warning("ex_imap: unexpected continuation request #{inspect(text)}")
        st
    end
  end

  defp handle_response({:tagged, tag, status, code, text}, st) do
    case find_cmd(st, tag) do
      nil ->
        Logger.warning("ex_imap: tagged response for unknown tag #{tag}")
        st

      cmd ->
        st = %{st | pending: Enum.reject(st.pending, &(&1.tag == tag))}
        st = if st.blocked == tag, do: %{st | blocked: nil}, else: st
        st = if st.caps_pending == tag, do: %{st | caps_pending: nil}, else: st
        st = apply_code(st, code)
        st = complete(st, cmd, status, code, text)
        flush_outbox(st)
    end
  end

  # Sequence numbers are non-zero; go-imap's imapserver (beta.9) emits a
  # spurious "* 0 EXPUNGE" after MOVE, which must not touch our counters.
  defp handle_response({:untagged, {:expunge, 0}}, st), do: st

  defp handle_response({:untagged, data}, st) do
    st = track_state(st, data)

    case claim(st.pending, data, []) do
      {:claimed, pending} -> %{st | pending: pending}
      :unclaimed -> unilateral(st, data)
    end
  end

  defp claim([], _data, _seen), do: :unclaimed

  defp claim([cmd | rest], data, seen) do
    if quota_claim_deferred?(cmd, data, rest) do
      claim(rest, data, [cmd | seen])
    else
      case claim_one(cmd, data) do
        {:ok, cmd} -> {:claimed, Enum.reverse(seen, [cmd | rest])}
        :no -> claim(rest, data, [cmd | seen])
      end
    end
  end

  defp quota_claim_deferred?(
         %{kind: :getquotaroot, acc: %{roots: nil}},
         {:quota, %QuotaData{root: root}},
         rest
       ) do
    Enum.any?(rest, fn
      %{kind: :getquota, args: ^root} -> true
      %{kind: :getquotaroot, acc: %{roots: roots}} when is_list(roots) -> root in roots
      _ -> false
    end)
  end

  defp quota_claim_deferred?(_, _, _), do: false

  # Global state updates from untagged data.
  defp track_state(st, {:capability, caps}), do: %{st | caps: MapSet.new(caps)}

  defp track_state(st, {:status, _, :notificationoverflow, _}) do
    notify_event(st, {:notificationoverflow})
    st
  end

  defp track_state(st, {:status, _, code, _}), do: apply_code(st, code)
  defp track_state(st, {:exists, n}), do: update_mailbox(st, &%{&1 | num_messages: n})

  defp track_state(st, {:expunge, _}),
    do: update_mailbox(st, &%{&1 | num_messages: max((&1.num_messages || 1) - 1, 0)})

  defp track_state(st, {:vanished, false, set}) do
    case NumSet.to_list(set) do
      {:ok, l} ->
        update_mailbox(st, &%{&1 | num_messages: max((&1.num_messages || 0) - length(l), 0)})

      :error ->
        st
    end
  end

  defp track_state(st, {:flags, flags}), do: update_mailbox(st, &%{&1 | flags: flags})
  defp track_state(st, _), do: st

  defp apply_code(st, {:capability, caps}), do: %{st | caps: MapSet.new(caps)}

  defp apply_code(st, :closed) do
    if st.conn_state == :selected, do: %{st | conn_state: :authenticated, mailbox: nil}, else: st
  end

  defp apply_code(st, {:permanentflags, f}), do: update_mailbox(st, &%{&1 | permanent_flags: f})
  defp apply_code(st, _), do: st

  defp update_mailbox(%{mailbox: nil} = st, _f), do: st
  defp update_mailbox(st, f), do: %{st | mailbox: f.(st.mailbox)}

  defp unilateral(st, data) do
    event =
      case data do
        {:exists, _} -> data
        {:recent, _} -> data
        {:expunge, _} -> data
        {:fetch, _} -> data
        {:vanished, _, _} -> data
        {:flags, _} -> data
        {:status_data, _} -> data
        {:list, _} -> data
        {:metadata, mailbox, _entries, [_ | _] = names} -> {:metadata, mailbox, names}
        {:status, :bye, _, text} -> {:bye, text}
        {:status, _, :alert, text} -> {:alert, text}
        {:status, type, code, text} when type in [:no, :bad] -> {:status, type, code, text}
        _ -> nil
      end

    if event, do: notify_event(st, event)
    st
  end

  defp same_mailbox?(a, b) when is_binary(a) and is_binary(b),
    do: a == b or String.upcase(a) == String.upcase(b)

  defp same_mailbox?(_, _), do: false

  defp notify_event(%{subscriber: pid}, event) when is_pid(pid),
    do: send(pid, {:ex_imap, self(), event})

  defp notify_event(_, _), do: :ok

  # ---------------------------------------------------------------------------
  # IDLE

  defp idle_continued(st, cmd) do
    idle = st.idle
    cancel_idle_timer(idle)

    cond do
      idle.stop_from != nil ->
        st = send_data(st, "DONE\r\n")
        reply(idle.from, :ok)
        %{st | idle: %{idle | phase: :stopping, from: nil}}

      true ->
        reply(idle.from, :ok)
        restart = Keyword.get(st.opts, :idle_restart, @default_idle_restart)
        timer = Process.send_after(self(), {:idle_restart, cmd.tag}, restart)
        %{st | idle: %{idle | phase: :idling, from: nil, timer: timer}}
    end
  end

  defp start_idle_deadline(st, tag) do
    timeout = Keyword.get(st.opts, :idle_restart_timeout, @default_idle_restart_timeout)
    timer = Process.send_after(self(), {:idle_deadline, tag}, timeout)
    %{st | idle: %{st.idle | timer: timer}}
  end

  defp cancel_idle_timer(%{timer: t}) when is_reference(t), do: Process.cancel_timer(t)
  defp cancel_idle_timer(_), do: :ok

  defp complete_idle(st, status, code, text) do
    idle = st.idle
    cancel_idle_timer(idle || %{})

    cond do
      idle == nil ->
        st

      status != :ok ->
        err = {:error, %Error{type: status, code: code, text: text}}
        reply(idle.from, err)
        reply(idle.stop_from, err)
        %{st | idle: nil}

      idle.phase == :restarting and idle.stop_from == nil ->
        # Transparent restart: issue a fresh IDLE with no caller waiting.
        tag = "T#{st.tag_n + 1}"

        start_command(%{st | idle: nil}, %{
          tag: tag,
          kind: :idle,
          args: nil,
          from: nil,
          acc: nil,
          segments: [],
          sasl_started: false
        })
        |> Map.update!(:tag_n, &(&1 + 1))
        |> start_idle_deadline(tag)

      true ->
        reply(idle.stop_from, :ok)
        %{st | idle: nil}
    end
  end

  # ---------------------------------------------------------------------------
  # SASL

  defp sasl_continue(st, cmd, text) do
    %SASL{} = mech = cmd.args

    {result, cmd} =
      if not cmd.sasl_started and mech.initial_response != nil and not sasl_ir?(st, mech) do
        # Initial response not sent with the command (no SASL-IR).
        {{:ok, mech.initial_response}, %{cmd | sasl_started: true}}
      else
        challenge =
          case Base.decode64(text) do
            {:ok, c} -> c
            :error -> text
          end

        step = mech.step || fn _ -> {:error, :unexpected_challenge} end
        {step.(challenge), %{cmd | sasl_started: true}}
      end

    st = update_cmd(st, cmd.tag, fn _ -> cmd end)

    case result do
      {:ok, resp} -> send_data(st, [Base.encode64(resp), "\r\n"])
      {:error, _} -> send_data(st, "*\r\n")
    end
  end

  defp sasl_ir?(st, %SASL{initial_response: ir}), do: ir != nil and has?(st, "SASL-IR")

  # ---------------------------------------------------------------------------
  # Command encoding

  defp encode(:capability, _, _), do: "CAPABILITY"
  defp encode(:noop, _, _), do: "NOOP"
  defp encode(:logout, _, _), do: "LOGOUT"
  defp encode(:namespace, _, _), do: "NAMESPACE"
  defp encode(:unselect, _, _), do: "UNSELECT"
  defp encode(:close, _, _), do: "CLOSE"
  defp encode(:idle, _, _), do: "IDLE"
  defp encode(:unauthenticate, _, _), do: "UNAUTHENTICATE"

  defp encode(:login, {u, p}, ctx),
    do: ["LOGIN ", Encoder.string(u, ctx.utf8), " ", Encoder.string(p, ctx.utf8)]

  defp encode(:authenticate, %SASL{mechanism: m} = mech, ctx) do
    if sasl_ir?(ctx.st, mech) do
      ir = if mech.initial_response == "", do: "=", else: Base.encode64(mech.initial_response)
      ["AUTHENTICATE ", m, " ", ir]
    else
      ["AUTHENTICATE ", m]
    end
  end

  defp encode(:enable, caps, _), do: ["ENABLE ", Enum.join(caps, " ")]

  defp encode(:id, nil, _), do: "ID NIL"

  defp encode(:id, fields, _) do
    kv = Enum.flat_map(fields, fn {k, v} -> [Encoder.quoted(to_string(k)), id_value(v)] end)
    ["ID (", Enum.intersperse(kv, " "), ")"]
  end

  defp encode(:select, {mbox, opts}, ctx) do
    name = if opts[:read_only], do: "EXAMINE ", else: "SELECT "

    params =
      cond do
        q = opts[:qresync] ->
          {v, m, known} =
            case q do
              {v, m} -> {v, m, nil}
              {v, m, k} -> {v, m, k}
            end

          k = if known, do: [" ", Encoder.num_set(known)], else: []
          [" (QRESYNC (", Integer.to_string(v), " ", Integer.to_string(m), k, "))"]

        opts[:condstore] ->
          " (CONDSTORE)"

        true ->
          []
      end

    [name, Encoder.mailbox(mbox, ctx.utf8), params]
  end

  defp encode(:create, {mbox, opts}, ctx) do
    use =
      case opts[:special_use] do
        nil -> []
        [] -> []
        l -> [" (USE ", Encoder.flag_list(l), ")"]
      end

    ["CREATE ", Encoder.mailbox(mbox, ctx.utf8), use]
  end

  defp encode(:delete, mbox, ctx), do: ["DELETE ", Encoder.mailbox(mbox, ctx.utf8)]
  defp encode(:subscribe, mbox, ctx), do: ["SUBSCRIBE ", Encoder.mailbox(mbox, ctx.utf8)]
  defp encode(:unsubscribe, mbox, ctx), do: ["UNSUBSCRIBE ", Encoder.mailbox(mbox, ctx.utf8)]

  defp encode(:getacl, mbox, ctx), do: ["GETACL ", Encoder.mailbox(mbox, ctx.utf8)]
  defp encode(:myrights, mbox, ctx), do: ["MYRIGHTS ", Encoder.mailbox(mbox, ctx.utf8)]

  defp encode(:setacl, {mbox, identifier, modification, rights}, ctx) do
    [
      "SETACL ",
      Encoder.mailbox(mbox, ctx.utf8),
      " ",
      Encoder.string(to_string(identifier), ctx.utf8),
      " ",
      Encoder.string(RightSet.format(modification, rights), ctx.utf8)
    ]
  end

  defp encode(:getquota, root, ctx), do: ["GETQUOTA ", Encoder.string(root, ctx.utf8)]
  defp encode(:getquotaroot, mbox, ctx), do: ["GETQUOTAROOT ", Encoder.mailbox(mbox, ctx.utf8)]

  defp encode(:setquota, {root, limits}, ctx) do
    items =
      limits
      |> quota_entries()
      |> Enum.map(fn {typ, limit} ->
        type = quota_type(typ)

        unless is_integer(limit) do
          raise ArgumentError, "invalid quota limit #{inspect(limit)}"
        end

        [type, " ", Integer.to_string(limit)]
      end)
      |> Enum.sort_by(&IO.iodata_to_binary/1)
      |> Encoder.join()

    ["SETQUOTA ", Encoder.string(root, ctx.utf8), " (", items, ")"]
  end

  defp encode(:getmetadata, {mbox, entries, opts}, ctx) do
    o = GetMetadataOptions.new(opts)

    max_part =
      if o.max_size == nil do
        []
      else
        n = o.max_size

        unless is_integer(n) and n >= 0 do
          raise ArgumentError, "invalid GETMETADATA MAXSIZE #{inspect(n)}"
        end

        [["MAXSIZE ", Integer.to_string(n)]]
      end

    depth_str = GetMetadataDepth.format(o.depth)

    depth_part =
      if depth_str == "0", do: [], else: [["DEPTH ", depth_str]]

    opt_list = max_part ++ depth_part
    opt_part = if opt_list == [], do: [], else: [" (", Encoder.join(opt_list), ")"]

    entry_parts =
      entries
      |> List.wrap()
      |> Enum.map(&Encoder.string(metadata_name(&1), ctx.utf8))

    [
      "GETMETADATA ",
      Encoder.mailbox(mbox, ctx.utf8),
      opt_part,
      " (",
      Encoder.join(entry_parts),
      ")"
    ]
  end

  defp encode(:setmetadata, {mbox, entries}, ctx) do
    parts =
      entries
      |> metadata_entries()
      |> Enum.map(fn {name, value} ->
        [
          Encoder.string(metadata_name(name), ctx.utf8),
          " ",
          metadata_value(value, ctx.utf8)
        ]
      end)
      |> Encoder.join()

    ["SETMETADATA ", Encoder.mailbox(mbox, ctx.utf8), " (", parts, ")"]
  end

  defp encode(:sort, {uid?, criteria, opts}, ctx) do
    [
      uid_prefix(uid?),
      "SORT (",
      Sort.encode_criteria(criteria),
      ") UTF-8 ",
      Search.key(search_criteria_from_opts(opts), ctx.utf8)
    ]
  end

  defp encode(:thread, {uid?, algorithm, opts}, ctx) do
    [
      uid_prefix(uid?),
      "THREAD ",
      Thread.algorithm(algorithm),
      " UTF-8 ",
      Search.key(search_criteria_from_opts(opts), ctx.utf8)
    ]
  end

  defp encode(:notify, options, ctx), do: Notify.encode(options, ctx.utf8)

  defp encode(:rename, {a, b}, ctx),
    do: ["RENAME ", Encoder.mailbox(a, ctx.utf8), " ", Encoder.mailbox(b, ctx.utf8)]

  defp encode(:list, {ref, pattern, opts}, ctx) do
    sel =
      case opts[:select] do
        nil -> []
        [] -> []
        l -> ["(", l |> Enum.map(&list_opt/1) |> Enum.join(" "), ") "]
      end

    pat =
      case pattern do
        l when is_list(l) -> ["(", l |> Enum.map(&list_mailbox(&1, ctx)) |> Encoder.join(), ")"]
        p -> list_mailbox(p, ctx)
      end

    ret =
      case opts[:return] do
        nil ->
          []

        [] ->
          []

        l ->
          items =
            Enum.map(l, fn
              {:status, items} -> ["STATUS ", status_items(items)]
              a -> list_opt(a)
            end)

          [" RETURN (", Encoder.join(items), ")"]
      end

    ["LIST ", sel, list_mailbox(ref, ctx), " ", pat, ret]
  end

  defp encode(:status, {mbox, items}, ctx),
    do: ["STATUS ", Encoder.mailbox(mbox, ctx.utf8), " ", status_items(items)]

  defp encode(:append, {mbox, data, opts}, ctx) do
    flags =
      case opts[:flags] do
        nil -> []
        l -> [Encoder.flag_list(l), " "]
      end

    date =
      case opts[:internal_date] do
        nil -> []
        d -> [Encoder.quoted(Dates.format_date_time(d)), " "]
      end

    ["APPEND ", Encoder.mailbox(mbox, ctx.utf8), " ", flags, date, {:literal, data}]
  end

  defp encode(:fetch, {uid?, set, items, opts}, _ctx) do
    mods =
      case {opts[:changed_since], opts[:vanished]} do
        {nil, _} -> []
        {n, true} -> [" (CHANGEDSINCE ", Integer.to_string(n), " VANISHED)"]
        {n, _} -> [" (CHANGEDSINCE ", Integer.to_string(n), ")"]
      end

    [uid_prefix(uid?), "FETCH ", Encoder.num_set(set), " ", Fetch.encode_items(items, uid?), mods]
  end

  defp encode(:store, {uid?, set, op, flags, opts}, _ctx) do
    unchanged =
      case opts[:unchanged_since] do
        nil -> []
        n -> ["(UNCHANGEDSINCE ", Integer.to_string(n), ") "]
      end

    sign =
      case op do
        :add -> "+"
        :remove -> "-"
        :set -> ""
      end

    silent = if opts[:silent], do: ".SILENT", else: ""

    [
      uid_prefix(uid?),
      "STORE ",
      Encoder.num_set(set),
      " ",
      unchanged,
      sign,
      "FLAGS",
      silent,
      " ",
      Encoder.flag_list(List.wrap(flags))
    ]
  end

  defp encode(:search, {uid?, criteria, opts}, ctx),
    do: [uid_prefix(uid?), "SEARCH ", Search.encode(criteria, opts, ctx.utf8)]

  defp encode(:copy, {uid?, set, mbox}, ctx),
    do: [uid_prefix(uid?), "COPY ", Encoder.num_set(set), " ", Encoder.mailbox(mbox, ctx.utf8)]

  defp encode(:move, {uid?, set, mbox}, ctx),
    do: [uid_prefix(uid?), "MOVE ", Encoder.num_set(set), " ", Encoder.mailbox(mbox, ctx.utf8)]

  defp encode(:expunge, nil, _), do: "EXPUNGE"
  defp encode(:expunge, set, _), do: ["UID EXPUNGE ", Encoder.num_set(set)]

  defp uid_prefix(true), do: "UID "
  defp uid_prefix(false), do: ""

  defp id_value(nil), do: "NIL"
  defp id_value(v), do: Encoder.quoted(to_string(v))

  defp list_mailbox(name, ctx) do
    encoded =
      cond do
        String.upcase(name) == "INBOX" -> "INBOX"
        ctx.utf8 -> UTF7.escape(name)
        true -> UTF7.encode(name)
      end

    Encoder.string(encoded, ctx.utf8)
  end

  defp list_opt(a), do: a |> Atom.to_string() |> String.replace("_", "-") |> String.upcase()

  defp quota_entries(limits) when is_map(limits), do: Map.to_list(limits)

  defp quota_entries(limits) when is_list(limits) do
    Enum.map(limits, fn
      {typ, limit} -> {typ, limit}
      other -> raise ArgumentError, "invalid quota limit entry #{inspect(other)}"
    end)
  end

  defp quota_entries(other), do: raise(ArgumentError, "invalid quota limits #{inspect(other)}")

  defp quota_type(typ) when is_atom(typ),
    do: typ |> Atom.to_string() |> String.replace("_", "-") |> String.upcase()

  defp quota_type(typ) when is_binary(typ) do
    if Encoder.atom?(typ),
      do: typ,
      else: raise(ArgumentError, "invalid quota resource #{inspect(typ)}")
  end

  defp quota_type(other), do: raise(ArgumentError, "invalid quota resource #{inspect(other)}")

  defp metadata_entries(entries) when is_map(entries) do
    entries
    |> Map.to_list()
    |> Enum.sort_by(fn {name, _} -> metadata_name(name) end)
  end

  defp metadata_entries(entries) when is_list(entries) do
    Enum.map(entries, fn
      {name, value} -> {name, value}
      other -> raise ArgumentError, "invalid metadata entry #{inspect(other)}"
    end)
  end

  defp metadata_entries(other),
    do: raise(ArgumentError, "invalid metadata entries #{inspect(other)}")

  defp metadata_name(name) when is_binary(name), do: name
  defp metadata_name(name) when is_atom(name), do: Atom.to_string(name)

  defp metadata_name(other),
    do: raise(ArgumentError, "invalid metadata entry name #{inspect(other)}")

  defp metadata_value(nil, _utf8?), do: "NIL"
  defp metadata_value(value, utf8?) when is_binary(value), do: Encoder.string(value, utf8?)

  defp metadata_value(value, _utf8?),
    do: raise(ArgumentError, "invalid metadata value #{inspect(value)}")

  defp search_criteria_from_opts(nil), do: []

  defp search_criteria_from_opts(opts) when is_list(opts) do
    cond do
      Keyword.has_key?(opts, :search) ->
        normalize_search_criteria(Keyword.get(opts, :search))

      Keyword.has_key?(opts, :search_criteria) ->
        normalize_search_criteria(Keyword.get(opts, :search_criteria))

      true ->
        Keyword.drop(opts, [:timeout])
    end
  end

  defp search_criteria_from_opts(opts) when is_map(opts) do
    cond do
      Map.has_key?(opts, :search) ->
        normalize_search_criteria(Map.get(opts, :search))

      Map.has_key?(opts, :search_criteria) ->
        normalize_search_criteria(Map.get(opts, :search_criteria))

      true ->
        Map.drop(opts, [:timeout])
    end
  end

  defp search_criteria_from_opts(other),
    do: raise(ArgumentError, "invalid search options #{inspect(other)}")

  defp normalize_search_criteria(nil), do: []
  defp normalize_search_criteria(criteria), do: criteria

  @status_item_names %{
    messages: "MESSAGES",
    uid_next: "UIDNEXT",
    uid_validity: "UIDVALIDITY",
    unseen: "UNSEEN",
    deleted: "DELETED",
    size: "SIZE",
    recent: "RECENT",
    highest_modseq: "HIGHESTMODSEQ",
    append_limit: "APPENDLIMIT"
  }

  defp status_items(items),
    do: ["(", items |> Enum.map(&Map.fetch!(@status_item_names, &1)) |> Enum.join(" "), ")"]

  # ---------------------------------------------------------------------------
  # Per-command accumulators and claiming of untagged data

  defp init_acc(:select, {mbox, opts}),
    do: %SelectData{mailbox: mbox, read_only: !!opts[:read_only]}

  defp init_acc(:fetch, _), do: %{order: [], msgs: %{}, vanished: nil}
  defp init_acc(:store, _), do: %{order: [], msgs: %{}, vanished: nil}
  defp init_acc(:search, {uid?, _, _}), do: %SearchData{uid: uid?}
  defp init_acc(:list, _), do: %{order: [], items: %{}}
  defp init_acc(:expunge, _), do: %{seqs: [], vanished: nil}
  defp init_acc(:getacl, mbox), do: %GetACLData{mailbox: mbox}
  defp init_acc(:myrights, mbox), do: %MyRightsData{mailbox: mbox}
  defp init_acc(:getquota, root), do: %QuotaData{root: root, resources: %{}}
  defp init_acc(:getquotaroot, mbox), do: %{mailbox: mbox, roots: nil, quotas: []}

  defp init_acc(:getmetadata, {mbox, _entries, _opts}),
    do: %GetMetadataData{mailbox: mbox, entries: %{}}

  defp init_acc(:sort, _), do: []
  defp init_acc(:thread, _), do: []
  defp init_acc(_, _), do: nil

  defp claim_one(%{kind: :capability} = c, {:capability, caps}), do: {:ok, %{c | acc: caps}}

  defp claim_one(%{kind: :select, acc: a} = c, data) do
    case data do
      {:flags, f} -> {:ok, %{c | acc: %{a | flags: f}}}
      {:exists, n} -> {:ok, %{c | acc: %{a | num_messages: n}}}
      {:recent, n} -> {:ok, %{c | acc: %{a | num_recent: n}}}
      {:status, :ok, {:uidvalidity, n}, _} -> {:ok, %{c | acc: %{a | uid_validity: n}}}
      {:status, :ok, {:uidnext, n}, _} -> {:ok, %{c | acc: %{a | uid_next: n}}}
      {:status, :ok, {:unseen, n}, _} -> {:ok, %{c | acc: %{a | first_unseen: n}}}
      {:status, :ok, {:highestmodseq, n}, _} -> {:ok, %{c | acc: %{a | highest_modseq: n}}}
      {:status, :ok, :nomodseq, _} -> {:ok, %{c | acc: %{a | nomodseq: true}}}
      {:status, :ok, {:permanentflags, f}, _} -> {:ok, %{c | acc: %{a | permanent_flags: f}}}
      {:status, :ok, :closed, _} -> {:ok, c}
      {:vanished, true, set} -> {:ok, %{c | acc: %{a | vanished: union(a.vanished, set)}}}
      {:fetch, m} -> {:ok, %{c | acc: %{a | changed: a.changed ++ [m]}}}
      _ -> :no
    end
  end

  defp claim_one(%{kind: kind, args: args, acc: a} = c, {:fetch, m})
       when kind in [:fetch, :store] do
    {uid?, set} = {elem(args, 0), elem(args, 1)}

    if set_match?(set, uid?, m) do
      acc =
        case Map.fetch(a.msgs, m.seq) do
          {:ok, prev} -> %{a | msgs: Map.put(a.msgs, m.seq, Message.merge(prev, m))}
          :error -> %{a | msgs: Map.put(a.msgs, m.seq, m), order: [m.seq | a.order]}
        end

      {:ok, %{c | acc: acc}}
    else
      :no
    end
  end

  defp claim_one(%{kind: :fetch, args: {true, _, _, opts}, acc: a} = c, {:vanished, true, set}) do
    if opts[:vanished], do: {:ok, %{c | acc: %{a | vanished: union(a.vanished, set)}}}, else: :no
  end

  defp claim_one(%{kind: :search, acc: a} = c, {:search, nums, modseq}) do
    {:ok, %{c | acc: %{a | all: NumSet.add_num(a.all, nums), modseq: modseq || a.modseq}}}
  end

  defp claim_one(%{kind: :search, tag: tag, acc: a} = c, {:esearch, rtag, data}) do
    if rtag == nil or rtag == tag,
      do: {:ok, %{c | acc: %{data | uid: data.uid or a.uid}}},
      else: :no
  end

  defp claim_one(%{kind: :list, acc: a} = c, {kind, l}) when kind in [:list, :lsub] do
    {:ok, %{c | acc: put_list_item(a, l.mailbox, &merge_list(&1, l))}}
  end

  defp claim_one(%{kind: :list, args: {_, _, opts}, acc: a} = c, {:status_data, s}) do
    if Enum.any?(List.wrap(opts[:return]), &match?({:status, _}, &1)) do
      {:ok,
       %{
         c
         | acc:
             put_list_item(
               a,
               s.mailbox,
               &Map.put(&1 || %ExImap.ListData{mailbox: s.mailbox}, :status, s)
             )
       }}
    else
      :no
    end
  end

  defp claim_one(%{kind: :status, args: {mbox, _}, acc: nil} = c, {:status_data, s}) do
    if String.upcase(mbox) == String.upcase(s.mailbox) or mbox == s.mailbox,
      do: {:ok, %{c | acc: s}},
      else: :no
  end

  defp claim_one(%{kind: :expunge, acc: a} = c, {:expunge, n}),
    do: {:ok, %{c | acc: %{a | seqs: [n | a.seqs]}}}

  defp claim_one(%{kind: :expunge, args: set, acc: a} = c, {:vanished, false, v}) when set != nil,
    do: {:ok, %{c | acc: %{a | vanished: union(a.vanished, v)}}}

  defp claim_one(%{kind: kind} = c, {:status, :ok, {:copyuid, v, src, dst}, _})
       when kind in [:move, :copy],
       do: {:ok, %{c | acc: %CopyData{uid_validity: v, source_uids: src, dest_uids: dst}}}

  defp claim_one(%{kind: :getacl, args: mbox} = c, {:acl, %GetACLData{mailbox: got} = d}) do
    if same_mailbox?(mbox, got), do: {:ok, %{c | acc: d}}, else: :no
  end

  defp claim_one(%{kind: :myrights, args: mbox} = c, {:myrights, %MyRightsData{mailbox: got} = d}) do
    if same_mailbox?(mbox, got), do: {:ok, %{c | acc: d}}, else: :no
  end

  defp claim_one(%{kind: :getquota, args: root} = c, {:quota, %QuotaData{root: got} = q}) do
    if root == got, do: {:ok, %{c | acc: q}}, else: :no
  end

  defp claim_one(%{kind: :getquotaroot, args: mbox, acc: a} = c, {:quotaroot, got, roots}) do
    if same_mailbox?(mbox, got) do
      quotas = Enum.filter(a.quotas, &(&1.root in roots))
      {:ok, %{c | acc: %{a | roots: roots, quotas: quotas}}}
    else
      :no
    end
  end

  defp claim_one(%{kind: :getquotaroot, acc: a} = c, {:quota, %QuotaData{root: root} = q}) do
    cond do
      a.roots == nil ->
        {:ok, %{c | acc: %{a | quotas: a.quotas ++ [q]}}}

      root in a.roots ->
        {:ok, %{c | acc: %{a | quotas: a.quotas ++ [q]}}}

      true ->
        :no
    end
  end

  defp claim_one(
         %{kind: :getmetadata, args: {mbox, _, _}, acc: a} = c,
         {:metadata, got, entries, _list}
       ) do
    if same_mailbox?(mbox, got) and map_size(entries) > 0 do
      {:ok, %{c | acc: %{a | entries: Map.merge(a.entries, entries)}}}
    else
      :no
    end
  end

  defp claim_one(%{kind: :sort, acc: a} = c, {:sort, nums}),
    do: {:ok, %{c | acc: (a || []) ++ nums}}

  defp claim_one(%{kind: :thread, acc: a} = c, {:thread, threads}),
    do: {:ok, %{c | acc: (a || []) ++ threads}}

  defp claim_one(%{kind: :enable} = c, {:enabled, caps}),
    do: {:ok, %{c | acc: (c.acc || []) ++ caps}}

  defp claim_one(%{kind: :id} = c, {:id, m}), do: {:ok, %{c | acc: {:id, m}}}
  defp claim_one(%{kind: :namespace} = c, {:namespace, ns}), do: {:ok, %{c | acc: ns}}
  defp claim_one(%{kind: :logout} = c, {:status, :bye, _, _}), do: {:ok, c}
  defp claim_one(_c, _data), do: :no

  defp union(nil, s), do: s
  defp union(a, s), do: NumSet.add_set(a, s)

  # Only the server knows what `*` and `$` stand for.
  defp set_match?(:searchres, _uid?, _msg), do: true

  defp set_match?(set, uid?, msg) do
    num = if uid?, do: msg.uid, else: msg.seq
    NumSet.dynamic?(set) or (num != nil and NumSet.contains?(set, num))
  end

  defp put_list_item(a, name, fun) do
    if Map.has_key?(a.items, name) do
      %{a | items: Map.update!(a.items, name, fun)}
    else
      %{a | items: Map.put(a.items, name, fun.(nil)), order: [name | a.order]}
    end
  end

  defp merge_list(nil, l), do: l
  defp merge_list(prev, l), do: %{l | status: prev.status || l.status}

  # ---------------------------------------------------------------------------
  # Completion

  defp complete(st, %{kind: :idle}, status, code, text), do: complete_idle(st, status, code, text)

  defp complete(st, cmd, status, code, text) when status != :ok do
    st =
      case cmd.kind do
        :select -> %{st | conn_state: :authenticated, mailbox: nil}
        _ -> st
      end

    reply(cmd.from, {:error, %Error{type: status, code: code, text: text}})
    st
  end

  defp complete(st, cmd, :ok, code, _text) do
    {result, st} = result(cmd.kind, cmd, code, st)
    reply(cmd.from, result)
    st
  end

  defp result(:capability, cmd, _code, st), do: {{:ok, cmd.acc || MapSet.to_list(st.caps)}, st}

  defp result(kind, _cmd, code, st) when kind in [:login, :authenticate] do
    st = %{st | conn_state: :authenticated}

    st =
      case code do
        {:capability, _} -> st
        _ -> refresh_caps(st)
      end

    {:ok, st}
  end

  defp result(:select, %{acc: a}, code, st) do
    a = %{
      a
      | read_only:
          if(code == :read_only,
            do: true,
            else: if(code == :read_write, do: false, else: a.read_only)
          )
    }

    mailbox = %{
      name: a.mailbox,
      read_only: a.read_only,
      num_messages: a.num_messages,
      uid_validity: a.uid_validity,
      uid_next: a.uid_next,
      highest_modseq: a.highest_modseq,
      flags: a.flags,
      permanent_flags: a.permanent_flags
    }

    {{:ok, a}, %{st | conn_state: :selected, mailbox: mailbox}}
  end

  defp result(kind, _cmd, _code, st) when kind in [:unselect, :close],
    do: {:ok, %{st | conn_state: :authenticated, mailbox: nil}}

  defp result(:fetch, %{acc: a, args: {_, _, _, opts}}, _code, st) do
    msgs = a.order |> Enum.reverse() |> Enum.map(&Map.fetch!(a.msgs, &1))
    if opts[:vanished], do: {{:ok, msgs, a.vanished || %NumSet{}}, st}, else: {{:ok, msgs}, st}
  end

  defp result(:store, %{acc: a, args: {_, _, _, _, opts}}, code, st) do
    msgs = a.order |> Enum.reverse() |> Enum.map(&Map.fetch!(a.msgs, &1))

    if opts[:unchanged_since] do
      modified =
        case code do
          {:modified, set} -> set
          _ -> nil
        end

      {{:ok, msgs, modified}, st}
    else
      {{:ok, msgs}, st}
    end
  end

  defp result(:search, %{acc: a}, _code, st), do: {{:ok, a}, st}

  defp result(:list, %{acc: a}, _code, st),
    do: {{:ok, a.order |> Enum.reverse() |> Enum.map(&Map.fetch!(a.items, &1))}, st}

  defp result(:status, %{acc: a, args: {mbox, _}}, _code, st),
    do: {{:ok, a || %ExImap.StatusData{mailbox: mbox}}, st}

  defp result(:expunge, %{acc: a}, _code, st) do
    if a.vanished, do: {{:ok, a.vanished}, st}, else: {{:ok, Enum.reverse(a.seqs)}, st}
  end

  defp result(:append, _cmd, code, st) do
    data =
      case code do
        {:appenduid, v, uids} ->
          %AppendData{uid_validity: v, uid: uids |> NumSet.to_list!() |> List.first()}

        _ ->
          %AppendData{}
      end

    {{:ok, data}, st}
  end

  defp result(kind, cmd, code, st) when kind in [:copy, :move] do
    data =
      case code do
        {:copyuid, v, src, dst} -> %CopyData{uid_validity: v, source_uids: src, dest_uids: dst}
        _ -> cmd.acc
      end

    {{:ok, data}, st}
  end

  defp result(:enable, cmd, _code, st) do
    enabled = cmd.acc || []
    {{:ok, enabled}, %{st | enabled: MapSet.union(st.enabled, MapSet.new(enabled))}}
  end

  defp result(:id, cmd, _code, st) do
    case cmd.acc do
      {:id, m} -> {{:ok, m}, st}
      _ -> {{:ok, nil}, st}
    end
  end

  defp result(:namespace, cmd, _code, st), do: {{:ok, cmd.acc}, st}

  defp result(:getacl, %{acc: a}, _code, st), do: {{:ok, a}, st}
  defp result(:myrights, %{acc: a}, _code, st), do: {{:ok, a}, st}
  defp result(:getquota, %{acc: a}, _code, st), do: {{:ok, a}, st}
  defp result(:getquotaroot, %{acc: a}, _code, st), do: {{:ok, a.quotas}, st}
  defp result(:getmetadata, %{acc: a}, _code, st), do: {{:ok, a}, st}
  defp result(:sort, %{acc: a}, _code, st), do: {{:ok, a || []}, st}
  defp result(:thread, %{acc: a}, _code, st), do: {{:ok, a || []}, st}

  defp result(:unauthenticate, _cmd, code, st) do
    st = %{st | conn_state: :not_authenticated, mailbox: nil, enabled: MapSet.new()}

    st =
      case code do
        {:capability, _} ->
          st

        _ ->
          st = %{st | caps: MapSet.new()}
          refresh_caps(st)
      end

    {:ok, st}
  end

  defp result(:logout, _cmd, _code, st), do: {:ok, %{st | conn_state: :logout}}
  defp result(_kind, _cmd, _code, st), do: {:ok, st}

  # After authentication the capability list usually changes. Issue an
  # internal CAPABILITY and hold back other commands until it completes, so
  # they are encoded with the right capabilities (e.g. LITERAL+).
  defp refresh_caps(st) do
    tag = "T#{st.tag_n + 1}"

    cmd = %{
      tag: tag,
      kind: :capability,
      args: nil,
      from: nil,
      acc: nil,
      segments: [],
      sasl_started: false
    }

    st = %{st | tag_n: st.tag_n + 1, caps_pending: tag}
    st = start_command_raw(st, cmd)
    st
  end

  defp start_command_raw(st, cmd) do
    st = %{st | pending: st.pending ++ [cmd]}
    send_data(st, [cmd.tag, " CAPABILITY\r\n"])
  end

  # ---------------------------------------------------------------------------
  # Helpers

  defp reply(nil, _), do: :ok
  defp reply(from, msg), do: GenServer.reply(from, msg)

  defp find_cmd(st, tag), do: Enum.find(st.pending, &(&1.tag == tag))

  defp update_cmd(st, tag, fun) do
    %{st | pending: Enum.map(st.pending, fn c -> if c.tag == tag, do: fun.(c), else: c end)}
  end

  defp has?(st, cap) do
    MapSet.member?(st.caps, cap) or
      (MapSet.member?(st.caps, "IMAP4REV2") and cap in @imap4rev2_caps) or
      (cap == "LITERAL-" and MapSet.member?(st.caps, "LITERAL+")) or
      (cap == "CONDSTORE" and MapSet.member?(st.caps, "QRESYNC")) or
      (cap == "UTF8=ACCEPT" and MapSet.member?(st.caps, "UTF8=ONLY"))
  end

  defp utf8?(st), do: has?(st, "IMAP4REV2") or MapSet.member?(st.enabled, "UTF8=ACCEPT")

  defp setopts(%{transport: :ssl, socket: s}, opts), do: :ssl.setopts(s, opts)
  defp setopts(%{transport: :gen_tcp, socket: s}, opts), do: :inet.setopts(s, opts)

  defp debug(st, dir, data) do
    if st.opts[:debug] do
      Logger.debug(fn ->
        "ex_imap #{dir}: " <> inspect(IO.iodata_to_binary(data), limit: 2000)
      end)
    end
  end
end
