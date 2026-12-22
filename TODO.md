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

- [ ] Streaming FETCH bodies and large METADATA values.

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
