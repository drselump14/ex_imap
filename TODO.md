# TODO: go-imap v2 port

Upstream: `github.com/emersion/go-imap/v2@v2.0.0-beta.9`
(source in `~/go/pkg/mod/github.com/emersion/go-imap/v2@v2.0.0-beta.9`).

Last updated 2026-12-22. Run `mix precommit` before and after changes.

## Next

- [ ] Run `git init` and commit. The project has no version control.
- [ ] Try `ExImap.Client` against a real mail server. So far it has only been
      tested against go-imap's in-memory server, `ExImap.Server` and a scripted fake.

## Server

- [ ] Keep the original time zone in INTERNALDATE and ENVELOPE dates. We convert to
      UTC (`ExImap.Dates`), go-imap does not. SEARCH SINCE, BEFORE and ON
      therefore compare UTC dates, which can be a day off near midnight.
- [ ] Refuse STORE, EXPUNGE and MOVE in a mailbox opened with EXAMINE. go-imap has
      the same gap ("TODO: forbid write commands in read-only mode").
- [ ] Test STARTTLS when the client sends its TLS handshake together with the
      command (`Conn.upgrade_tls_with_buffer/4`). No test covers it.
- [ ] Test a custom SASL backend (`authenticate/2`) and UNAUTHENTICATE.
      `MemServer` has neither, so that code has never run.
- [ ] Remove `Conn.serve/2`, which nothing calls.
- [ ] `conn.ex` has over 3000 lines. Split it by command group, as upstream does.

## Client, beyond go-imap

- [ ] COMPRESS, MULTIAPPEND, REPLACE, APPEND with literal8, LIST-METADATA.
- [ ] Charsets other than UTF-8, ASCII and Latin-1; RFC 2231 continuations.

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
