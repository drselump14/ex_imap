defmodule ExImap.IntegrationTest do
  # go-imap's imapserver + imapmemserver, built from test/support/memserver
  # and run as a port.
  use ExImap.IntegrationCase, backend: ExImap.TestServer
end
