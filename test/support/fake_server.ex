defmodule ExImap.FakeServer do
  @moduledoc false
  # A scripted single-connection IMAP server for client unit tests.
  #
  # Script steps:
  #   {:send, data}     - write raw bytes
  #   {:expect, data}   - read exactly byte_size(data) bytes and compare
  #   {:sleep, ms}
  #   :close            - close the socket
  #   :wait_close       - wait for the client to close the connection

  def start(script) do
    {:ok, ls} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(ls)

    task =
      Task.async(fn ->
        {:ok, s} = :gen_tcp.accept(ls, 5_000)
        :gen_tcp.close(ls)
        run(s, script, "")
      end)

    {port, task}
  end

  @doc "Waits for the script to finish; returns :ok or the first mismatch."
  def await({_port, task}, timeout \\ 5_000), do: Task.await(task, timeout)

  # Script finished: keep the connection open (in a holder process) until the
  # client closes it, so the client stays usable after the script.
  defp run(s, [], _buf) do
    holder =
      spawn(fn ->
        receive do
          :go -> hold(s)
        end
      end)

    :ok = :gen_tcp.controlling_process(s, holder)
    send(holder, :go)
    :ok
  end

  defp run(s, [{:send, data} | rest], buf) do
    :ok = :gen_tcp.send(s, data)
    run(s, rest, buf)
  end

  defp run(s, [{:sleep, ms} | rest], buf) do
    Process.sleep(ms)
    run(s, rest, buf)
  end

  defp run(s, [:close | _], _buf), do: :gen_tcp.close(s) && :ok

  defp run(s, [:wait_close | _], _buf) do
    case :gen_tcp.recv(s, 0, 5_000) do
      {:error, :closed} -> :ok
      {:ok, _} -> run(s, [:wait_close], "")
      other -> {:error, {:wait_close, other}}
    end
  end

  defp run(s, [{:expect, exp} | rest] = script, buf) do
    if byte_size(buf) >= byte_size(exp) do
      <<got::binary-size(byte_size(exp)), buf2::binary>> = buf

      if got == exp do
        run(s, rest, buf2)
      else
        {:error, {:expected, exp, :got, got}}
      end
    else
      case :gen_tcp.recv(s, 0, 5_000) do
        {:ok, data} -> run(s, script, buf <> data)
        err -> {:error, {:expected, exp, :got, buf, err}}
      end
    end
  end

  defp hold(s) do
    case :gen_tcp.recv(s, 0, 10_000) do
      {:ok, _} -> hold(s)
      _ -> :gen_tcp.close(s)
    end
  end
end
