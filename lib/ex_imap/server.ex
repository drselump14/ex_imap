defmodule ExImap.Server do
  @moduledoc """
  Listener and connection supervisor for an IMAP server.

  The server accepts TCP or TLS connections and starts one
  `ExImap.Server.Conn` process per client. The session backend is selected
  with the `:new_session` option, a function receiving the connection handle
  and returning `{:ok, session}` (optionally with a
  `ExImap.Server.GreetingData`).

  ## Options

    * `:new_session` - required callback `fn conn -> {:ok, session} | ... end`
    * `:transport` - `:gen_tcp` (default) or `:ssl`
    * `:port` - listening port, defaults to `0` (an ephemeral port)
    * `:ip` - listening IP tuple, defaults to `{127, 0, 0, 1}`
    * `:caps` - `MapSet` of supported capability names; defaults to
      `MapSet.new(["IMAP4REV1"])`
    * `:tls` - TLS options used for STARTTLS or for the `:ssl` listener
    * `:insecure_auth` - allow authentication without TLS (default `false`)
    * `:debug` - log raw protocol traffic (default `false`)
    * `:logger` - `fn message -> ... end` logging callback

  ## Example

      {:ok, server} =
        ExImap.Server.start_link(
          port: 0,
          insecure_auth: true,
          new_session: fn _conn -> {:ok, ExImap.MemServer.new_session(mem)} end
        )

      port = ExImap.Server.port(server)
      :ok = ExImap.Server.close(server)
  """

  use GenServer

  alias ExImap.Server.Conn

  # The default of 5 makes the system drop clients that connect at the same time.
  @backlog 1024

  defstruct [
    :listen_sock,
    :transport,
    :port,
    :acceptor,
    :new_session,
    :tls,
    :caps,
    :logger,
    :handshake_timeout,
    insecure_auth: false,
    debug: false,
    conns: %{}
  ]

  @type option ::
          {:new_session, (Conn.t() -> term())}
          | {:transport, :gen_tcp | :ssl}
          | {:port, non_neg_integer()}
          | {:ip, :inet.ip_address()}
          | {:caps, MapSet.t()}
          | {:tls, keyword() | nil}
          | {:insecure_auth, boolean()}
          | {:debug, boolean()}
          | {:logger, (String.t() -> term())}
          | {:handshake_timeout, timeout()}

  @type t :: pid() | GenServer.server()

  @doc "Starts a linked IMAP server."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  @doc "Starts an unlinked IMAP server."
  @spec start([option()]) :: GenServer.on_start()
  def start(opts \\ []), do: GenServer.start(__MODULE__, opts)

  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :id, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent
    }
  end

  @doc "Returns the local port the server is listening on."
  @spec port(t()) :: :inet.port_number()
  def port(server), do: GenServer.call(server, :port)

  @doc "Returns the local address the server is listening on."
  @spec address(t()) :: {:ok, {term(), :inet.port_number()}} | {:error, term()}
  def address(server), do: GenServer.call(server, :address)

  @doc """
  Stops accepting new clients, sends `BYE` to connected clients, closes
  their sockets and stops the server.
  """
  @spec close(t()) :: :ok
  def close(server) do
    try do
      GenServer.call(server, :close, 15_000)
    catch
      :exit, _ -> :ok
    end
  end

  @doc """
  Whether a mailbox name matches a LIST reference and pattern. `delim` is the
  hierarchy delimiter, or `nil` for a flat hierarchy.

      iex> ExImap.Server.match_list?("Work/Todo", "/", "", "%")
      false
      iex> ExImap.Server.match_list?("Work/Todo", "/", "Work", "T*")
      true
  """
  @spec match_list?(String.t(), String.t() | nil, String.t(), String.t()) :: boolean()
  def match_list?(name, delim, reference, pattern) do
    absolute? = delim != nil and String.starts_with?(pattern, delim)

    cond do
      absolute? ->
        match_pattern?(name, delim, String.replace_prefix(pattern, delim, ""))

      reference == "" ->
        match_pattern?(name, delim, pattern)

      true ->
        prefix =
          if delim == nil or String.ends_with?(reference, delim),
            do: reference,
            else: reference <> delim

        String.starts_with?(name, prefix) and
          match_pattern?(String.replace_prefix(name, prefix, ""), delim, pattern)
    end
  end

  defp match_pattern?(name, delim, pattern) do
    level = if delim, do: "(?:(?!" <> Regex.escape(delim) <> ").)*", else: ".*"

    regex =
      ~r/[*%]+/
      |> Regex.split(pattern, include_captures: true)
      |> Enum.map_join(fn part ->
        cond do
          part =~ ~r/\A[*%]*\*[*%]*\z/ -> ".*"
          part =~ ~r/\A%+\z/ -> level
          true -> Regex.escape(part)
        end
      end)

    Regex.match?(Regex.compile!("\\A" <> regex <> "\\z", "s"), name)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    transport = Keyword.get(opts, :transport, :gen_tcp)
    port = Keyword.get(opts, :port, 0)
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
    tls = Keyword.get(opts, :tls)
    new_session = Keyword.get(opts, :new_session)

    cond do
      not is_function(new_session, 1) ->
        {:stop, {:invalid_option, :new_session}}

      transport not in [:gen_tcp, :ssl] ->
        {:stop, {:invalid_option, :transport}}

      transport == :ssl and (tls == nil or tls == []) ->
        {:stop, {:invalid_option, :tls}}

      true ->
        caps =
          opts
          |> Keyword.get(:caps)
          |> normalize_caps()

        listen_result =
          case transport do
            :gen_tcp ->
              listen_opts = [
                :binary,
                active: false,
                packet: :raw,
                ip: ip,
                reuseaddr: true,
                nodelay: true,
                backlog: @backlog
              ]

              :gen_tcp.listen(port, listen_opts)

            :ssl ->
              listen_opts =
                [ip: ip, reuseaddr: true, active: false, mode: :binary, backlog: @backlog] ++ tls

              :ssl.listen(port, listen_opts)
          end

        case listen_result do
          {:ok, listen_sock} ->
            actual_port = sock_port(transport, listen_sock)

            state = %__MODULE__{
              listen_sock: listen_sock,
              transport: transport,
              port: actual_port,
              new_session: new_session,
              tls: tls,
              caps: caps,
              insecure_auth: Keyword.get(opts, :insecure_auth, false),
              debug: Keyword.get(opts, :debug, false),
              logger: Keyword.get(opts, :logger),
              handshake_timeout: Keyword.get(opts, :handshake_timeout, 5_000)
            }

            server_map = server_map(state)
            acceptor = spawn(fn -> accept_loop(state, server_map) end)
            monitor = Process.monitor(acceptor)
            state = %{state | acceptor: {acceptor, monitor}}
            {:ok, state}

          {:error, reason} ->
            {:stop, reason}
        end
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  def handle_call(:address, _from, state) do
    result =
      case state.transport do
        :gen_tcp -> :inet.sockname(state.listen_sock)
        :ssl -> :ssl.sockname(state.listen_sock)
      end

    {:reply, result, state}
  end

  def handle_call(:close, _from, state) do
    state = shutdown(state)
    {:stop, :normal, :ok, state}
  end

  @impl true
  def handle_info({:conn_started, pid, transport, sock}, state) do
    ref = Process.monitor(pid)
    conns = Map.put(state.conns, pid, %{ref: ref, transport: transport, sock: sock})
    {:noreply, %{state | conns: conns}}
  end

  def handle_info({:conn_socket, pid, transport, sock}, state) do
    conns =
      Map.update(state.conns, pid, %{ref: nil, transport: transport, sock: sock}, fn conn ->
        %{conn | transport: transport, sock: sock}
      end)

    {:noreply, %{state | conns: conns}}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    cond do
      # Without the acceptor the server is useless. Stop, so that a supervisor
      # can start it again.
      match?({^pid, ^ref}, state.acceptor) ->
        {:stop, {:acceptor_down, reason}, %{state | acceptor: nil}}

      true ->
        conns =
          case Map.get(state.conns, pid) do
            %{ref: ^ref} -> Map.delete(state.conns, pid)
            _ -> state.conns
          end

        {:noreply, %{state | conns: conns}}
    end
  end

  def handle_info({:EXIT, pid, reason}, state) do
    if reason not in [:normal, :shutdown] do
      log(state, "server process exited: #{inspect(reason)}")
    end

    if match?({^pid, _}, state.acceptor) do
      {:noreply, %{state | acceptor: nil}}
    else
      {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    shutdown(state)
    :ok
  end

  defp shutdown(state) do
    close_listener(state)

    Enum.each(state.conns, fn {pid, conn} ->
      send_bye(conn)
      close_conn_socket(conn)
      send(pid, :shutdown)
    end)

    refs =
      state.conns
      |> Map.values()
      |> Enum.map(fn %{ref: ref} -> ref end)
      |> Enum.reject(&is_nil/1)

    wait_for_conns(refs, 2_000)
    %{state | conns: %{}}
  end

  defp wait_for_conns([], _timeout), do: :ok

  defp wait_for_conns(refs, timeout) do
    receive do
      {:DOWN, ref, :process, _pid, _reason} ->
        if ref in refs do
          wait_for_conns(List.delete(refs, ref), timeout)
        else
          wait_for_conns(refs, timeout)
        end
    after
      timeout -> :ok
    end
  end

  defp close_listener(state) do
    case state.transport do
      :gen_tcp -> :gen_tcp.close(state.listen_sock)
      :ssl -> :ssl.close(state.listen_sock)
    end

    :ok
  catch
    _, _ -> :ok
  end

  defp send_bye(conn) do
    data = "* BYE Server shutting down\r\n"

    case conn.transport do
      :gen_tcp -> :gen_tcp.send(conn.sock, data)
      :ssl -> :ssl.send(conn.sock, data)
    end

    :ok
  catch
    _, _ -> :ok
  end

  defp close_conn_socket(conn) do
    case conn.transport do
      :gen_tcp -> :gen_tcp.close(conn.sock)
      :ssl -> :ssl.close(conn.sock)
    end

    :ok
  catch
    _, _ -> :ok
  end

  defp accept_loop(state, server_map) do
    case accept(state) do
      {:ok, sock} ->
        start_conn(state, server_map, sock)
        accept_loop(state, server_map)

      {:error, :closed} ->
        :ok

      {:error, :einval} ->
        :ok

      {:error, reason} ->
        log(state, "accept error: #{inspect(reason)}")
        Process.sleep(5)
        accept_loop(state, server_map)
    end
  end

  defp accept(%__MODULE__{transport: :gen_tcp, listen_sock: listen_sock}) do
    :gen_tcp.accept(listen_sock)
  end

  defp accept(%__MODULE__{transport: :ssl, listen_sock: listen_sock}) do
    :ssl.transport_accept(listen_sock)
  end

  defp start_conn(state, server_map, sock) do
    transport = state.transport

    pid =
      spawn(fn ->
        receive do
          :go -> Conn.serve(server_map, transport, sock)
          :shutdown -> :ok
        end
      end)

    case transfer_control(transport, sock, pid) do
      :ok ->
        send(pid, :go)

      {:error, _reason} ->
        Process.exit(pid, :kill)
        close_raw(transport, sock)
    end
  end

  defp transfer_control(:gen_tcp, sock, pid), do: :gen_tcp.controlling_process(sock, pid)
  defp transfer_control(:ssl, sock, pid), do: :ssl.controlling_process(sock, pid)

  defp close_raw(:gen_tcp, sock), do: :gen_tcp.close(sock)
  defp close_raw(:ssl, sock), do: :ssl.close(sock)

  defp server_map(state) do
    %{
      server_pid: self(),
      transport: state.transport,
      port: state.port,
      new_session: state.new_session,
      tls: state.tls,
      caps: state.caps,
      insecure_auth: state.insecure_auth,
      debug: state.debug,
      logger: state.logger,
      handshake_timeout: state.handshake_timeout
    }
  end

  defp sock_port(:gen_tcp, sock) do
    {:ok, port} = :inet.port(sock)
    port
  end

  defp sock_port(:ssl, sock) do
    {:ok, {_addr, port}} = :ssl.sockname(sock)
    port
  end

  defp normalize_caps(nil), do: MapSet.new(["IMAP4REV1"])

  defp normalize_caps(caps), do: MapSet.new(caps, &(&1 |> to_string() |> String.upcase()))

  defp log(state, message) do
    if is_function(state.logger, 1) do
      state.logger.(message)
    else
      require Logger
      Logger.error(message)
    end
  end
end
