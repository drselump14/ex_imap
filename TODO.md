# TODO: go-imap v2 port

Upstream: `github.com/emersion/go-imap/v2@v2.0.0-beta.9`
(source in `~/go/pkg/mod/github.com/emersion/go-imap/v2@v2.0.0-beta.9`).

Last updated 2026-12-22. Run `mix precommit` before and after changes.

## Next

- [ ] Try `ExImap.Client` against a real mail server. So far it has only been
      tested against go-imap's in-memory server, `ExImap.Server` and a scripted fake.

## Server

- [ ] `conn.ex` still has about 2400 lines after moving the FETCH, SEARCH and LIST
      parsing out. APPEND, SASL and the STARTTLS relay could follow.

## Client, beyond go-imap

- [ ] COMPRESS, MULTIAPPEND, REPLACE, APPEND with literal8, LIST-METADATA.
- [ ] Charsets other than UTF-8, ASCII, Latin-1 and Windows-1252.

## Client, still missing from the port

- [ ] Streaming FETCH bodies and large METADATA values. Decide on an API first.
      Bodies are held in memory now, and a 20 MB body takes about 35 ms locally.

## Done on 2026-12-22

- Ported `imapmemserver` (`ExImap.MemServer`), `MatchList`, and the upstream test
  tables for LIST patterns, partial ranges and sequence number tracking.
- Fixed the server, which had never been run: state checks, SEARCH with several
  keys, multipart BODYSTRUCTURE, BINARY parts, several literals in one command,
  literal size limits, `$`, IDLE after a bad line, slow reading of large literals.
- The integration tests now run against both servers, and
  `server_wire_test.exs` compares raw responses.
- Client: `:searchres` as a message set. Added the `mix precommit` alias.
- Server: dates keep their time zone, EXAMINE is read-only, and SASL backends,
  UNAUTHENTICATE and pipelined STARTTLS have tests.
- Compared both servers on random commands and messages, and fixed what differed:
  `~` in names, parts without a header, address groups, quoted local parts, names
  in comments, message IDs, RFC 2231 parameters. A small version of this is in
  `server_wire_test.exs` ("random messages").
- Server: listen backlog, stop when the acceptor dies, faster updates with many
  sessions, connections left open after a pipelined STARTTLS.
- Client: a malformed response code no longer makes a command time out.
