defmodule ExImap.TestServer do
  @moduledoc false
  # Builds and runs test/support/memserver (go-imap's imapmemserver) as an
  # Erlang port. Closing the port closes the server's stdin, which makes it
  # exit; we also kill the OS process to be safe.

  @src Path.expand("memserver", __DIR__)

  def binary_path, do: Path.join(Mix.Project.build_path(), "memserver")

  def build! do
    out = binary_path()

    :global.trans({__MODULE__, :build}, fn ->
      if stale?(out) do
        {log, status} =
          System.cmd("go", ["build", "-o", out, "."],
            cd: @src,
            env: [{"GOFLAGS", "-mod=mod"}],
            stderr_to_stdout: true
          )

        if status != 0, do: raise("building memserver failed:\n#{log}")
      end
    end)

    out
  end

  defp stale?(out) do
    case File.stat(out) do
      {:ok, %{mtime: bin_mtime}} ->
        Path.wildcard(Path.join(@src, "*.{go,mod,sum}"))
        |> Enum.any?(fn f -> File.stat!(f).mtime > bin_mtime end)

      _ ->
        true
    end
  end

  @doc "Starts a server; returns a map with :port, :os_pid and addresses."
  def start! do
    bin = build!()
    port = Port.open({:spawn_executable, bin}, [:binary, :exit_status, {:line, 4096}])
    {:os_pid, os_pid} = Port.info(port, :os_pid)

    line =
      receive do
        {^port, {:data, {:eol, line}}} -> line
        {^port, {:exit_status, s}} -> raise "memserver exited with #{s}"
      after
        15_000 -> raise "memserver did not start"
      end

    addrs =
      for kv <- String.split(line), into: %{} do
        [k, v] = String.split(kv, "=")
        [host, p] = String.split(v, ":")
        {k |> String.downcase() |> String.to_atom(), {host, String.to_integer(p)}}
      end

    Map.merge(addrs, %{port: port, os_pid: os_pid})
  end

  def stop(%{port: port, os_pid: os_pid}) do
    try do
      Port.close(port)
    rescue
      _ -> :ok
    end

    System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
    :ok
  end
end
