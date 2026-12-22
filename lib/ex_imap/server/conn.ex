defmodule ExImap.Server.Conn do
  @moduledoc """
  Per-connection IMAP protocol engine.

  A connection process is started by `ExImap.Server` for every accepted
  socket. It performs the capability/greeting exchange, decodes commands
  incrementally (including literals), dispatches them to the session backend
  and writes the encoded responses.
  """

  alias ExImap.Error

  alias ExImap.Server.{
    AppendOptions,
    CreateOptions,
    Decoder,
    ExpungeWriter,
    FetchItemBinarySection,
    FetchItemBinarySectionSize,
    FetchItemBodySection,
    FetchItemBodyStructure,
    FetchOptions,
    FetchWriter,
    GreetingData,
    ListOptions,
    ListWriter,
    MoveWriter,
    NumSet,
    RenameOptions,
    SearchCriteria,
    SearchOptions,
    SelectOptions,
    Session,
    StatusOptions,
    StoreFlags,
    StoreOptions,
    UpdateWriter,
    Wire
  }

  @max_command_size 50 * 1024
  @buffered_literal_limit 4096
  @literal_timeout 5 * 60 * 1000
  @idle_timeout 35 * 60 * 1000
  @cmd_read_timeout 30_000

  defstruct server: nil,
            transport: :gen_tcp,
            sock: nil,
            buffer: <<>>,
            state: :not_authenticated,
            session: nil,
            read_only: false,
            enabled: MapSet.new(),
            debug: false,
            closed: false

  @type t :: %__MODULE__{}

  @doc "Returns the set of capabilities enabled by the client with ENABLE."
  @spec enabled_caps(t()) :: MapSet.t()
  def enabled_caps(%__MODULE__{enabled: enabled}), do: MapSet.new(enabled)

  @doc "Sends an untagged BYE response and closes the connection."
  @spec bye(t(), String.t()) :: :ok
  def bye(%__MODULE__{} = conn, text) do
    write_status(conn, "", :bye, nil, text)
    close_socket(conn)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Connection lifecycle

  @doc false
  def serve(server, :gen_tcp, sock) do
    run_connection(server, :gen_tcp, sock)
  end

  @doc false
  def serve(server, :ssl, sock) do
    timeout = Map.get(server, :handshake_timeout, 5_000)

    case :ssl.handshake(sock, timeout) do
      {:ok, ssl_sock} -> run_connection(server, :ssl, ssl_sock)
      {:error, _reason} -> close_raw(:ssl, sock)
    end
  end

  @doc false
  def serve(server, raw_sock) do
    transport = Map.get(server, :transport, :gen_tcp)
    tls_opts = Map.get(server, :tls)

    if transport == :ssl do
      handshake_timeout = Map.get(server, :handshake_timeout, 5_000)

      case :ssl.handshake(raw_sock, tls_opts || [], handshake_timeout) do
        {:ok, ssl_sock} ->
          run_connection(server, :ssl, ssl_sock)

        {:error, _reason} ->
          close_raw(:gen_tcp, raw_sock)
      end
    else
      run_connection(server, :gen_tcp, raw_sock)
    end
  end

  defp run_connection(server, transport, sock) do
    conn = %__MODULE__{
      server: server,
      transport: transport,
      sock: sock,
      debug: Map.get(server, :debug, false)
    }

    register_with_server(server, conn)

    case create_session(conn) do
      {:ok, session, greeting} ->
        conn = %{conn | session: session}

        conn =
          if greeting != nil and greeting.pre_auth do
            %{conn | state: :authenticated}
          else
            conn
          end

        greeting_type = if conn.state == :authenticated, do: :preauth, else: :ok

        caps = available_caps(conn)

        write(conn, [
          greeting_tag(),
          " ",
          status_type(greeting_type),
          " [",
          Wire.capability_code(caps),
          "] IMAP server ready\r\n"
        ])

        loop(conn)

      {:error, reason, conn} ->
        reply_session_error(conn, reason)
    end
  rescue
    exception ->
      log_error(
        server,
        "connection crashed: #{Exception.format(:error, exception, __STACKTRACE__)}"
      )

      :ok
  catch
    kind, reason ->
      log_error(server, "connection terminated: #{inspect({kind, reason})}")
      :ok
  end

  defp register_with_server(server, conn) do
    pid = Map.get(server, :server_pid)

    if is_pid(pid) do
      send(pid, {:conn_started, self(), conn.transport, conn.sock})
    end
  end

  defp greeting_tag, do: "*"

  defp loop(conn) do
    if conn.closed or conn.state == :logout do
      finish(conn)
    else
      timeout =
        if conn.state in [:authenticated, :selected], do: @idle_timeout, else: @cmd_read_timeout

      case read_command(conn, 0, timeout) do
        {:ok, [], conn} ->
          loop(conn)

        {:ok, tokens, conn} ->
          case handle_command(tokens, conn) do
            {:continue, conn} -> loop(conn)
            {:close, conn} -> finish(conn)
          end

        {:eof, conn} ->
          finish(conn)

        {:syntax, tag, message, conn} ->
          write_error(conn, tag, syntax(message))
          loop(conn)

        {:fatal, message, conn} ->
          write_error(conn, "*", syntax(message))
          finish(conn)
      end
    end
  end

  defp finish(conn) do
    close_session(conn)
    close_socket(conn)
    :ok
  end

  defp close_session(%__MODULE__{session: nil}), do: :ok

  defp close_session(%__MODULE__{session: session}) do
    {module, state} = Session.split(session)

    if Code.ensure_loaded?(module) and function_exported?(module, :close, 1) do
      try do
        apply(module, :close, [state])
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  defp create_session(conn) do
    callback = Map.get(conn.server, :new_session)

    result =
      try do
        case callback do
          fun when is_function(fun, 1) -> fun.(conn)
          {module, fun, args} -> apply(module, fun, [conn | args])
          _ -> {:error, %Error{type: :no, code: :serverbug, text: "Internal server error"}}
        end
      rescue
        exception ->
          log_error(
            conn.server,
            "failed to create session: #{Exception.format(:error, exception, __STACKTRACE__)}"
          )

          {:error, %Error{type: :no, code: :serverbug, text: "Internal server error"}}
      catch
        kind, reason ->
          log_error(conn.server, "failed to create session: #{inspect({kind, reason})}")
          {:error, %Error{type: :no, code: :serverbug, text: "Internal server error"}}
      end

    case result do
      {:ok, session} ->
        {:ok, session, %GreetingData{pre_auth: false}}

      {:ok, session, greeting} when is_struct(greeting, GreetingData) ->
        {:ok, session, greeting}

      {:error, reason} ->
        {:error, reason, conn}

      other ->
        {:error, other, conn}
    end
  end

  defp reply_session_error(conn, %Error{type: :bye} = error) do
    write_error(conn, "", error)
    close_socket(conn)
  end

  defp reply_session_error(conn, reason) do
    log_error(conn.server, "failed to create session: #{inspect(reason)}")
    write_status(conn, "", :no, "SERVERBUG", "Internal server error")
    close_socket(conn)
  end

  # ---------------------------------------------------------------------------
  # Reading commands

  # `accepted` is the number of literals of the current command that passed
  # check_literal/3 (and got a continuation request if they needed one).
  defp read_command(conn, accepted, timeout) do
    case Decoder.parse_command(conn.buffer, accepted) do
      {:ok, tokens, rest} ->
        {:ok, tokens, %{conn | buffer: rest}}

      {:more} ->
        if byte_size(conn.buffer) > @max_command_size and accepted == 0 do
          {:fatal, "command too long", %{conn | buffer: <<>>}}
        else
          read_more_into(conn, accepted, timeout)
        end

      {:literal_needed, _size, _sync, index, missing} when index <= accepted ->
        case recv_at_least(conn, missing, []) do
          {:ok, data} -> read_command(%{conn | buffer: conn.buffer <> data}, accepted, timeout)
          {:eof} -> {:eof, conn}
        end

      {:literal_needed, size, sync, index, _missing} ->
        case check_literal(conn, size, sync) do
          :ok ->
            if sync, do: write(conn, "+ Ready for literal data\r\n")
            read_command(conn, index, timeout)

          {:error, error} ->
            write_error(conn, buffered_tag(conn) || "*", error)
            conn = %{conn | buffer: <<>>}
            # The client sends the data of a non-synchronising literal anyway,
            # and it must not be read as commands.
            if sync, do: {:ok, [], conn}, else: {:eof, conn}
        end

      {:error, message} ->
        case buffered_tag(conn) do
          nil -> {:fatal, message, conn}
          tag -> {:syntax, tag, message, discard_buffered_line(conn)}
        end
    end
  end

  defp read_more_into(conn, accepted, timeout) do
    case recv(conn, timeout) do
      {:ok, data} ->
        read_command(%{conn | buffer: conn.buffer <> data}, accepted, timeout)

      {:eof} ->
        {:eof, conn}
    end
  end

  # Collects a literal in one go. Appending every chunk to the buffer would copy
  # the buffer each time.
  defp recv_at_least(_conn, missing, chunks) when missing <= 0,
    do: {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

  defp recv_at_least(conn, missing, chunks) do
    with {:ok, data} <- recv(conn, @literal_timeout),
         do: recv_at_least(conn, missing - byte_size(data), [data | chunks])
  end

  # Only APPEND by an authenticated client may send large literals.
  defp check_literal(conn, size, sync) do
    append? = conn.state in [:authenticated, :selected] and conn.buffer =~ ~r/\A[^ ]+ +APPEND /i
    limit = if append?, do: append_limit(conn), else: @buffered_literal_limit
    literal_plus? = cap_available?(Map.get(conn.server, :caps, MapSet.new()), "LITERAL+")

    cond do
      size > limit ->
        {:error, too_big(limit)}

      not sync and size > @buffered_literal_limit and not literal_plus? ->
        {:error,
         %Error{
           type: :bad,
           text: "Non-synchronizing literals are limited to #{@buffered_literal_limit} bytes"
         }}

      true ->
        :ok
    end
  end

  defp too_big(limit) do
    %Error{
      type: :no,
      code: :toobig,
      text: "Literals are limited to #{limit} bytes for this command"
    }
  end

  defp buffered_tag(conn) do
    case Regex.run(~r/\A([^\x00-\x20\x7f(){%*"\\\]]+) +[A-Za-z]/, conn.buffer) do
      [_, tag] -> tag
      nil -> nil
    end
  end

  defp discard_buffered_line(conn) do
    case :binary.match(conn.buffer, "\n") do
      {index, 1} ->
        rest = binary_part(conn.buffer, index + 1, byte_size(conn.buffer) - index - 1)
        %{conn | buffer: rest}

      :nomatch ->
        %{conn | buffer: <<>>}
    end
  end

  defp recv(conn, timeout) do
    result =
      case conn.transport do
        :gen_tcp -> :gen_tcp.recv(conn.sock, 0, timeout)
        :ssl -> :ssl.recv(conn.sock, 0, timeout)
      end

    case result do
      {:ok, data} -> {:ok, data}
      {:error, _} -> {:eof}
    end
  end

  # ---------------------------------------------------------------------------
  # Writing responses

  defp write(conn, iodata) do
    data = IO.iodata_to_binary(iodata)

    if conn.debug do
      log_error(conn.server, "S: #{inspect(data, limit: 2000)}")
    end

    result =
      case conn.transport do
        :gen_tcp -> :gen_tcp.send(conn.sock, data)
        :ssl -> :ssl.send(conn.sock, data)
      end

    case result do
      :ok -> :ok
      {:error, _} -> :ok
    end
  end

  defp sink(conn), do: fn data -> write(conn, data) end

  defp status_type(:ok), do: "OK"
  defp status_type(:no), do: "NO"
  defp status_type(:bad), do: "BAD"
  defp status_type(:bye), do: "BYE"
  defp status_type(:preauth), do: "PREAUTH"
  defp status_type(other), do: other |> to_string() |> String.upcase()

  defp write_status(conn, tag, type, code, text) do
    clean_text = sanitize_text(text)
    write(conn, Wire.status_line(tag, status_type(type), format_code(code), clean_text))
    :ok
  end

  defp sanitize_text(nil), do: ""

  defp sanitize_text(text) do
    text
    |> to_string()
    |> String.replace(["\r\n", "\r", "\n"], " ")
  end

  defp format_code(nil), do: nil
  defp format_code(""), do: nil
  defp format_code(code) when is_binary(code), do: code
  defp format_code(code) when is_atom(code), do: code |> Atom.to_string() |> String.upcase()
  defp format_code(code), do: code |> to_string() |> String.upcase()

  defp write_error(conn, tag, %Error{type: type, code: code, text: text}) do
    write_status(conn, tag, type, code, text)
    :ok
  end

  defp write_error(conn, tag, reason) do
    log_error(conn.server, "command failed: #{inspect(reason)}")
    write_status(conn, tag, :no, "SERVERBUG", "Internal server error")
    :ok
  end

  defp syntax(message) do
    %Error{type: :bad, code: :clientbug, text: "Syntax error: " <> message}
  end

  # Turns a failed argument match of a command handler into a command error.
  defp arg_error({:error, %Error{} = error}, conn), do: {:error, error, conn}
  defp arg_error({:error, message}, conn), do: {:error, syntax(message), conn}
  defp arg_error({:expect_string, message}, conn), do: {:error, syntax(message), conn}
  defp arg_error(_leftover_arguments, conn), do: {:error, syntax("expected CRLF"), conn}

  defp client_bug(text), do: %Error{type: :bad, code: :clientbug, text: text}

  defp log_error(server, message) do
    logger = Map.get(server, :logger)

    if is_function(logger, 1) do
      logger.(message)
    else
      require Logger
      Logger.error(message)
    end
  end

  defp close_socket(conn) do
    if conn.sock != nil do
      case conn.transport do
        :gen_tcp -> :gen_tcp.close(conn.sock)
        :ssl -> :ssl.close(conn.sock)
      end
    end

    :ok
  end

  defp close_raw(:gen_tcp, sock), do: :gen_tcp.close(sock)
  defp close_raw(:ssl, sock), do: :ssl.close(sock)

  # ---------------------------------------------------------------------------
  # Capabilities

  @doc false
  def available_caps(conn) do
    available = Map.get(conn.server, :caps, MapSet.new(["IMAP4REV1"]))
    session = conn.session

    rev1 = MapSet.member?(available, "IMAP4REV1")
    rev2 = MapSet.member?(available, "IMAP4REV2")

    caps =
      []
      |> add_if(rev2, "IMAP4REV2")
      |> add_if(rev1, "IMAP4REV1")

    caps =
      if rev1 do
        caps ++ ["SASL-IR", "LITERAL-"]
      else
        caps
      end

    caps = if can_starttls?(conn), do: caps ++ ["STARTTLS"], else: caps

    caps =
      if can_auth?(conn) do
        mechs = auth_mechanisms(session)
        caps ++ Enum.map(mechs, fn mech -> "AUTH=" <> mech end)
      else
        if conn.state == :not_authenticated do
          caps ++ ["LOGINDISABLED"]
        else
          caps
        end
      end

    caps =
      if conn.state in [:authenticated, :selected] do
        caps = if rev1, do: caps ++ ["UNSELECT", "ENABLE", "IDLE", "UTF8=ACCEPT"], else: caps

        extension_candidates =
          [
            {"NAMESPACE", session_export?(session, :namespace, 1)},
            {"UIDPLUS", true},
            {"ESEARCH", true},
            {"SEARCHRES", true},
            {"LIST-EXTENDED", true},
            {"LIST-STATUS", true},
            {"MOVE", session_export?(session, :move, 4)},
            {"STATUS=SIZE", true},
            {"BINARY", true},
            {"CHILDREN", true}
          ]

        caps =
          if rev1 do
            Enum.reduce(extension_candidates, caps, fn {cap, supported}, acc ->
              if supported and cap_available?(available, cap), do: acc ++ [cap], else: acc
            end)
          else
            caps
          end

        common =
          [
            {"SPECIAL-USE", true},
            {"CREATE-SPECIAL-USE", true},
            {"LITERAL+", true},
            {"UNAUTHENTICATE", session_export?(session, :unauthenticate, 1)}
          ]

        caps =
          Enum.reduce(common, caps, fn {cap, supported}, acc ->
            if supported and cap_available?(available, cap), do: acc ++ [cap], else: acc
          end)

        append_limit = append_limit_cap(session, available)

        caps ++ append_limit
      else
        caps
      end

    caps
  end

  defp add_if(caps, true, cap), do: caps ++ [cap]
  defp add_if(caps, false, _cap), do: caps

  # Capabilities implied by IMAP4rev2 when the server supports it. BINARY is
  # not one of them: IMAP4rev2 includes only its FETCH part.
  @rev2_implied MapSet.new([
                  "NAMESPACE",
                  "UIDPLUS",
                  "ESEARCH",
                  "SEARCHRES",
                  "LIST-EXTENDED",
                  "LIST-STATUS",
                  "MOVE",
                  "STATUS=SIZE",
                  "CHILDREN"
                ])

  defp cap_available?(available, cap) do
    MapSet.member?(available, cap) or
      (MapSet.member?(available, "IMAP4REV2") and MapSet.member?(@rev2_implied, cap))
  end

  defp auth_mechanisms(session) do
    if session_export?(session, :authenticate_mechanisms, 0) do
      {module, _state} = Session.split(session)
      mechanisms = module.authenticate_mechanisms()

      if is_list(mechanisms) do
        Enum.map(mechanisms, &to_string/1)
      else
        ["PLAIN"]
      end
    else
      ["PLAIN"]
    end
  end

  defp append_limit_cap(session, available) do
    if session_export?(session, :append_limit, 0) do
      {module, _state} = Session.split(session)
      ["APPENDLIMIT=" <> Integer.to_string(module.append_limit())]
    else
      if cap_available?(available, "APPENDLIMIT"), do: ["APPENDLIMIT"], else: []
    end
  end

  defp session_export?(nil, _fun, _arity), do: false

  defp session_export?(session, fun, arity) do
    {module, _state} = Session.split(session)
    Code.ensure_loaded?(module) and function_exported?(module, fun, arity)
  end

  defp can_starttls?(conn) do
    tls = Map.get(conn.server, :tls)
    tls != nil and tls != [] and conn.state == :not_authenticated and conn.transport == :gen_tcp
  end

  defp can_auth?(conn) do
    if conn.state != :not_authenticated do
      false
    else
      conn.transport == :ssl or Map.get(conn.server, :insecure_auth, false)
    end
  end

  defp enabled?(conn, cap), do: MapSet.member?(conn.enabled, cap)
  defp rev2_enabled?(conn), do: enabled?(conn, "IMAP4REV2")

  defp utf8?(conn) do
    enabled?(conn, "IMAP4REV2") or enabled?(conn, "UTF8=ACCEPT")
  end

  defp write_capability_ok(conn, tag, text) do
    caps = available_caps(conn)

    write(
      conn,
      [
        tag,
        " OK [",
        Wire.capability_code(caps),
        "] ",
        sanitize_text(text),
        "\r\n"
      ]
    )

    :ok
  end

  defp write_capability_status(conn, tag, type, text) do
    caps = available_caps(conn)

    write(
      conn,
      [
        if(tag in [nil, ""], do: "*", else: tag),
        " ",
        status_type(type),
        " [",
        Wire.capability_code(caps),
        "] ",
        sanitize_text(text),
        "\r\n"
      ]
    )

    :ok
  end

  # ---------------------------------------------------------------------------
  # Command dispatch

  defp handle_command(tokens, conn) do
    case parse_command_tokens(tokens, conn) do
      {:ok, tag, name, num_kind, args} ->
        case safe_dispatch(tag, name, num_kind, args, conn) do
          {:ok, conn} ->
            finish_ok(conn, tag, name)

          {:no_auto, conn} ->
            {:continue, conn}

          {:handled, conn} ->
            {:continue, conn}

          {:error, err, conn} ->
            write_error(conn, tag, err)
            {:continue, conn}

          {:error, err} ->
            write_error(conn, tag, err)
            {:continue, conn}

          {:close, conn} ->
            {:close, conn}

          other ->
            log_error(
              conn.server,
              "handler returned unexpected result for #{name}: #{inspect(other)}"
            )

            write_error(conn, tag, %Error{
              type: :no,
              code: :serverbug,
              text: "Internal server error"
            })

            {:continue, conn}
        end

      {:syntax, tag, message} ->
        write_error(conn, tag, syntax(message))
        {:continue, conn}
    end
  end

  defp parse_command_tokens([tag_token, cmd_token | rest], conn) do
    case token_string(tag_token) do
      nil ->
        {:syntax, "*", "expected tag"}

      tag ->
        case token_string(cmd_token) do
          nil ->
            {:syntax, tag, "expected command"}

          command ->
            name = String.upcase(command)

            if name == "UID" do
              case rest do
                [sub_token | args] ->
                  case token_string(sub_token) do
                    nil -> {:syntax, tag, "expected UID subcommand"}
                    sub -> {:ok, tag, "UID " <> String.upcase(sub), :uid, args}
                  end

                [] ->
                  {:syntax, tag, "expected UID subcommand"}
              end
            else
              _ = conn
              {:ok, tag, name, :seq, rest}
            end
        end
    end
  end

  defp parse_command_tokens(_, _conn), do: {:syntax, "*", "invalid command"}

  defp token_string({:str, value}) when is_binary(value), do: value
  defp token_string(value) when is_binary(value), do: value
  defp token_string(nil), do: "NIL"
  defp token_string(_), do: nil

  defp safe_dispatch(tag, name, num_kind, args, conn) do
    try do
      dispatch_command(tag, name, num_kind, args, conn)
    rescue
      exception ->
        log_error(
          conn.server,
          "handling #{name} failed: #{Exception.format(:error, exception, __STACKTRACE__)}"
        )

        {:error, %Error{type: :no, code: :serverbug, text: "Internal server error"}, conn}
    catch
      kind, reason ->
        log_error(conn.server, "handling #{name} failed: #{inspect({kind, reason})}")
        {:error, %Error{type: :no, code: :serverbug, text: "Internal server error"}, conn}
    end
  end

  defp finish_ok(conn, tag, name) do
    allow_expunge = name not in ["FETCH", "STORE", "SEARCH"]
    _ = poll(conn, allow_expunge)
    write_status(conn, tag, :ok, nil, name <> " completed")
    {:continue, conn}
  end

  defp poll(conn, allow_expunge) do
    if conn.state in [:authenticated, :selected] do
      writer = %UpdateWriter{
        sink: sink(conn),
        allow_expunge: allow_expunge,
        imap4rev2: rev2_enabled?(conn)
      }

      Session.dispatch(conn.session, :poll, [writer, allow_expunge])
    else
      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Command handlers

  defp dispatch_command(tag, "NOOP", _kind, args, conn) do
    expect_no_args(args, conn, tag)
  end

  defp dispatch_command(tag, "CHECK", _kind, args, conn) do
    expect_no_args(args, conn, tag)
  end

  defp dispatch_command(tag, "LOGOUT", _kind, args, conn) do
    with {:ok, conn} <- expect_no_args(args, conn, tag) do
      write_status(conn, "", :bye, nil, "Logging out")
      write_status(conn, tag, :ok, nil, "LOGOUT completed")
      {:close, %{conn | state: :logout}}
    end
  end

  defp dispatch_command(tag, "CAPABILITY", _kind, args, conn) do
    with {:ok, conn} <- expect_no_args(args, conn, tag) do
      caps = available_caps(conn)
      write(conn, ["* CAPABILITY ", Enum.join(caps, " "), "\r\n"])
      {:ok, conn}
    end
  end

  defp dispatch_command(tag, "STARTTLS", _kind, args, conn) do
    with {:ok, conn} <- expect_no_args(args, conn, tag) do
      handle_starttls(tag, conn)
    end
  end

  defp dispatch_command(tag, "AUTHENTICATE", _kind, args, conn) do
    handle_authenticate(tag, args, conn)
  end

  defp dispatch_command(tag, "UNAUTHENTICATE", _kind, args, conn) do
    with {:ok, conn} <- expect_no_args(args, conn, tag) do
      handle_unauthenticate(conn)
    end
  end

  defp dispatch_command(tag, "LOGIN", _kind, args, conn) do
    handle_login(tag, args, conn)
  end

  defp dispatch_command(_tag, "ENABLE", _kind, args, conn) do
    handle_enable(args, conn)
  end

  defp dispatch_command(_tag, "CREATE", _kind, args, conn) do
    handle_create(args, conn)
  end

  defp dispatch_command(_tag, "DELETE", _kind, args, conn) do
    handle_single_mailbox(args, conn, :delete)
  end

  defp dispatch_command(_tag, "RENAME", _kind, args, conn) do
    handle_rename(args, conn)
  end

  defp dispatch_command(_tag, "SUBSCRIBE", _kind, args, conn) do
    handle_single_mailbox(args, conn, :subscribe)
  end

  defp dispatch_command(_tag, "UNSUBSCRIBE", _kind, args, conn) do
    handle_single_mailbox(args, conn, :unsubscribe)
  end

  defp dispatch_command(_tag, "STATUS", _kind, args, conn) do
    handle_status(args, conn)
  end

  defp dispatch_command(_tag, "LIST", _kind, args, conn) do
    handle_list(args, conn)
  end

  defp dispatch_command(_tag, "LSUB", _kind, args, conn) do
    handle_lsub(args, conn)
  end

  defp dispatch_command(tag, "NAMESPACE", _kind, args, conn) do
    with {:ok, conn} <- expect_no_args(args, conn, tag) do
      handle_namespace(conn)
    end
  end

  defp dispatch_command(tag, "IDLE", _kind, args, conn) do
    with {:ok, conn} <- expect_no_args(args, conn, tag) do
      handle_idle(tag, conn)
    end
  end

  defp dispatch_command(tag, "SELECT", _kind, args, conn) do
    handle_select(tag, args, conn, false)
  end

  defp dispatch_command(tag, "EXAMINE", _kind, args, conn) do
    handle_select(tag, args, conn, true)
  end

  defp dispatch_command(tag, "CLOSE", _kind, args, conn) do
    with {:ok, conn} <- expect_no_args(args, conn, tag) do
      handle_unselect(conn, true)
    end
  end

  defp dispatch_command(tag, "UNSELECT", _kind, args, conn) do
    with {:ok, conn} <- expect_no_args(args, conn, tag) do
      handle_unselect(conn, false)
    end
  end

  defp dispatch_command(tag, "APPEND", _kind, args, conn) do
    handle_append(tag, args, conn)
  end

  defp dispatch_command(_tag, name, kind, args, conn) when name in ["FETCH", "UID FETCH"] do
    handle_fetch(args, conn, kind)
  end

  defp dispatch_command(tag, "EXPUNGE", _kind, args, conn) do
    with {:ok, conn} <- expect_no_args(args, conn, tag) do
      handle_expunge(conn, nil)
    end
  end

  defp dispatch_command(_tag, "UID EXPUNGE", _kind, args, conn) do
    case Decoder.num_set(args) do
      {:ok, set, []} ->
        handle_expunge(conn, set)

      {:ok, _set, _rest} ->
        {:error, syntax("expected end of UID EXPUNGE"), conn}

      {:error, message} ->
        {:error, syntax(message), conn}
    end
  end

  defp dispatch_command(_tag, name, kind, args, conn) when name in ["STORE", "UID STORE"] do
    handle_store(args, conn, kind)
  end

  defp dispatch_command(tag, name, kind, args, conn) when name in ["COPY", "UID COPY"] do
    handle_copy(tag, args, conn, kind)
  end

  defp dispatch_command(_tag, name, kind, args, conn) when name in ["MOVE", "UID MOVE"] do
    handle_move(args, conn, kind)
  end

  defp dispatch_command(tag, name, kind, args, conn) when name in ["SEARCH", "UID SEARCH"] do
    handle_search(tag, args, conn, kind)
  end

  defp dispatch_command(tag, _name, _kind, _args, conn) do
    if conn.state == :not_authenticated do
      # A single unknown command before authentication closes the connection
      # to mitigate cross-protocol attacks (RFC 3501 / port banning).
      write_error(conn, tag, %Error{type: :bad, text: "Unknown command"})
      write_status(conn, "", :bye, nil, "Unknown command")
      {:close, %{conn | state: :logout}}
    else
      {:error, %Error{type: :bad, text: "Unknown command"}, conn}
    end
  end

  defp expect_no_args([], conn, _tag), do: {:ok, conn}

  defp expect_no_args(_args, conn, _tag) do
    {:error, syntax("unexpected arguments"), conn}
  end

  # The selected state is also an authenticated state.
  defp check_state(%{state: :selected} = conn, :authenticated), do: {:ok, conn}
  defp check_state(%{state: state} = conn, state), do: {:ok, conn}

  defp check_state(_conn, required) do
    name = required |> Atom.to_string() |> String.replace("_", " ")
    {:error, client_bug("This command is only valid in the #{name} state")}
  end

  defp dispatch_session(conn, fun, args) do
    Session.dispatch(conn.session, fun, args)
  end

  # --- STARTTLS --------------------------------------------------------------

  defp handle_starttls(tag, conn) do
    tls = Map.get(conn.server, :tls)

    cond do
      tls == nil or tls == [] ->
        {:error, %Error{type: :no, text: "STARTTLS not supported"}, conn}

      not can_starttls?(conn) ->
        {:error, %Error{type: :bad, text: "STARTTLS not available"}, conn}

      true ->
        write_status(conn, tag, :ok, nil, "Begin TLS negotiation now")

        case upgrade_tls(conn, tls) do
          {:ok, new_conn} ->
            notify_socket_change(conn.server, new_conn)
            write(new_conn, "")
            {:no_auto, new_conn}

          {:error, _reason} ->
            {:close, %{conn | closed: true}}
        end
    end
  end

  defp notify_socket_change(server, conn) do
    pid = Map.get(server, :server_pid)

    if is_pid(pid) do
      send(pid, {:conn_socket, self(), conn.transport, conn.sock})
    end
  end

  defp upgrade_tls(conn, tls_opts) do
    buffered = conn.buffer
    timeout = Map.get(conn.server, :handshake_timeout, 5_000)

    if buffered == <<>> do
      case :ssl.handshake(conn.sock, tls_opts || [], timeout) do
        {:ok, ssl_sock} -> {:ok, %{conn | transport: :ssl, sock: ssl_sock}}
        {:error, reason} -> {:error, reason}
      end
    else
      upgrade_tls_with_buffer(conn, tls_opts, buffered, timeout)
    end
  end

  # TLS client handshake bytes may already have been read into our buffer
  # (pipelined STARTTLS). Relay through a local loopback socket pair so the
  # SSL application can read the buffered prefix before the real socket.
  defp upgrade_tls_with_buffer(conn, tls_opts, buffered, timeout) do
    case :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true]) do
      {:ok, local_listener} ->
        {:ok, local_port} = :inet.port(local_listener)

        {:ok, local_client} =
          :gen_tcp.connect({127, 0, 0, 1}, local_port, [:binary, active: false])

        {:ok, local_server} = :gen_tcp.accept(local_listener, timeout)
        :gen_tcp.close(local_listener)

        remote = conn.sock

        relay_to_ssl =
          spawn(fn ->
            :ok = :gen_tcp.send(local_client, buffered)
            relay_loop(remote, :gen_tcp, local_client, :gen_tcp)
          end)

        relay_from_ssl =
          spawn(fn ->
            relay_loop(local_client, :gen_tcp, remote, :gen_tcp)
          end)

        maybe_link_relays(relay_to_ssl, relay_from_ssl)

        case :ssl.handshake(local_server, tls_opts || [], timeout) do
          {:ok, ssl_sock} ->
            {:ok, %{conn | transport: :ssl, sock: ssl_sock, buffer: <<>>}}

          {:error, reason} ->
            close_raw(:gen_tcp, local_client)
            close_raw(:gen_tcp, remote)
            {:error, reason}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp maybe_link_relays(a, b) do
    Process.monitor(a)
    Process.monitor(b)
    :ok
  end

  defp relay_loop(from_sock, from_transport, to_sock, to_transport) do
    case from_transport do
      :gen_tcp ->
        case :gen_tcp.recv(from_sock, 0) do
          {:ok, data} ->
            case to_transport do
              :gen_tcp -> :gen_tcp.send(to_sock, data)
              :ssl -> :ssl.send(to_sock, data)
            end

            relay_loop(from_sock, from_transport, to_sock, to_transport)

          {:error, _} ->
            :ok
        end

      :ssl ->
        case :ssl.recv(from_sock, 0) do
          {:ok, data} ->
            case to_transport do
              :gen_tcp -> :gen_tcp.send(to_sock, data)
              :ssl -> :ssl.send(to_sock, data)
            end

            relay_loop(from_sock, from_transport, to_sock, to_transport)

          {:error, _} ->
            :ok
        end
    end
  end

  # --- AUTHENTICATE / SASL ---------------------------------------------------

  defp handle_authenticate(tag, args, conn) do
    case args do
      [mech_token | rest] ->
        case token_string(mech_token) do
          nil ->
            {:error, syntax("expected SASL mechanism"), conn}

          mech ->
            mechanism = String.upcase(mech)

            case parse_optional_sasl_initial(rest) do
              {:ok, initial} ->
                case check_state(conn, :not_authenticated) do
                  {:error, error} ->
                    {:error, error, conn}

                  {:ok, conn} ->
                    case check_can_auth(conn) do
                      :ok -> run_sasl(conn, tag, mechanism, initial)
                      {:error, error} -> {:error, error, conn}
                    end
                end

              {:error, :malformed} ->
                {:error, %Error{type: :bad, text: "Malformed SASL response"}, conn}

              {:error, :syntax} ->
                {:error, syntax("expected SASL initial response"), conn}
            end
        end

      [] ->
        {:error, syntax("expected SASL mechanism"), conn}
    end
  end

  defp parse_optional_sasl_initial([]), do: {:ok, :none}

  defp parse_optional_sasl_initial([token]) do
    case token_string(token) do
      nil ->
        {:error, :syntax}

      "=" ->
        {:ok, {:initial, <<>>}}

      value ->
        case Base.decode64(value) do
          {:ok, decoded} -> {:ok, {:initial, decoded}}
          :error -> {:error, :malformed}
        end
    end
  end

  defp parse_optional_sasl_initial(_more), do: {:error, :syntax}

  defp check_can_auth(conn) do
    if can_auth?(conn) do
      :ok
    else
      {:error, %Error{type: :no, code: :privacyrequired, text: "TLS is required to authenticate"}}
    end
  end

  defp run_sasl(conn, tag, mechanism, initial) do
    if session_export?(conn.session, :authenticate, 2) do
      case dispatch_session(conn, :authenticate, [mechanism]) do
        {:ok, session, sasl_server} ->
          conn = %{conn | session: session}

          response =
            case initial do
              :none -> nil
              {:initial, data} -> data
            end

          custom_sasl_step(conn, tag, mechanism, sasl_server, response)

        {:error, reason} ->
          {:error, reason, conn}

        other ->
          {:error, other, conn}
      end
    else
      if mechanism == "PLAIN" do
        run_sasl_plain(conn, tag, initial)
      else
        {:error, %Error{type: :no, text: "SASL mechanism not supported"}, conn}
      end
    end
  end

  defp run_sasl_plain(conn, tag, initial) do
    case initial do
      {:initial, data} ->
        finish_plain(conn, tag, data)

      :none ->
        write(conn, "+ \r\n")

        case read_sasl_line(conn) do
          {:ok, data, conn} -> finish_plain(conn, tag, data)
          {:cancel, conn} -> {:error, %Error{type: :bad, text: "AUTHENTICATE cancelled"}, conn}
          {:error, error, conn} -> {:error, error, conn}
          {:eof, conn} -> {:close, %{conn | closed: true}}
        end
    end
  end

  defp finish_plain(conn, tag, response) do
    case split_plain_response(response) do
      {:ok, authzid, username, password} ->
        if authzid != "" and authzid != username do
          {:error,
           %Error{type: :no, code: :authorizationfailed, text: "SASL identity not supported"},
           conn}
        else
          case dispatch_session(conn, :login, [username, password]) do
            {:ok, session} ->
              conn = %{conn | session: session, state: :authenticated}
              write_capability_ok(conn, tag, "PLAIN authentication successful")
              {:no_auto, conn}

            {:error, reason} ->
              {:error, reason, conn}

            other ->
              {:error, other, conn}
          end
        end

      :error ->
        {:error, %Error{type: :bad, text: "Malformed SASL response"}, conn}
    end
  end

  defp split_plain_response(data) when is_binary(data) do
    case String.split(data, <<0>>) do
      [authzid, username, password] -> {:ok, authzid, username, password}
      _ -> :error
    end
  end

  defp custom_sasl_step(conn, tag, mechanism, sasl_server, response) do
    case call_sasl_step(sasl_server, response) do
      {:continue, challenge} ->
        send_and_read_sasl(conn, tag, mechanism, sasl_server, challenge)

      {:continue, challenge, next_server} ->
        send_and_read_sasl(conn, tag, mechanism, next_server, challenge)

      {:ok, nil} ->
        finish_custom_auth(conn, tag, mechanism)

      {:ok, new_session} ->
        finish_custom_auth(%{conn | session: new_session}, tag, mechanism)

      :ok ->
        finish_custom_auth(conn, tag, mechanism)

      {:error, reason} ->
        {:error, reason, conn}

      _other ->
        {:error, %Error{type: :no, code: :serverbug, text: "Invalid SASL server"}, conn}
    end
  end

  defp send_and_read_sasl(conn, tag, mechanism, sasl_server, challenge) do
    write_sasl_challenge(conn, challenge)

    case read_sasl_line(conn) do
      {:ok, data, conn} ->
        custom_sasl_step(conn, tag, mechanism, sasl_server, data)

      {:cancel, conn} ->
        {:error, %Error{type: :bad, text: "AUTHENTICATE cancelled"}, conn}

      {:error, error, conn} ->
        {:error, error, conn}

      {:eof, conn} ->
        {:close, %{conn | closed: true}}
    end
  end

  defp call_sasl_step(fun, data) when is_function(fun, 1), do: fun.(data)

  defp call_sasl_step({module, state}, data) when is_atom(module) do
    Code.ensure_loaded?(module)

    cond do
      function_exported?(module, :next, 2) -> module.next(state, data)
      function_exported?(module, :step, 2) -> module.step(state, data)
      true -> {:error, %Error{type: :no, code: :serverbug, text: "Invalid SASL server"}}
    end
  end

  defp call_sasl_step(_other, _data) do
    {:error, %Error{type: :no, code: :serverbug, text: "Invalid SASL server"}}
  end

  defp write_sasl_challenge(conn, nil), do: write(conn, "+ \r\n")

  defp write_sasl_challenge(conn, challenge) when is_binary(challenge) do
    if challenge == "" do
      write(conn, "+ \r\n")
    else
      write(conn, ["+ ", Base.encode64(challenge), "\r\n"])
    end

    :ok
  end

  defp finish_custom_auth(conn, tag, mechanism) do
    conn = %{conn | state: :authenticated}
    write_capability_ok(conn, tag, mechanism <> " authentication successful")
    {:no_auto, conn}
  end

  defp read_sasl_line(conn) do
    case take_line(conn) do
      {:ok, line, conn} ->
        if line == "*" do
          {:cancel, conn}
        else
          data =
            if line == "=" do
              {:ok, <<>>}
            else
              Base.decode64(line)
            end

          case data do
            {:ok, decoded} -> {:ok, decoded, conn}
            :error -> {:error, %Error{type: :bad, text: "Malformed SASL response"}, conn}
          end
        end

      {:eof, conn} ->
        {:eof, conn}
    end
  end

  # Reads one CRLF/LF-terminated line from the connection buffer.
  defp take_line(conn) do
    case :binary.match(conn.buffer, "\n") do
      {index, 1} ->
        raw = binary_part(conn.buffer, 0, index)
        rest = binary_part(conn.buffer, index + 1, byte_size(conn.buffer) - index - 1)

        line =
          case raw do
            <<prefix::binary-size(byte_size(raw) - 1), ?\r>> when byte_size(raw) > 0 -> prefix
            _ -> raw
          end

        {:ok, line, %{conn | buffer: rest}}

      :nomatch ->
        case recv(conn, @cmd_read_timeout) do
          {:ok, data} ->
            take_line(%{conn | buffer: conn.buffer <> data})

          {:eof} ->
            {:eof, conn}
        end
    end
  end

  defp handle_unauthenticate(conn) do
    with {:ok, conn} <- check_state(conn, :authenticated) do
      if session_export?(conn.session, :unauthenticate, 1) do
        case dispatch_session(conn, :unauthenticate, []) do
          {:ok, session} ->
            conn = %{
              conn
              | session: session,
                state: :not_authenticated,
                enabled: MapSet.new(),
                read_only: false
            }

            {:ok, conn}

          {:error, reason} ->
            {:error, reason, conn}

          other ->
            {:error, other, conn}
        end
      else
        {:error, client_bug("UNAUTHENTICATE is not supported"), conn}
      end
    end
  end

  defp handle_login(tag, args, conn) do
    with {:ok, username, rest} <- take_string(args, "expected username"),
         {:ok, password, []} <- take_string(rest, "expected password"),
         {:ok, conn} <- check_state(conn, :not_authenticated),
         :ok <- check_can_auth(conn) do
      case dispatch_session(conn, :login, [username, password]) do
        {:ok, session} ->
          conn = %{conn | session: session, state: :authenticated}
          write_capability_status(conn, tag, :ok, "Logged in")
          {:no_auto, conn}

        {:error, reason} ->
          {:error, reason, conn}

        other ->
          {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp handle_enable(args, conn) do
    with {:ok, conn} <- check_state(conn, :authenticated) do
      requested =
        args
        |> Enum.map(fn token ->
          case token_string(token) do
            nil -> nil
            value -> String.upcase(value)
          end
        end)

      if Enum.any?(requested, &(&1 == nil)) do
        {:error, syntax("expected capability"), conn}
      else
        enabled =
          requested
          |> Enum.filter(fn cap -> cap in ["IMAP4REV2", "UTF8=ACCEPT"] end)

        conn = %{conn | enabled: MapSet.union(conn.enabled, MapSet.new(enabled))}
        line = ["* ENABLED", Enum.map(enabled, fn cap -> [" ", cap] end), "\r\n"]
        write(conn, line)
        {:ok, conn}
      end
    end
  end

  defp handle_create(args, conn) do
    with {:ok, mailbox, rest} <- decode_mailbox_arg(args, conn, "expected mailbox"),
         {:ok, special_use, []} <- parse_create_options(rest),
         {:ok, conn} <- check_state(conn, :authenticated) do
      options = %CreateOptions{special_use: special_use}

      case dispatch_session(conn, :create, [mailbox, options]) do
        {:ok, session} -> {:ok, %{conn | session: session}}
        {:error, reason} -> {:error, reason, conn}
        other -> {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp parse_create_options([]), do: {:ok, [], []}

  defp parse_create_options([param_list | rest]) when is_list(param_list) do
    case param_list do
      [name | attrs_rest] when is_binary(name) ->
        if String.upcase(name) == "USE" do
          case attrs_rest do
            [attrs] when is_list(attrs) ->
              with {:ok, parsed} <- parse_mailbox_attrs(attrs) do
                {:ok, parsed, rest}
              end

            _ ->
              {:error, client_bug("unknown CREATE parameter")}
          end
        else
          {:error, client_bug("unknown CREATE parameter")}
        end

      _ ->
        {:error, client_bug("unknown CREATE parameter")}
    end
  end

  defp parse_create_options(_rest), do: {:error, client_bug("unknown CREATE parameter")}

  defp parse_mailbox_attrs(tokens) do
    Enum.reduce_while(tokens, {:ok, []}, fn token, {:ok, acc} ->
      case token_string(token) do
        nil ->
          {:halt, {:error, syntax("expected mailbox attribute")}}

        value ->
          case Decoder.flag([value]) do
            {:ok, flag, []} -> {:cont, {:ok, acc ++ [flag]}}
            _ -> {:halt, {:error, syntax("expected mailbox attribute")}}
          end
      end
    end)
  end

  defp handle_single_mailbox(args, conn, action) do
    with {:ok, mailbox, []} <- decode_mailbox_arg(args, conn, "expected mailbox"),
         {:ok, conn} <- check_state(conn, :authenticated) do
      case dispatch_session(conn, action, [mailbox]) do
        {:ok, session} -> {:ok, %{conn | session: session}}
        {:error, reason} -> {:error, reason, conn}
        other -> {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp handle_rename(args, conn) do
    with {:ok, old_name, rest} <- decode_mailbox_arg(args, conn, "expected mailbox"),
         {:ok, new_name, []} <- decode_mailbox_arg(rest, conn, "expected new mailbox"),
         {:ok, conn} <- check_state(conn, :authenticated) do
      options = %RenameOptions{}

      case dispatch_session(conn, :rename, [old_name, new_name, options]) do
        {:ok, session} -> {:ok, %{conn | session: session}}
        {:error, reason} -> {:error, reason, conn}
        other -> {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp decode_mailbox_arg([], _conn, message), do: {:error, message}

  defp decode_mailbox_arg([token | rest], conn, message) do
    case token_string(token) do
      nil ->
        {:expect_string, message}

      value ->
        {:ok, Wire.decode_mailbox(value, utf8?(conn)), rest}
    end
  end

  defp take_string([token | rest], message) do
    case token_string(token) do
      nil -> {:error, message}
      value -> {:ok, value, rest}
    end
  end

  defp take_string([], message), do: {:error, message}

  defp handle_status(args, conn) do
    with {:ok, mailbox, [item_list]} <- decode_mailbox_arg(args, conn, "expected mailbox"),
         {:ok, options} <- parse_status_items_list(item_list),
         :ok <- check_status_recent_allowed(options, conn),
         {:ok, conn} <- check_state(conn, :authenticated) do
      case dispatch_session(conn, :status, [mailbox, options]) do
        {:ok, session, data} ->
          conn = %{conn | session: session}
          writer = %ListWriter{sink: sink(conn), utf8?: utf8?(conn)}
          write(conn, ListWriter.status_line(writer, data, options))
          {:ok, conn}

        {:error, reason} ->
          {:error, reason, conn}

        other ->
          {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp check_status_recent_allowed(options, conn) do
    available = Map.get(conn.server, :caps, MapSet.new(["IMAP4REV1"]))

    if options.num_recent and not MapSet.member?(available, "IMAP4REV1") do
      {:error, %Error{type: :bad, text: "Unknown STATUS data item"}}
    else
      :ok
    end
  end

  defp parse_status_items_list(list) when is_list(list) do
    parse_status_items(list, %StatusOptions{})
  end

  defp parse_status_items_list(_), do: {:error, syntax("expected STATUS data item list")}

  defp parse_status_items([], options), do: {:ok, options}

  defp parse_status_items([token | rest], options) do
    case token_string(token) do
      nil ->
        {:error, syntax("expected STATUS data item")}

      name ->
        case status_item(String.upcase(name), options) do
          {:ok, options} -> parse_status_items(rest, options)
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

  defp decode_mailbox_arg_soft([token | rest]) do
    case token_string(token) do
      nil -> {:error, "expected mailbox"}
      value -> {:ok, value, rest}
    end
  end

  defp decode_mailbox_arg_soft([]), do: {:error, "expected mailbox"}

  defp handle_list(args, conn) do
    with {:ok, options, rest} <- parse_list_select_opts(args),
         {:ok, ref_token, rest} <- decode_mailbox_arg_soft(rest),
         {:ok, patterns, rest} <- parse_list_patterns(rest),
         {:ok, options} <- parse_list_return(rest, options),
         :ok <- validate_list_options(options),
         {:ok, conn} <- check_state(conn, :authenticated) do
      ref = Wire.decode_mailbox(ref_token, utf8?(conn))
      patterns = Enum.map(patterns, &Wire.decode_mailbox(&1, utf8?(conn)))
      writer = %ListWriter{sink: sink(conn), options: options, utf8?: utf8?(conn)}

      case dispatch_session(conn, :list, [conn, writer, ref, patterns, options]) do
        {:ok, session} -> {:ok, %{conn | session: session}}
        {:error, reason} -> {:error, reason, conn}
        other -> {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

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
                with {:ok, status_options} <- parse_status_items_list(status_list) do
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

  defp handle_lsub(args, conn) do
    with {:ok, ref_token, rest} <- decode_mailbox_arg_soft(args),
         {:ok, pattern_token, []} <- decode_mailbox_arg_soft(rest),
         {:ok, conn} <- check_state(conn, :authenticated) do
      ref = Wire.decode_mailbox(ref_token, utf8?(conn))
      pattern = Wire.decode_mailbox(pattern_token, utf8?(conn))

      options = %ListOptions{select_subscribed: true, select_recursive_match: true}
      writer = %ListWriter{sink: sink(conn), options: options, lsub: true, utf8?: utf8?(conn)}

      case dispatch_session(conn, :list, [conn, writer, ref, [pattern], options]) do
        {:ok, session} -> {:ok, %{conn | session: session}}
        {:error, reason} -> {:error, reason, conn}
        other -> {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp handle_namespace(conn) do
    with {:ok, conn} <- check_state(conn, :authenticated) do
      if session_export?(conn.session, :namespace, 1) do
        case dispatch_session(conn, :namespace, []) do
          {:ok, session, data} ->
            conn = %{conn | session: session}
            write_namespace(conn, data)
            {:ok, conn}

          {:error, reason} ->
            {:error, reason, conn}

          other ->
            {:error, other, conn}
        end
      else
        {:error, client_bug("NAMESPACE is not supported"), conn}
      end
    end
  end

  defp write_namespace(conn, data) do
    write(conn, [
      "* NAMESPACE ",
      namespace_list(data.personal),
      " ",
      namespace_list(data.other),
      " ",
      namespace_list(data.shared),
      "\r\n"
    ])
  end

  defp namespace_list(nil), do: "NIL"
  defp namespace_list([]), do: "()"

  defp namespace_list(list) when is_list(list) do
    items =
      Enum.map(list, fn descriptor ->
        prefix = Map.get(descriptor, :prefix, "")
        delim = Map.get(descriptor, :delim)

        delim_part =
          if delim in [nil, ""] do
            "NIL"
          else
            Wire.quoted(to_string(delim))
          end

        ["(", Wire.string(prefix || ""), " ", delim_part, ")"]
      end)

    ["(", Enum.intersperse(items, " "), ")"]
  end

  defp handle_idle(tag, conn) do
    with {:ok, conn} <- check_state(conn, :authenticated) do
      write(conn, "+ idling\r\n")

      stop = make_ref()
      parent = self()

      idle_writer = %UpdateWriter{
        sink: fn data -> send(parent, {:idle_write, data}) end,
        allow_expunge: true,
        imap4rev2: rev2_enabled?(conn)
      }

      task =
        spawn(fn ->
          result =
            try do
              Session.dispatch(conn.session, :idle, [idle_writer, stop])
            rescue
              exception -> {:error, exception}
            catch
              kind, reason -> {:error, {kind, reason}}
            end

          send(parent, {:idle_done, self(), result})
        end)

      case idle_wait(conn, task, stop, nil, false) do
        {:line, line, conn, task_result} ->
          if line == "DONE" do
            send(task, {:stop_idle, stop})

            result =
              case task_result do
                {:ok, result} -> result
                nil -> wait_idle_done(conn, task, stop)
              end

            write_idle_result(conn, tag, result)
          else
            send(task, {:stop_idle, stop})
            if task_result == nil, do: wait_idle_done(conn, task, stop)

            write_error(
              conn,
              tag,
              client_bug("Syntax error: expected DONE to end IDLE command")
            )

            {:no_auto, conn}
          end

        {:eof, conn, _task_result} ->
          send(task, {:stop_idle, stop})
          Process.exit(task, :kill)
          {:close, %{conn | closed: true}}
      end
    end
  end

  defp wait_idle_done(conn, task, stop) do
    receive do
      {:idle_write, data} ->
        write(conn, data)
        wait_idle_done(conn, task, stop)

      {:idle_done, ^task, result} ->
        result
    after
      5_000 -> {:error, :timeout}
    end
  end

  defp write_idle_result(conn, tag, {:ok, session}) do
    conn = %{conn | session: session}
    write_status(conn, tag, :ok, nil, "IDLE completed")
    {:no_auto, conn}
  end

  defp write_idle_result(conn, tag, {:ok, session, _result}) do
    conn = %{conn | session: session}
    write_status(conn, tag, :ok, nil, "IDLE completed")
    {:no_auto, conn}
  end

  defp write_idle_result(conn, tag, {:error, reason}) do
    write_error(conn, tag, reason)
    {:no_auto, conn}
  end

  defp write_idle_result(conn, tag, other) do
    write_error(conn, tag, other)
    {:no_auto, conn}
  end

  defp idle_wait(conn, task, stop, task_result, active?) do
    case extract_line(conn) do
      {:line, line, conn} ->
        {:line, line, conn, task_result}

      :more ->
        active? =
          if active? do
            true
          else
            set_active(conn, :once)
            true
          end

        receive do
          {:tcp, _sock, data} ->
            idle_wait(%{conn | buffer: conn.buffer <> data}, task, stop, task_result, false)

          {:ssl, _sock, data} ->
            idle_wait(%{conn | buffer: conn.buffer <> data}, task, stop, task_result, false)

          {:tcp_closed, _sock} ->
            {:eof, conn, task_result}

          {:ssl_closed, _sock} ->
            {:eof, conn, task_result}

          {:tcp_error, _sock, _reason} ->
            {:eof, conn, task_result}

          {:ssl_error, _sock, _reason} ->
            {:eof, conn, task_result}

          {:idle_write, data} ->
            write(conn, data)
            idle_wait(conn, task, stop, task_result, active?)

          {:idle_done, ^task, result} ->
            idle_wait(conn, task, stop, {:ok, result}, active?)
        after
          @idle_timeout ->
            {:eof, conn, task_result}
        end
    end
  end

  defp extract_line(conn) do
    case :binary.match(conn.buffer, "\n") do
      {index, 1} ->
        raw = binary_part(conn.buffer, 0, index)
        rest = binary_part(conn.buffer, index + 1, byte_size(conn.buffer) - index - 1)

        line =
          case raw do
            <<prefix::binary-size(byte_size(raw) - 1), ?\r>> when byte_size(raw) > 0 -> prefix
            _ -> raw
          end

        {:line, line, %{conn | buffer: rest}}

      :nomatch ->
        :more
    end
  end

  defp set_active(conn, mode) do
    case conn.transport do
      :gen_tcp -> :inet.setopts(conn.sock, active: mode)
      :ssl -> :ssl.setopts(conn.sock, active: mode)
    end
  end

  defp handle_select(tag, args, conn, read_only) do
    with {:ok, mailbox, []} <- decode_mailbox_arg(args, conn, "expected mailbox"),
         {:ok, conn} <- check_state(conn, :authenticated) do
      case close_previous_mailbox(conn) do
        {:ok, conn} ->
          options = %SelectOptions{read_only: read_only}

          case dispatch_session(conn, :select, [mailbox, options]) do
            {:ok, session, data} ->
              conn = %{conn | session: session}
              write_select_data(conn, data)
              conn = %{conn | state: :selected, read_only: read_only or data.read_only == true}
              code = select_code(read_only, data.read_only == true)
              cmd = if read_only, do: "EXAMINE", else: "SELECT"
              write_status(conn, tag, :ok, code, cmd <> " completed")
              {:no_auto, conn}

            {:error, reason} ->
              {:error, reason, conn}

            other ->
              {:error, other, conn}
          end

        {:error, reason, conn} ->
          {:error, reason, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp close_previous_mailbox(conn) do
    if conn.state == :selected do
      case dispatch_session(conn, :unselect, []) do
        {:ok, session} ->
          conn = %{conn | session: session, state: :authenticated, read_only: false}
          write_status(conn, "", :ok, "CLOSED", "Previous mailbox is now closed")
          {:ok, conn}

        {:error, reason} ->
          {:error, reason, conn}

        other ->
          {:error, other, conn}
      end
    else
      {:ok, conn}
    end
  end

  defp select_code(true, _data_read_only), do: "READ-ONLY"
  defp select_code(false, true), do: "READ-ONLY"
  defp select_code(false, false), do: "READ-WRITE"

  defp write_select_data(conn, data) do
    write(conn, ["* ", Integer.to_string(data.num_messages || 0), " EXISTS\r\n"])

    if not rev2_enabled?(conn) and
         MapSet.member?(Map.get(conn.server, :caps, MapSet.new(["IMAP4REV1"])), "IMAP4REV1") do
      write(conn, ["* ", Integer.to_string(data.num_recent || 0), " RECENT\r\n"])

      if data.first_unseen not in [nil, 0] do
        write(conn, [
          "* OK [UNSEEN ",
          Integer.to_string(data.first_unseen),
          "] First unseen message\r\n"
        ])
      end
    end

    write(conn, [
      "* OK [UIDVALIDITY ",
      Integer.to_string(data.uid_validity || 0),
      "] UIDs valid\r\n"
    ])

    write(conn, [
      "* OK [UIDNEXT ",
      Integer.to_string(data.uid_next || 0),
      "] Predicted next UID\r\n"
    ])

    write(conn, ["* FLAGS ", Wire.flag_list(data.flags || []), "\r\n"])

    write(conn, [
      "* OK [PERMANENTFLAGS ",
      Wire.flag_list(data.permanent_flags || []),
      "] Permanent flags\r\n"
    ])

    list_data = Map.get(data, :list)

    if list_data != nil do
      writer = %ListWriter{sink: sink(conn), utf8?: utf8?(conn)}
      ListWriter.write_list(writer, list_data)
    end

    :ok
  end

  defp handle_unselect(conn, expunge) do
    with {:ok, conn} <- check_state(conn, :selected) do
      expunge_result =
        if expunge and not conn.read_only do
          # CLOSE must not send untagged EXPUNGE responses for the closing
          # session. The callback receives a discard writer while other
          # sessions still receive tracker updates.
          discard_writer = %ExpungeWriter{sink: fn _ -> :ok end}

          case dispatch_session(conn, :expunge, [discard_writer, nil]) do
            {:ok, session} -> {:ok, %{conn | session: session}}
            {:error, reason} -> {:error, reason, conn}
            other -> {:error, other, conn}
          end
        else
          {:ok, conn}
        end

      with {:ok, conn} <- expunge_result do
        case dispatch_session(conn, :unselect, []) do
          {:ok, session} ->
            conn = %{conn | session: session, state: :authenticated, read_only: false}
            {:ok, conn}

          {:error, reason} ->
            {:error, reason, conn}

          other ->
            {:error, other, conn}
        end
      end
    end
  end

  defp handle_append(tag, args, conn) do
    with {:ok, mailbox, rest} <- decode_mailbox_arg(args, conn, "expected mailbox"),
         {:ok, flags, rest} <- parse_append_flags(rest),
         {:ok, time, rest} <- parse_append_time(rest),
         {:ok, data, rest} <- parse_append_literal(rest) do
      if rest != [] do
        {:error, client_bug("Unknown APPEND data extension"), conn}
      else
        case check_state(conn, :authenticated) do
          {:error, reason} ->
            {:error, reason, conn}

          {:ok, conn} ->
            options = %AppendOptions{flags: flags, time: time}

            case dispatch_session(conn, :append, [conn, mailbox, data, options]) do
              {:ok, session, append_data} ->
                conn = %{conn | session: session}
                _ = poll(conn, true)
                write_append_ok(conn, tag, append_data)
                {:no_auto, conn}

              {:error, reason} ->
                {:error, reason, conn}

              other ->
                {:error, other, conn}
            end
        end
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp append_limit(conn) do
    if session_export?(conn.session, :append_limit, 0) do
      {module, _state} = Session.split(conn.session)
      module.append_limit()
    else
      100 * 1024 * 1024
    end
  end

  defp parse_append_flags([list | rest]) when is_list(list) do
    case Decoder.flag_list([list]) do
      {:ok, flags, []} -> {:ok, flags, rest}
      {:error, message} -> {:error, syntax(message)}
    end
  end

  defp parse_append_flags(rest), do: {:ok, [], rest}

  defp parse_append_time([token | rest] = tokens) do
    case token_string(token) do
      nil ->
        if token == nil do
          {:ok, nil, rest}
        else
          {:ok, nil, tokens}
        end

      value ->
        case ExImap.Dates.parse_date_time(value) do
          nil -> {:ok, nil, tokens}
          time -> {:ok, time, rest}
        end
    end
  end

  defp parse_append_time([]), do: {:ok, nil, []}

  defp parse_append_literal([{:str, data} | rest]) when is_binary(data) do
    {:ok, data, rest}
  end

  defp parse_append_literal([utf8, [{:str, data}] | rest])
       when is_binary(utf8) and is_binary(data) do
    if String.upcase(utf8) == "UTF8" do
      {:ok, data, rest}
    else
      {:error, client_bug("Unknown APPEND data extension")}
    end
  end

  defp parse_append_literal(_), do: {:error, "expected literal"}

  defp write_append_ok(conn, tag, nil) do
    write_status(conn, tag, :ok, nil, "APPEND completed")
  end

  defp write_append_ok(conn, tag, data) do
    if data.uid != nil and data.uid_validity != nil do
      write(
        conn,
        Wire.status_line(
          tag,
          "OK",
          "APPENDUID #{data.uid_validity} #{data.uid}",
          "APPEND completed"
        )
      )
    else
      write_status(conn, tag, :ok, nil, "APPEND completed")
    end
  end

  # --- FETCH -----------------------------------------------------------------

  defp handle_fetch(args, conn, kind) do
    with {:ok, set, rest} <- Decoder.num_set(args),
         {:ok, options, writer_options} <- parse_fetch_items(rest),
         {:ok, conn} <- check_state(conn, :selected) do
      options = if kind == :uid, do: %{options | uid: true}, else: options
      num_set = %NumSet{kind: kind, set: set}
      writer = %FetchWriter{sink: sink(conn), options: fetch_writer_options(writer_options)}

      case dispatch_session(conn, :fetch, [writer, num_set, options]) do
        {:ok, session} -> {:ok, %{conn | session: session}}
        {:error, reason} -> {:error, reason, conn}
        other -> {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp fetch_writer_options(writer_options) do
    %{
      body_structure: %{
        extended: Map.get(writer_options, :extended, false),
        non_extended: Map.get(writer_options, :non_extended, false)
      },
      obsolete: Map.get(writer_options, :obsolete, %{})
    }
  end

  defp parse_fetch_items([]), do: {:error, "expected FETCH data item"}

  defp parse_fetch_items([list | rest]) when is_list(list) and rest == [] do
    if list == [] do
      {:error, "expected FETCH data item"}
    else
      parse_fetch_item_list(list, %FetchOptions{}, %{
        extended: false,
        non_extended: false,
        obsolete: %{}
      })
    end
  end

  defp parse_fetch_items([list | _rest]) when is_list(list) do
    _ = list
    {:error, "unexpected arguments after FETCH data item list"}
  end

  defp parse_fetch_items([token | rest]) do
    case token_string(token) do
      nil ->
        {:error, "expected FETCH data item"}

      name ->
        if rest == [] do
          case String.upcase(name) do
            "ALL" ->
              options = %FetchOptions{
                flags: true,
                internal_date: true,
                rfc822_size: true,
                envelope: true
              }

              {:ok, options, %{extended: false, non_extended: false, obsolete: %{}}}

            "FAST" ->
              options = %FetchOptions{flags: true, internal_date: true, rfc822_size: true}
              {:ok, options, %{extended: false, non_extended: false, obsolete: %{}}}

            "FULL" ->
              options = %FetchOptions{
                flags: true,
                internal_date: true,
                rfc822_size: true,
                envelope: true,
                body_structure: %FetchItemBodyStructure{extended: false, non_extended: true}
              }

              {:ok, options, %{extended: false, non_extended: true, obsolete: %{}}}

            _ ->
              parse_single_fetch_item(name, %FetchOptions{}, %{
                extended: false,
                non_extended: false
              })
          end
        else
          {:error, "unexpected arguments after FETCH data item"}
        end
    end
  end

  defp parse_fetch_item_list([], options, writer_options) do
    {:ok, options, Map.put(writer_options, :obsolete, options.obsolete)}
  end

  defp parse_fetch_item_list([token | rest], options, writer_options) do
    case token_string(token) do
      nil ->
        {:error, "expected FETCH data item"}

      name ->
        if String.upcase(name) in ["ALL", "FAST", "FULL"] do
          {:error,
           %Error{type: :bad, code: :clientbug, text: "FETCH macros are not allowed in a list"}}
        else
          case parse_single_fetch_item(name, options, writer_options) do
            {:ok, options, writer_options} ->
              parse_fetch_item_list(rest, options, writer_options)

            {:error, _} = error ->
              error
          end
        end
    end
  end

  defp parse_single_fetch_item(raw_name, options, writer_options) do
    upper = String.upcase(raw_name)

    cond do
      upper == "BODYSTRUCTURE" ->
        options = set_body_structure(options, true)
        {:ok, options, %{writer_options | extended: true}}

      upper == "ENVELOPE" ->
        {:ok, %{options | envelope: true}, writer_options}

      upper == "FLAGS" ->
        {:ok, %{options | flags: true}, writer_options}

      upper == "INTERNALDATE" ->
        {:ok, %{options | internal_date: true}, writer_options}

      upper == "RFC822.SIZE" ->
        {:ok, %{options | rfc822_size: true}, writer_options}

      upper == "UID" ->
        {:ok, %{options | uid: true}, writer_options}

      upper == "RFC822" ->
        section = %FetchItemBodySection{
          part: [],
          specifier: :none,
          peek: false,
          obsolete: "RFC822"
        }

        add_body_section(options, writer_options, section)

      upper == "RFC822.PEEK" ->
        section = %FetchItemBodySection{
          part: [],
          specifier: :none,
          peek: true,
          obsolete: "RFC822.PEEK"
        }

        add_body_section(options, writer_options, section)

      upper == "RFC822.HEADER" ->
        section = %FetchItemBodySection{
          part: [],
          specifier: :header,
          peek: true,
          obsolete: "RFC822.HEADER"
        }

        add_body_section(options, writer_options, section)

      upper == "RFC822.TEXT" ->
        section = %FetchItemBodySection{
          part: [],
          specifier: :text,
          peek: false,
          obsolete: "RFC822.TEXT"
        }

        add_body_section(options, writer_options, section)

      String.starts_with?(upper, "BINARY.SIZE[") ->
        parse_binary_section_size(raw_name, upper, options, writer_options)

      String.starts_with?(upper, "BINARY[") ->
        parse_binary_section(raw_name, upper, options, writer_options, false)

      String.starts_with?(upper, "BINARY.PEEK[") ->
        parse_binary_section(raw_name, upper, options, writer_options, true)

      upper == "BODY" ->
        options = set_body_structure(options, false)
        {:ok, options, %{writer_options | non_extended: true}}

      String.starts_with?(upper, "BODY.PEEK[") ->
        parse_body_section(raw_name, upper, options, writer_options, true)

      String.starts_with?(upper, "BODY[") ->
        parse_body_section(raw_name, upper, options, writer_options, false)

      true ->
        {:error, %Error{type: :bad, code: :clientbug, text: "Unknown FETCH data item"}}
    end
  end

  defp set_body_structure(options, extended) do
    if options.body_structure == nil or extended do
      %{
        options
        | body_structure: %FetchItemBodyStructure{extended: extended, non_extended: not extended}
      }
    else
      options
    end
  end

  defp add_body_section(options, writer_options, section) do
    key = Wire.body_section_key(section)

    obsolete =
      if section.obsolete == nil do
        options.obsolete
      else
        Map.put(options.obsolete, key, section.obsolete)
      end

    options = %{options | body_section: options.body_section ++ [section], obsolete: obsolete}
    writer_options = Map.put(writer_options, :obsolete, obsolete)
    {:ok, options, writer_options}
  end

  defp parse_binary_section_size(_raw_name, upper, options, writer_options) do
    with {:ok, part} <- parse_bracket_part(upper, "BINARY.SIZE[") do
      section = %FetchItemBinarySectionSize{part: part}
      options = %{options | binary_section_size: options.binary_section_size ++ [section]}
      {:ok, options, writer_options}
    end
  end

  defp parse_binary_section(_raw_name, upper, options, writer_options, peek) do
    prefix = if peek, do: "BINARY.PEEK[", else: "BINARY["

    case parse_bracket_part_with_partial(upper, prefix) do
      {:ok, part, partial} ->
        section = %FetchItemBinarySection{part: part, partial: partial, peek: peek}
        options = %{options | binary_section: options.binary_section ++ [section]}
        {:ok, options, writer_options}

      {:error, _} = error ->
        error
    end
  end

  defp parse_body_section(raw_name, upper, options, writer_options, peek) do
    prefix = if peek, do: "BODY.PEEK[", else: "BODY["

    case parse_bracket_content(raw_name, upper, prefix) do
      {:ok, content, after_rest} ->
        with {:ok, section} <- parse_body_section_content(content),
             {:ok, partial} <- parse_section_partial(after_rest) do
          section = %{section | peek: peek, partial: partial}
          add_body_section(options, writer_options, section)
        end

      {:error, _} = error ->
        error
    end
  end

  defp parse_bracket_part(upper, prefix) do
    with {:ok, part, nil} <- parse_bracket_part_with_partial(upper, prefix) do
      {:ok, part}
    else
      {:ok, _part, _partial} -> {:error, syntax("unexpected data after section")}
      error -> error
    end
  end

  defp parse_bracket_part_with_partial(upper, prefix) do
    with {:ok, content, after_rest} <- parse_bracket_content(upper, upper, prefix),
         {:ok, part, ""} <- parse_part_path(content),
         {:ok, partial} <- parse_section_partial(after_rest) do
      {:ok, part, partial}
    else
      {:ok, _part, _rest} -> {:error, syntax("invalid section part")}
      error -> error
    end
  end

  defp parse_bracket_content(raw, upper, prefix) do
    if String.starts_with?(upper, prefix) do
      rest = binary_part(raw, byte_size(prefix), byte_size(raw) - byte_size(prefix))

      case find_closing_bracket(rest, false, 0) do
        nil ->
          {:error, syntax("expected closing bracket")}

        index ->
          content = binary_part(rest, 0, index)
          after_rest = binary_part(rest, index + 1, byte_size(rest) - index - 1)
          {:ok, content, after_rest}
      end
    else
      {:error, syntax("invalid body section")}
    end
  end

  # Finds the closing ']' of a BODY[...] item, accounting for a header field
  # list in parentheses (which itself contains no brackets, but may contain
  # quoted strings with brackets).
  defp find_closing_bracket(bin, _quoted, index) when index >= byte_size(bin), do: nil

  defp find_closing_bracket(bin, quoted, index) do
    case :binary.at(bin, index) do
      ?" ->
        find_closing_bracket(bin, not quoted, index + 1)

      ?\\ when quoted ->
        find_closing_bracket(bin, quoted, index + 2)

      ?] when not quoted ->
        index

      _ ->
        find_closing_bracket(bin, quoted, index + 1)
    end
  end

  defp parse_part_path(content) do
    parse_part_path_loop(content, [])
  end

  defp parse_part_path_loop(<<>>, acc), do: {:ok, Enum.reverse(acc), ""}
  defp parse_part_path_loop(bin, acc), do: parse_part_number(bin, acc)

  defp parse_part_number(bin, acc) do
    case take_digits(bin) do
      {"", _rest} ->
        {:ok, Enum.reverse(acc), bin}

      {digits, rest} ->
        number = String.to_integer(digits)
        acc = [number | acc]

        case rest do
          <<".", rest2::binary>> -> parse_part_number(rest2, acc)
          _ -> {:ok, Enum.reverse(acc), rest}
        end
    end
  end

  defp parse_section_partial(<<>>), do: {:ok, nil}

  defp parse_section_partial(rest) do
    case Regex.run(~r/^<(\d+)\.(\d+)>(.*)$/, rest) do
      [_, offset, size, tail] ->
        if tail == "" do
          {:ok, {String.to_integer(offset), String.to_integer(size)}}
        else
          {:error, syntax("unexpected data after partial")}
        end

      _ ->
        {:error, syntax("invalid partial range")}
    end
  end

  defp parse_body_section_content(content) do
    {part, rest} = parse_section_part(content)
    rest_upper = String.upcase(rest)

    cond do
      rest_upper == "" ->
        {:ok, %FetchItemBodySection{part: part, specifier: :none}}

      rest_upper == "HEADER" ->
        {:ok, %FetchItemBodySection{part: part, specifier: :header}}

      rest_upper == "TEXT" ->
        {:ok, %FetchItemBodySection{part: part, specifier: :text}}

      rest_upper == "MIME" ->
        {:ok, %FetchItemBodySection{part: part, specifier: :mime}}

      String.starts_with?(rest_upper, "HEADER.FIELDS.NOT") ->
        with {:ok, fields} <- parse_header_fields_list(rest, "HEADER.FIELDS.NOT") do
          {:ok, %FetchItemBodySection{part: part, specifier: :header, header_fields_not: fields}}
        end

      String.starts_with?(rest_upper, "HEADER.FIELDS") ->
        with {:ok, fields} <- parse_header_fields_list(rest, "HEADER.FIELDS") do
          {:ok, %FetchItemBodySection{part: part, specifier: :header, header_fields: fields}}
        end

      true ->
        {:error, %Error{type: :bad, code: :clientbug, text: "unknown body section specifier"}}
    end
  end

  defp parse_section_part(content) do
    case parse_part_numbers_until_specifier(content, []) do
      {part, rest} -> {Enum.reverse(part), rest}
    end
  end

  defp parse_part_numbers_until_specifier(bin, acc) do
    case take_digits(bin) do
      {"", _rest} ->
        {acc, bin}

      {digits, rest} ->
        acc = [String.to_integer(digits) | acc]

        case rest do
          <<".", rest2::binary>> -> parse_part_numbers_until_specifier(rest2, acc)
          _ -> {acc, rest}
        end
    end
  end

  defp take_digits(bin), do: take_digits(bin, [])

  defp take_digits(<<char, rest::binary>>, acc) when char in ?0..?9,
    do: take_digits(rest, [char | acc])

  defp take_digits(bin, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}

  defp parse_header_fields_list(rest, keyword) do
    offset = byte_size(keyword)
    tail = binary_part(rest, offset, byte_size(rest) - offset)
    tail = String.trim_leading(tail)

    case tail do
      <<"(", rest2::binary>> ->
        case String.split(rest2, ")", parts: 2) do
          [inside, after_close] ->
            if String.trim(after_close) == "" do
              parse_header_field_tokens(inside)
            else
              {:error, syntax("unexpected data in HEADER.FIELDS")}
            end

          _ ->
            {:error, syntax("expected closing parenthesis in HEADER.FIELDS")}
        end

      _ ->
        {:error, syntax("expected header field list")}
    end
  end

  defp parse_header_field_tokens(inside) do
    tokens = split_header_tokens(inside, [])

    if tokens == [] do
      {:ok, []}
    else
      {:ok, tokens}
    end
  end

  defp split_header_tokens(bin, acc) do
    bin = skip_ws(bin)

    case bin do
      <<>> ->
        Enum.reverse(acc)

      <<"\"", rest::binary>> ->
        {value, rest} = take_quoted(rest, [])
        split_header_tokens(rest, [value | acc])

      _ ->
        {value, rest} = take_until_ws(bin, [])
        split_header_tokens(rest, [value | acc])
    end
  end

  defp skip_ws(<<" ", rest::binary>>), do: skip_ws(rest)
  defp skip_ws(<<"\t", rest::binary>>), do: skip_ws(rest)
  defp skip_ws(bin), do: bin

  defp take_until_ws(<<>>, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), <<>>}

  defp take_until_ws(<<char, _::binary>> = bin, acc) when char in [?\s, ?\t],
    do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}

  defp take_until_ws(<<char, rest::binary>>, acc), do: take_until_ws(rest, [char | acc])

  defp take_quoted(<<>>, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), <<>>}

  defp take_quoted(<<?\\, char, rest::binary>>, acc), do: take_quoted(rest, [char | acc])

  defp take_quoted(<<"\"", rest::binary>>, acc),
    do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp take_quoted(<<char, rest::binary>>, acc), do: take_quoted(rest, [char | acc])

  # --- STORE -----------------------------------------------------------------

  defp handle_store(args, conn, kind) do
    with {:ok, set, rest} <- Decoder.num_set(args),
         {:ok, item_token, rest} <- take_token(rest, "expected STORE item"),
         {:ok, item_string} <- token_to_string_result(item_token, "expected STORE item"),
         {:ok, flags, []} <- parse_store_flags(rest),
         {:ok, store_flags} <- parse_store_item(item_string, flags),
         {:ok, conn} <- check_state(conn, :selected) do
      num_set = %NumSet{kind: kind, set: set}

      writer = %FetchWriter{
        sink: sink(conn),
        options: fetch_writer_options(%{extended: false, non_extended: false, obsolete: %{}})
      }

      options = %StoreOptions{}

      case dispatch_session(conn, :store, [writer, num_set, store_flags, options]) do
        {:ok, session} -> {:ok, %{conn | session: session}}
        {:error, reason} -> {:error, reason, conn}
        other -> {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp take_token([token | rest], _message), do: {:ok, token, rest}
  defp take_token([], message), do: {:error, message}

  defp token_to_string_result(token, message) do
    case token_string(token) do
      nil -> {:error, message}
      value -> {:ok, value}
    end
  end

  defp parse_store_flags([list | rest]) when is_list(list) and rest == [] do
    case Decoder.flag_list([list]) do
      {:ok, flags, []} -> {:ok, flags, []}
      {:error, message} -> {:error, syntax(message)}
    end
  end

  defp parse_store_flags(tokens) do
    Enum.reduce_while(tokens, {:ok, []}, fn token, {:ok, acc} ->
      case token_string(token) do
        nil ->
          {:halt, {:error, syntax("expected flag")}}

        value ->
          case Decoder.flag([value]) do
            {:ok, flag, []} -> {:cont, {:ok, acc ++ [flag]}}
            _ -> {:halt, {:error, syntax("expected flag")}}
          end
      end
    end)
    |> case do
      {:ok, flags} -> {:ok, flags, []}
      error -> error
    end
  end

  defp parse_store_item(item, flags) do
    upper = String.upcase(item)

    {silent, upper} =
      if String.ends_with?(upper, ".SILENT") do
        {true, binary_part(upper, 0, byte_size(upper) - 7)}
      else
        {false, upper}
      end

    {op, name} =
      case upper do
        <<"+", rest::binary>> -> {:add, rest}
        <<"-", rest::binary>> -> {:remove, rest}
        _ -> {:set, upper}
      end

    if name == "FLAGS" do
      {:ok, %StoreFlags{op: op, silent: silent, flags: flags}}
    else
      {:error, client_bug("STORE can only change FLAGS")}
    end
  end

  # --- COPY / MOVE -----------------------------------------------------------

  defp handle_copy(tag, args, conn, kind) do
    with {:ok, set, rest} <- Decoder.num_set(args),
         {:ok, dest, []} <- decode_mailbox_arg(rest, conn, "expected destination mailbox"),
         {:ok, conn} <- check_state(conn, :selected) do
      num_set = %NumSet{kind: kind, set: set}

      case dispatch_session(conn, :copy, [num_set, dest]) do
        {:ok, session, data} ->
          conn = %{conn | session: session}
          _ = poll(conn, true)
          write_copy_ok(conn, tag, data)
          {:no_auto, conn}

        {:error, reason} ->
          {:error, reason, conn}

        other ->
          {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  defp write_copy_ok(conn, tag, nil) do
    write_status(conn, tag, :ok, nil, "COPY completed")
  end

  defp write_copy_ok(conn, tag, data) do
    src = ExImap.NumSet.new(data.source_uids) |> ExImap.NumSet.to_string()
    dst = ExImap.NumSet.new(data.dest_uids) |> ExImap.NumSet.to_string()

    code = "COPYUID #{data.uid_validity || 0} #{src} #{dst}"
    write_status(conn, tag, :ok, code, "COPY completed")
  end

  defp handle_move(args, conn, kind) do
    with {:ok, set, rest} <- Decoder.num_set(args),
         {:ok, dest, []} <- decode_mailbox_arg(rest, conn, "expected destination mailbox"),
         {:ok, conn} <- check_state(conn, :selected) do
      if session_export?(conn.session, :move, 4) do
        num_set = %NumSet{kind: kind, set: set}
        writer = %MoveWriter{sink: sink(conn)}

        case dispatch_session(conn, :move, [writer, num_set, dest]) do
          {:ok, session} -> {:ok, %{conn | session: session}}
          {:error, reason} -> {:error, reason, conn}
          other -> {:error, other, conn}
        end
      else
        {:error, client_bug("MOVE is not supported"), conn}
      end
    else
      error -> arg_error(error, conn)
    end
  end

  # --- SEARCH ----------------------------------------------------------------

  defp handle_search(tag, args, conn, kind) do
    with {:ok, options, extended, rest} <- parse_search_return(args),
         {:ok, rest} <- parse_search_charset(rest),
         {:ok, criteria, []} <- parse_search_keys(rest, %SearchCriteria{}),
         {:ok, conn} <- check_state(conn, :selected) do
      options =
        if not (options.return_min or options.return_max or options.return_all or
                  options.return_count) do
          %{options | return_all: true}
        else
          options
        end

      case dispatch_session(conn, :search, [kind, criteria, options]) do
        {:ok, session, data} ->
          conn = %{conn | session: session}

          if rev2_enabled?(conn) or extended do
            write_esearch(conn, tag, data, options, kind)
          else
            write_search_classic(conn, data)
          end

          {:ok, conn}

        {:error, reason} ->
          {:error, reason, conn}

        other ->
          {:error, other, conn}
      end
    else
      error -> arg_error(error, conn)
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

  defp write_esearch(conn, tag, data, options, kind) do
    tag_part =
      if tag in [nil, ""] do
        []
      else
        [" (TAG ", Wire.string(tag), ")"]
      end

    uid_part = if kind == :uid, do: [" UID"], else: []

    all_set = data.all

    all_part =
      if options.return_all and all_set != nil and not ExImap.NumSet.empty?(all_set) do
        [" ALL ", ExImap.NumSet.to_string(all_set)]
      else
        []
      end

    min_part =
      if options.return_min and is_integer(data.min) and data.min > 0 do
        [" MIN ", Integer.to_string(data.min)]
      else
        []
      end

    max_part =
      if options.return_max and is_integer(data.max) and data.max > 0 do
        [" MAX ", Integer.to_string(data.max)]
      else
        []
      end

    count_part =
      if options.return_count and is_integer(data.count) do
        [" COUNT ", Integer.to_string(data.count)]
      else
        []
      end

    write(conn, [
      "* ESEARCH",
      tag_part,
      uid_part,
      all_part,
      min_part,
      max_part,
      count_part,
      "\r\n"
    ])
  end

  defp write_search_classic(conn, data) do
    nums =
      if data.all == nil do
        []
      else
        ExImap.NumSet.to_list!(data.all)
      end

    write(conn, ["* SEARCH", Enum.map(nums, fn num -> [" ", Integer.to_string(num)] end), "\r\n"])
  end

  # --- EXPUNGE ---------------------------------------------------------------

  defp handle_expunge(conn, uid_set) do
    with {:ok, conn} <- check_state(conn, :selected) do
      writer = %ExpungeWriter{sink: sink(conn)}

      case dispatch_session(conn, :expunge, [writer, uid_set]) do
        {:ok, session} -> {:ok, %{conn | session: session}}
        {:error, reason} -> {:error, reason, conn}
        other -> {:error, other, conn}
      end
    end
  end
end
