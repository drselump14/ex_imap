defmodule ExImap.ServerIntegrationTest do
  # ExImap.Server with ExImap.MemServer.
  use ExImap.IntegrationCase, backend: ExImap.ElixirServer
end
