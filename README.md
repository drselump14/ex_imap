# ExImap

An IMAP4rev1 / IMAP4rev2 client and server library for Elixir. It is a port of
[go-imap v2](https://github.com/emersion/go-imap) (`v2.0.0-beta.9`, MIT). It is
written as idiomatic Elixir, not a line-by-line transliteration. It uses only
OTP (`:gen_tcp`, `:ssl`) and has no Hex dependencies.

## Usage

```elixir
alias ExImap.Client

# Implicit TLS (993). Use tls: :starttls for STARTTLS on 143, tls: false for plain TCP.
{:ok, c} = Client.start_link(host: "imap.example.com", tls: true, subscriber: self())

:ok = Client.login(c, "user", "secret")
# or: Client.authenticate(c, ExImap.SASL.xoauth2("me@example.com", access_token))
# or: Client.authenticate(c, ExImap.SASL.oauthbearer("me@example.com", token, host: "imap.example.com", port: 993))
# or: Client.authenticate(c, ExImap.SASL.plain("user", "secret"))

{:ok, mailboxes} = Client.list(c, "", "*")            # [%ExImap.ListData{mailbox: "INBOX", delim: "/", attrs: [...]}, ...]
{:ok, status}    = Client.status(c, "INBOX", [:messages, :unseen, :uid_next])

{:ok, sel} = Client.select(c, "INBOX")                # %ExImap.SelectData{num_messages, uid_validity, uid_next, ...}

# FETCH / UID FETCH
{:ok, msgs} =
  Client.uid_fetch(c, "1:*", [
    :flags, :envelope, :internal_date, :rfc822_size, :body_structure,
    {:body_peek, section: {:header_fields, ["Subject", "From"]}},
    {:body_peek, part: [1], section: :text, partial: {0, 1024}}
  ])

for m <- msgs do
  IO.puts("#{m.uid} #{m.envelope.subject} #{inspect(m.flags)}")
  headers = ExImap.Message.body_section(m, section: {:header_fields, ["Subject", "From"]})
end

# Whole message
{:ok, [m]} = Client.uid_fetch(c, 42, [{:body_peek, []}])
raw = m.body[""]

# SEARCH (ESEARCH-aware; returns %ExImap.SearchData{})
{:ok, res} = Client.uid_search(c, [not_flag: "\\Seen", since: ~D[2024-01-01], from: "alice"])
uids = ExImap.SearchData.nums(res)
{:ok, res} = Client.uid_search(c, [all: true], return: [:min, :max, :count])

# STORE / COPY / MOVE / EXPUNGE
{:ok, _} = Client.uid_store(c, uids, :add, ["\\Seen"], silent: true)
{:ok, %ExImap.CopyData{}} = Client.uid_move(c, uids, "Archive")   # falls back to COPY+STORE+EXPUNGE without MOVE
{:ok, expunged_seqs} = Client.expunge(c)

# APPEND
{:ok, %ExImap.AppendData{uid: uid}} =
  Client.append(c, "Sent", raw_rfc822, flags: ["\\Seen"], internal_date: DateTime.utc_now())

# IDLE: unilateral data arrives as {:ex_imap, client, event}
:ok = Client.idle(c)
receive do
  {:ex_imap, ^c, {:exists, n}} -> IO.puts("#{n} messages now")
end
:ok = Client.idle_done(c)

:ok = Client.logout(c)
```

### Unilateral data

Untagged data that no running command consumes goes to the `:subscriber` pid (set
it with `start_link(subscriber: pid)` or `Client.subscribe/2`). It arrives as
`{:ex_imap, client_pid, event}`, where `event` is one of:

| event | meaning |
|---|---|
| `{:exists, n}` / `{:recent, n}` | mailbox size changed |
| `{:expunge, seq}` | message removed (not sent while `expunge/1` is running, because the command collects it) |
| `{:fetch, %ExImap.Message{}}` | e.g. flags changed by another client |
| `{:vanished, earlier?, %ExImap.NumSet{}}` | QRESYNC expunges |
| `{:flags, flags}`, `{:status_data, ...}`, `{:list, ...}` | other untagged data |
| `{:metadata, mailbox, entry_names}` | unsolicited METADATA entry list (RFC 5464) |
| `{:notificationoverflow}` | NOTIFICATIONOVERFLOW: notifications were disabled (RFC 5465) |
| `{:alert, text}`, `{:bye, text}`, `{:status, :no \| :bad, code, text}` | server messages |
| `{:closed, reason}` | the connection went away (the client process then stops) |

### Dead connections

A connection in IDLE sends nothing, so a peer that vanished could go unnoticed.
Two checks end such a connection with `{:closed, reason}`:

* TCP keepalive, on by default: a probe after 30 seconds of silence, then every
  10 seconds, and the connection ends after 3 unanswered probes. Change it with
  `keepalive: [idle: 30, interval: 10, count: 3]`, or turn it off with `false`.
* The IDLE restart (`:idle_restart`, 28 minutes) must be answered within
  `:idle_restart_timeout` (30 seconds). This also finds a server that hangs while
  its host still answers probes.

Neither runs while the computer sleeps, and Erlang timers may stop during sleep
too. After a wake-up, reconnect instead of waiting for them.

### CONDSTORE / QRESYNC

```elixir
{:ok, _} = Client.enable(c, "QRESYNC")
{:ok, sel} = Client.select(c, "INBOX", qresync: {uid_validity, last_modseq, "1:500"})
sel.vanished   # %NumSet{} from VANISHED (EARLIER)
sel.changed    # [%Message{}] FETCHes sent during SELECT
{:ok, msgs, vanished} = Client.uid_fetch(c, "1:*", [:flags], changed_since: last_modseq, vanished: true)
{:ok, msgs, modified} = Client.store(c, "1:4", :add, "\\Deleted", unchanged_since: modseq)
```

### Mailbox names

Pass and receive mailbox names as plain UTF-8. When the server supports UTF-8
(IMAP4rev2 or `ENABLE UTF8=ACCEPT`), they are sent as UTF-8 with `&` escaped.
Otherwise they are encoded as modified UTF-7 (`ExImap.UTF7`). Names received from
the server are always decoded. `INBOX` is case-insensitive. This matches go-imap.

## Server

`ExImap.Server` accepts connections and speaks the protocol. The mail itself
comes from a backend that implements the `ExImap.Server.Session` behaviour.
`ExImap.MemServer` is a complete in-memory backend, useful in tests:

```elixir
alias ExImap.MemServer

{:ok, mem} = MemServer.start_link()
{:ok, user} = MemServer.User.start_link("user", "pass")
:ok = MemServer.User.create(user, "INBOX")
:ok = MemServer.add_user(mem, user)

{:ok, server} =
  ExImap.Server.start_link(
    port: 1143,
    caps: ["IMAP4rev1", "IMAP4rev2"],
    insecure_auth: true,                       # allow LOGIN without TLS
    new_session: fn _conn -> {:ok, MemServer.new_session(mem)} end
  )

:ok = ExImap.Server.close(server)
```

For TLS, pass `tls: [certfile: ..., keyfile: ...]` to offer STARTTLS, and also
`transport: :ssl` for implicit TLS.

Differences from go-imap's server:

* MOVE reports each expunged message once. go-imap v2.0.0-beta.9 also sends
  wrong numbers such as `* 0 EXPUNGE`.
* FETCH does not set `\Seen` in a mailbox opened with EXAMINE.
* APPEND before login is limited to 4096 bytes, and a refused non-synchronising
  literal ends the connection.
* Broken messages are read more leniently. For example, the last part of a
  multipart without a closing boundary is returned, where go-imap returns nothing.
* STORE, EXPUNGE and MOVE are refused in a mailbox opened with EXAMINE.

## Architecture

* `ExImap.Parser` is a pure parser that works on partial input. `frame/2` finds
  one complete response, including `{n}` / `{n+}` / `~{n}` literals that contain
  CRLFs. It returns a resume position, so a large literal is scanned only once.
  `parse/1` turns a framed response into terms: tagged and untagged status with
  decoded response codes, continuation requests, and typed untagged data such as
  `%ExImap.Message{}`, `%ExImap.ListData{}` and `%ExImap.SearchData{}`.
* `ExImap.Client` is a GenServer that owns the socket (`active: :once`). It
  generates tags (`T1`, `T2`, …), pipelines commands from several processes, and
  routes untagged data to the pending command that wants it. Anything left over
  goes to the subscriber. Literals are sent synchronously (it waits for `+`)
  unless LITERAL+ or LITERAL- (≤ 4096 bytes) applies. While a command is waiting
  for a continuation, newer commands wait in a queue. After LOGIN or
  AUTHENTICATE, an internal CAPABILITY runs before queued commands, so they are
  encoded with the new capabilities.
* `ExImap.Encoder`, `ExImap.Fetch` and `ExImap.Search` hold the pure command
  encoding. `ExImap.NumSet` is a port of `internal/imapnum`. `ExImap.UTF7` is a
  port of `internal/utf7`.

## Implemented

* Connection: plain TCP, implicit TLS, STARTTLS (PREAUTH on a plaintext
  STARTTLS connection is refused, as in go-imap). The greeting is checked and
  capabilities are fetched before `start_link` returns. `has_cap?/2` knows which
  capabilities IMAP4rev2 implies.
* Commands: CAPABILITY, NOOP, LOGOUT, LOGIN, AUTHENTICATE (PLAIN, XOAUTH2,
  OAUTHBEARER, custom; SASL-IR; multi-step challenges; abort with `*`), STARTTLS,
  ENABLE, ID, NAMESPACE, LIST (LIST-EXTENDED select/return options,
  LIST-STATUS, CHILDINFO/OLDNAME), STATUS (incl. SIZE, DELETED, HIGHESTMODSEQ,
  APPENDLIMIT), SELECT/EXAMINE (CONDSTORE, QRESYNC), UNSELECT, CLOSE, CREATE
  (with SPECIAL-USE), DELETE, RENAME, SUBSCRIBE/UNSUBSCRIBE, FETCH/UID FETCH
  (UID, FLAGS, INTERNALDATE, RFC822.SIZE, ENVELOPE, BODY/BODYSTRUCTURE incl.
  extension data and nested message/rfc822, BODY[]/BODY.PEEK[section]<partial>,
  BINARY[]/BINARY.SIZE[], MODSEQ, CHANGEDSINCE, VANISHED), SEARCH/UID SEARCH
  (criteria as in go-imap; RETURN MIN/MAX/ALL/COUNT/SAVE, with `:searchres` as the set for `$`; classic SEARCH and
  ESEARCH with TAG matching; MODSEQ), STORE/UID STORE (+/-/=, .SILENT,
  UNCHANGEDSINCE → MODIFIED), COPY/UID COPY and MOVE/UID MOVE (COPYUID; MOVE
  fallback), EXPUNGE/UID EXPUNGE, APPEND (flags, date, APPENDUID), IDLE (start
  and stop; restarted transparently every 28 minutes by default), ACL
  (GETACL, SETACL with replace/add/remove, MYRIGHTS; `ExImap.RightSet` and
  `ExImap.RightsIdentifier`), QUOTA (GETQUOTA, GETQUOTAROOT, SETQUOTA), METADATA
  (GETMETADATA with MAXSIZE/DEPTH, SETMETADATA; unsolicited METADATA entry
  lists), SORT/UID SORT (RFC 5256 criteria), THREAD/UID THREAD (nested thread
  lists), NOTIFY (`NOTIFY NONE` or SET with STATUS, mailbox specs/SUBTREE and
  events; NOTIFICATIONOVERFLOW), UNAUTHENTICATE and UnselectAndExpunge
  (`Client.unselect_and_expunge/2`, same as CLOSE). `wait_greeting/2` and
  `await_closed/2` mirror go-imap's `WaitGreeting` and `Closed`.
* Response codes are decoded: ALERT, CAPABILITY, PERMANENTFLAGS, UIDVALIDITY,
  UIDNEXT, UNSEEN, HIGHESTMODSEQ, NOMODSEQ, READ-ONLY/READ-WRITE, APPENDUID,
  COPYUID, MODIFIED, CLOSED, BADCHARSET and the RFC 5530 codes. Unknown codes are
  kept as `{:other, name, raw}`.
* ENVELOPE subjects and display names have RFC 2047 encoded words decoded
  (UTF-8, US-ASCII, Latin-1 and Windows-1252 only). Dates are parsed into UTC `DateTime`s.
* System flags are normalised to their RFC spelling (`\seen` becomes `\Seen`).

## Not implemented

* COMPRESS, MULTIAPPEND, REPLACE, APPEND with literal8 (`BINARY` append) and
  LIST-METADATA. go-imap's client has none of these either.
* Streaming METADATA values larger than one response frame, and SETMETADATA
  values sent as synchronising literals (values are encoded as quoted
  strings/literals according to capabilities).
* Streaming FETCH bodies. Bodies are returned as binaries, and a whole response
  is buffered before it is parsed.
* Charsets other than UTF-8, ASCII, Latin-1 and Windows-1252 in encoded words
  and parameters.

## Testing

```
mix test
```

* Unit tests: the modified UTF-7 and number-set test tables are ported from
  go-imap (`internal/utf7`, `internal/imapnum`). There are also tests for the
  parser (byte-by-byte and chunked framing, literals, RFC 3501/7162 examples,
  ENVELOPE, BODYSTRUCTURE, ESEARCH, LIST extended data, VANISHED), the encoders
  and SASL.
* Client tests against a scripted fake server (`test/support/fake_server.ex`):
  SASL flows without SASL-IR, the XOAUTH2 error challenge, OAUTHBEARER,
  CONDSTORE/QRESYNC (which imapmemserver lacks), rejected literals, ESEARCH TAG
  matching, and connection loss.
* Integration tests (`test/support/integration_case.ex`), which run against both
  `ExImap.Server` and a real go-imap server:
  `test/support/memserver` is a small Go program that runs `imapserver` with
  `imapmemserver`. It serves plain+STARTTLS, implicit TLS and an
  IMAP4rev1-only backend. `setup_all` builds it with
  `GOFLAGS=-mod=mod go build` (offline from the module cache), runs it as a
  port and stops it afterwards. So the tests need Go installed.

* `test/ex_imap/server_wire_test.exs` sends the same raw commands to both servers
  and compares the responses.

`mix precommit` checks for compiler warnings, the formatting and the tests.

## Licence

MIT. See [LICENSE](LICENSE). This is a port of go-imap v2, © The Go-IMAP Authors,
Proton Technologies AG and Simon Ser. Their MIT notice is kept.
