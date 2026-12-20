# rpms-rpc

Pure Ruby RPC client for VistA / RPMS — speaks the **CIA/XWB**
(port 9100) and **BMX** (port 9101) broker protocols. No Rails
dependency, no Java, just stdlib.

## Status

Pre-1.0. The wire protocol layer is functional and verified against
the FOIA-RPMS routine sources. See [docs/rpcs.md](docs/rpcs.md) for
the audit trail.

Patient registration checks AG's name/DOB candidates before adding. See
[registration safety and duplicate overrides](docs/REGISTRATION_SAFETY.md).

A successful registration or edit names, in `events_not_sent:`, the registration events AG's RPCs did not run.
After a registration that is the MPI (patient index) message, which they never send, and the "registered" HL7 event when nothing later in the call fires it; after an edit, the registration-log stamp (`^AGPATCH`).
A host can show these rather than appear to have sent them.
The `RpmsRpc::Registration` module doc gives each one's FOIA routine and line ([#419](https://github.com/lakeraven/rpms-rpc/issues/419)).

## Why a separate gem?

Historically the VistA RPC client lived inside a Rails app
(the predecessor Rails app). That made it impossible to reuse from non-Rails
consumers — workers, scripts, and other engines that don't want
ActiveSupport on the load path.

This gem owns the RPMS integration boundary:

- Connection lifecycle (`connect`, `disconnect`, `connected?`)
- Authentication (`XUS SIGNON SETUP`, `XUS AV CODE`, cipher encrypt)
- Application context (`XWB CREATE CONTEXT`)
- Parameter encoding for the VistA `1{len}00f{value}\x04` format
- Caret-delimited and XML response parsing
- FileMan date conversions
- HIPAA-aligned PHI sanitizer for log lines
- **DataMapper** — declarative RPC-to-Ruby field mappings
- **SecurityKeys** — symbolic names for the SECURITY KEYs a built image has; which keys a user holds is `Authentication.held_keys`, and what they allow is the host's decision (ADR 0010)

What it does **not** include: ActiveRecord models, FHIR clients,
or Rails dependencies. Engine code (lakeraven-ehr, corvid) should
call rpms-rpc's symbolic API — never reference DataMapper mappings,
RPC names, or wire format details directly.

See [ADR 0001](docs/adr/0001-scope-and-no-rails-coupling.md) for
the full scope rationale.

## Installation

rpms-rpc is not published on rubygems.org.
A host depends on a released version by its tag, in its `Gemfile`:

```ruby
gem "rpms-rpc", github: "lakeraven/rpms-rpc", tag: "v0.5.0"
```

Then `bundle install`.
To move to a newer version, change the tag; the versions and their notes are at https://github.com/lakeraven/rpms-rpc/releases.

Requires Ruby 4.0+ (the version in `.ruby-version`).

### Versions and releases

rpms-rpc is the client lakeraven-ehr uses, and the conformance suite openrpms holds its releases to (https://github.com/lakeraven/rpms-rpc/issues/724).
Its versions follow [semantic versioning](https://semver.org/): `RpmsRpc::VERSION` in `lib/rpms_rpc/version.rb`, released as the tag `v<VERSION>` with a GitHub release of the same name.
Before 1.0, the next minor version may change or remove a public method, and the next patch version only fixes one.

- **A host depends on a version by its tag**, as in Installation, and moves to a newer one on purpose.
  Each release's notes list the pull requests merged since the previous version.
- **The openrpms releases a version supports** run from the oldest one this README names (Testing) to the latest published one.
  CI tests `main` against both, so a merge that needs something newer than the oldest moves that line in the same change.
- **Release-name tags are records, not versions.** An openrpms release gate runs rpms-rpc against its candidate and records the commit it ran in the release's `<tag>-harness.json`.
  Once the release is published, `.github/workflows/openrpms-tags.yml` reads the record and, when its contract passed, tags that commit with the release's name (for example `bcer-9.0-20261203-78e84d9-ydb`) and creates an rpms-rpc release of that name, with the records, the OpenAPI documents and the RPC inventory attached.
  That tag means "this rpms-rpc commit judged that build"; a host does not pin it.
- **How a version is released:** Releasing, under Testing.

Which pin lives where, across openrpms, rpms-rpc, lakeraven-ehr and cloud-rpms, is stated once, in openrpms [docs/PINS.md](https://github.com/lakeraven/openrpms/blob/main/docs/PINS.md).
What the gate holds each release to is the contract in `lib/rpms_rpc/required_rpcs.json` (schema `rpms-rpc-contract.v1`):
- `modules`: every RPC each public API module sends, which `client.compatibility` checks a server against;
- `rpcs`: one entry per RPC, naming the public methods that send it, each with its retry-safety class (`read` or a write, from `lib/rpms_rpc/retry_safety.yml`), and the captured replies its parser is tested against.

`rake rpc:required_rpcs` writes it from `lib/` and `test/fixtures/`; a test fails when it is stale.

## Usage

> **The broker connection is plaintext.** XWB, BMX and CIA carry access/verify
> codes and PHI unencrypted, and the gem has no TLS of its own. Reach a broker
> only over a private network, a port forward, or a TLS tunnel. See
> [Transport security](SECURITY.md#transport-security) and
> [`docs/tls.md`](docs/tls.md).

### Loading the gem

```ruby
require "rpms_rpc"
```

loads the public API: configuration (`RpmsRpc.configure`, `client`, `with_client`,
`reset!`), the response mappings, the security-key, role and capability tables,
and every `RpmsRpc::<Api>` module under `lib/rpms_rpc/api/`. It does not open a
socket or pick a broker. A script that needs only one broker client can require
that file alone (`require "rpms_rpc/cia_client"`, below); it carries the
configuration and error sanitizing it needs, and none of the tables.
`require "rpms_rpc/version"` defines `RpmsRpc::VERSION` and nothing else.

### CIA (XWB) — port 9100

```ruby
require "rpms_rpc/cia_client"

client = RpmsRpc::CiaClient.new(host: "vista.example.com", port: 9100)
client.connect
# Real Access / Verify codes. In development you can set
# VISTA_RPC_ENV=development and omit args to fall back to PROV123 / PROV123!!
client.authenticate(ENV.fetch("RPMS_ACCESS_CODE"), ENV.fetch("RPMS_VERIFY_CODE"))
client.create_context("OR CPRS GUI CHART")

result = client.call_rpc("XUS SIGNON SETUP")
# => array of broker environment lines

client.disconnect
```

Once signed on, a host can check that the server serves every RPC this release of the gem sends (#366), the way CPRS checks at startup.
It reports by default; `strict: true` raises `RpmsRpc::Compatibility::MissingRpcsError` naming each missing RPC by API module.
Over CIA it reads REMOTE PROCEDURE (#8994) with a paged `DDR LISTER` in the sign-on option, `CIAV VUECENTRIC`; over XWB, one `XWB IS RPC AVAILABLE` per RPC.

```ruby
report = client.compatibility
warn report.to_s unless report.ok?  # report.missing => { "RpmsRpc::Referral" => ["BMC ADD REFERRAL"] }
client.compatibility(strict: true)  # fail at boot instead
```

### BMX — port 9101

```ruby
require "rpms_rpc/bmx_client"

client = RpmsRpc::BmxClient.new(host: "vista.example.com", port: 9101)
client.connect
client.authenticate
client.create_context("OR CPRS GUI CHART")

result = client.call_rpc("XUS SIGNON SETUP")

client.disconnect
```

### Configuration via environment

| Variable             | Default     | Notes                              |
|----------------------|-------------|------------------------------------|
| `VISTA_RPC_HOST`     | `localhost` | Broker hostname                    |
| `VISTA_RPC_PORT`     | `9100` / `9101` / `9200` | Per subclass: `9100` XWB, `9101` BMX, `9200` CIA |
| `VISTA_RPC_TIMEOUT`  | `30`        | Read timeout in seconds            |
| `RPMS_ACCESS_CODE`   | _(required)_ | Access code. In development only, falls back to `PROV123`. |
| `RPMS_VERIFY_CODE`   | _(required)_ | Verify code. In development only, falls back to `PROV123!!`. |
| `VISTA_RPC_ENV`      | _(unset = strict)_ | Set to `development` to opt into the PROV123/PROV123!! fallback. Unset or any other value is treated as production-strict. |

> **Strict-by-default credentials.** Outside a development environment
> (`Rails.env.development?`, or `VISTA_RPC_ENV=development` when running
> without Rails), `#authenticate` will raise `RpmsRpc::Client::CredentialError`
> in any of these cases:
>
> - `RPMS_ACCESS_CODE` / `RPMS_VERIFY_CODE` are missing, blank, or
>   whitespace-only.
> - The resolved access or verify code equals its dev-only `PROV123` /
>   `PROV123!!` value — whether sourced from ENV, the legacy fallback,
>   or passed *explicitly* as an argument to `#authenticate`.
>
> Explicit arguments take the same path as ENV-sourced values, so a
> snippet like `client.authenticate("PROV123", "PROV123!!")` also
> raises in production. This prevents a misconfigured deploy from
> silently talking to the broker as a debug account.

### Interactive console (`bin/console`)

A small REPL for short feedback loops against a real broker. It starts IRB with
one signed-on client, chosen entirely by environment — there are **no defaults
that name a real host or credential**, and it refuses to start (naming what is
missing) if any required setting is absent.

| Variable       | Required | Notes                                                        |
|----------------|----------|--------------------------------------------------------------|
| `BROKER`       | yes      | `cia` (CIANBLIS/VueCentric) or `bmx` (BMXNet/.NET)           |
| `BROKER_HOST`  | yes      | broker host or IP                                            |
| `BROKER_PORT`  | yes      | TCP port (e.g. `19200` local CIA, `29101` local BMX)        |
| `RPMS_ACCESS`  | yes      | access code                                                  |
| `RPMS_VERIFY`  | yes      | verify code                                                  |
| `RPMS_CONTEXT` | no       | an option to bind after sign-on (e.g. `AGGRPC`)              |

```sh
# placeholders — fill in your own host/port/codes
BROKER=cia BROKER_HOST=127.0.0.1 BROKER_PORT=19200 \
  RPMS_ACCESS=... RPMS_VERIFY=... bin/console
```

At the prompt:

```ruby
rpc "ORWU USERINFO"                       # pretty-prints the RAW reply and the PARSED lines
rpc "AGG LOOKUP PATIENTS", "DEMO", "N"    # params are passed straight through
ctx                                       # show the bound context option
ctx "AGGRPC"                              # bind a context option
reconnect                                 # drop and re-establish connect + sign-on (+ RPMS_CONTEXT)
client                                    # the underlying RpmsRpc client

RpmsRpc::Patient.find(4)                  # the public API answers too, through the same client
RpmsRpc::Authentication.held_keys(%w[PROVIDER XUPROGMODE])
```

### A local broker from an openrpms release (`bin/cloud_rpms`)

On a machine with Docker and no route to a staging stack (a cloud agent VM, say),
`bin/cloud_rpms up` starts `dockerd` if none is running, then runs lakeraven-ehr's
`compose.yml`, so the run recipe lives in one place. By default it runs the newest
published `bcer-*-ydb` openrpms release; `RPMS_TAG=<release tag>` runs a specific one, and
`PINNED=1` runs the release this checkout tests against (`tmp/openrpms/current.json`, written by
`rake openrpms:fetch`). When `gh` can't read the releases (no access to openrpms), it falls back
to that one. Changing release resets the container's synthetic data. It needs a
lakeraven-ehr checkout (`LAKERAVEN_EHR_PATH=`, default `../lakeraven-ehr`) and pull
access to `ghcr.io/lakeraven`. The CIA broker is on `127.0.0.1:9100`; `down` removes the
container and `status` shows its health.

```sh
bin/cloud_rpms up
BROKER_HOST=127.0.0.1 BROKER_PORT=9100 ROLE=provider bundle exec rake test:live
```

## Components

| File                          | Purpose                                          |
|-------------------------------|--------------------------------------------------|
| `RpmsRpc::Client`             | Abstract base — auth, cipher, socket helpers     |
| `RpmsRpc::CiaClient`          | CIA wire protocol (the VueCentric broker)        |
| `RpmsRpc::BmxClient`          | BMX wire protocol (port 9101)                    |
| `RpmsRpc::ParameterEncoder`   | VistA `1{len}00f{value}\x04` parameter encoding  |
| `RpmsRpc::ResponseParser`     | Caret-delimited response parser                  |
| `RpmsRpc::XmlResponseParser`  | VistA RPC XML response parser                    |
| `RpmsRpc::FilemanDateParser`  | FileMan ↔ Ruby Date/Time conversion              |
| `RpmsRpc::PhiSanitizer`       | HIPAA-aligned log/error sanitizer                |
| `RpmsRpc::DataMapper`          | Declarative RPC field/text_blob/scalar mappings  |
| `RpmsRpc::SecurityKeys`        | Symbolic ↔ RPMS security key translation         |

### Request size limits (#472)

A request the wire cannot frame is refused before that request is sent, with a `Client::FrameTooLongError` (an `RpmsRpc::Error`):
`XwbClient::LpackTooLongError` for an XWB value over 999 **bytes** (the `[XWB]1130` header fixes the length at 3 digits), and
`BmxClient::RequestTooLongError` for a BMX request over 512 bytes (`BMXMBRK` cuts a request there). The connection stays usable.
CIA has no such limit.

API methods whose contract is a failure hash catch it and answer with that hash, giving the reason in the hash's own reason key and
naming the limit, never the value (#480): the visit writes (`ProgressNote.update_text`, `ExamComponent`, `HealthFactor`, `Pov`,
`Procedure`, `ImmunizationRefusal`, `Vital.add`, `Measurement.add`, `Encounter.save`), `Problem` add/update/delete, `Allergy.save`
and `.no_known_allergies`, `Order.save`, `ESignature.remove`, the `Scheduling` writes, `Registration.register` and `.update` (and
`Patient.register` and `.update`, which call them), the `Agg` writes and `Coverage`'s writes (`error: :frame_too_long`), `Referral`'s
BMC writers, `Bgu.send_mailman_message`, `Busa.log_security_audit` and `DdrFileman.filer`. `Registration.update`'s byte count is the
whole joined window. `Referral`'s refusal hash carries `:error`, where a broker-side failure carries `:message` and `:raw` only, so a
caller that branches on `:message` must also check `:error`.

A write that makes several calls says what the calls before the refused one filed, so a host can clean up rather than guess.
`Registration.update` names the windows already filed (`filed_windows:`; each window is its own AGG call). `Coverage.add_medicare`
reports `header_left:` and `add_medicaid` rolls its new record back. `Registration.register` is refused only before the patient is
created: at AG's field check, the duplicate lookup or the add, since no call after the add carries a caller's value. A host that
creates a record and then updates it with a second call (create, then `update_text`) holds the first record after any refusal, so
`ProgressNote.update_text`'s failure carries `ien:`, the note it was given, and the host can retract that note whatever the reason.

The behavioral-health writers raise their `SaveError` instead, saying nothing was sent and keeping the `FrameTooLongError` as the
cause. Code that calls `call_rpc` directly gets the `FrameTooLongError` itself. On a real session an API may already have bound its
context before the refused write, which changes no record.

`ProgressNote.update_text` wraps a line longer than 80 bytes
(or `wrap_width:`, an Integer from 4 to 999) into `TIUX("TEXT",n,0)` pieces before it is sent (#479), so a line over 999 bytes is sent
on XWB rather than refused, and the chart shows those pieces as separate lines. Rejoining the pieces with the dropped character restores
the line. Joined with a single space, a tab at a cut reads back as a space, and a space or tab cut at the very end of a line is dropped.
Non-whitespace is never dropped or changed. Indentation is not repeated on continuation pieces; an indent wider than the width is itself
hard-cut. Text is coerced with `to_s`, then refused with `{ success: false, raw: nil, error: }` and not sent unless the result is a
String whose encoding is exactly UTF-8, US-ASCII or ASCII-8BIT and whose bytes are valid UTF-8. Any other encoding is refused
regardless of content (a Latin-1 or Windows-1252 tag whose bytes happen to be valid UTF-8 would otherwise be filed as different
characters), as is a `to_s` that returns nil or a non-String. The error does not include the text. `FrameTooLongError` is still rescued
when a wire refuses a framed value: the failure hash says the request could not be framed on this wire, keeps the wire's message, and
never includes the note text. On BMX, `update_text` raises `NotImplementedError` for every note, because `BmxClient#call_rpc` rejects
any list or Hash parameter before framing. That BMX behaviour predates #479 and is unchanged.

### Allergy assessment: never hide an allergy, never vouch for a reply

`RpmsRpc::Allergy.assessment(dfn)` classifies **every line** of the reply as a recognised **marker**, a clean **row**, **blank** (a truly
*empty* segment), or **unrecognised**. This rests on what `LIST^ORQQAL` can emit (`ORQQAL.m:7-16`, with `GMRAOR1.m` `EN1`): exactly three markers
(`^No Allergy Assessment`, `^No Known Allergies`, and `^No allergies found.`, written at line 15 only when no row was written) in
branches that are mutually exclusive with the rows, and every row begins with the allergy IEN, a **positive integer** (`GMRAIEN`,
`Q:GMRAIEN<1`). So a real reply is one marker line **or** rows, never both, and every row's first piece is numeric. Anything else is,
by definition, not a clean reply, and an unknown lookalike can only make the answer louder.

- **Verified absence is strictly byte-exact:** only the exact `^No Known Allergies` line, as the sole data line, is NKA. When the
  reply is a String, the line terminators that splitting it produces (`"...\r\n"`, the real shape) are not part of the marker. When
  it is an Array, an element that still carries a line terminator is not the byte-exact marker: it is a lone marker (not assessed,
  never NKA). Nothing strips record framing (RS/US) first: no client delivers it inside a line of this reply (`XwbClient` splits an
  array reply at CR/LF only; `CiaClient` splits at RS and drops the lone US node; `BmxClient` does not carry a stock RPC), so a
  framing byte glued to the marker, or an element that is only framing beside it, is an unrecognised line, never NKA.
- **A marker** is `^` plus the marker text and nothing else: whitespace, a carriage return, a no-break or invisible character, a
  different case or blank extra fields are tolerated. A marker with any **non-blank** extra field (`^No Known Allergies^LATEX^SEVERE`)
  is **not** a marker: it is unrecognised, and its text is surfaced. A lone marker is `{ assessed: false, nka: false, allergies: [] }`.
- **A clean row** has a first piece that is *exactly* a positive integer (no whitespace or invisible character tolerated), **visible**
  allergen text in piece 2, and no control character anywhere (so RS/US framing and NUL are never stripped into a clean row). ASCII
  controls always count. A real U+0080-U+009F **codepoint** read from UTF-8 (NEL, CSI: a control sequence, not text) makes the row
  unrecognised, but a **byte** 0x80-0x9F in a BINARY string that is not valid UTF-8, or in a Latin-1 / Windows-1252 tagged string, is
  a byte (printable in Windows-1252) and stays a clean row, byte-identical to `main`. The wire carries stored bytes untranscoded; which
  single-byte charset a site stores is not declared (rpms-rpc#476).
  A real row has **at most four pieces** (`IEN^agent[^severity[^signs]]`): a fifth or later non-blank piece makes the line unrecognised
  (surfaced, conflict), so the four-field mapping can never drop text. An allergen whose *text* mentions a marker, on such a row, is
  a normal row.
- **Invisible** means genuinely invisible: zero-width space/joiners (U+200B-U+200D), U+2060-U+2064, U+FEFF, the soft hyphen, U+034F,
  U+180E, tag characters and variation selectors. Other format characters (U+0600-U+0605, U+06DD, U+070F, U+110BD, the bidi marks) are
  visible text, so a line made of one is data. **Only a truly empty segment is blank** (an empty-string element, or what splitting a
  String leaves between two line terminators, e.g. `"marker\r\n"`): a whitespace-only or invisible-only Array element or String
  segment beside the marker is content ORQQAL cannot emit, so it is unrecognised (conflict, never NKA).
- **Every String** (a whole response, or an element of a list) is split into lines first, on CR, LF and (for UTF-8, BINARY and
  US-ASCII text) the UTF-8 *byte sequences* for U+2028, U+2029 and U+0085, **whether or not the rest of the line is valid UTF-8**; a
  lone 0x85 in a single-byte encoding is a character, not a line break. So a marker glued to a row is two lines. A list inside the list is unrecognised **even when empty** (it surfaces as its inspect text,
  e.g. `[]`), and so is an element that is not text (its inspect text is surfaced). Lists nested deeper than 64, or cyclic, raise
  `RpmsRpc::Allergy::ReplyTooDeepError` (an `RpmsRpc::Error`). An element tagged with any encoding other than UTF-8, BINARY,
  US-ASCII or a single-byte ISO-8859-x / Windows-125x tag (UTF-16/32, UTF-7, Shift_JIS, EUC-JP ...) is unrecognised and surfaced
  verbatim: it is never transcoded, and no byte is ever deleted from it. A US-ASCII-tagged string with a high byte is read as BINARY
  (no exception).
- **Bytes.** Classification reads the line's bytes (never transcoded) with invalid bytes made U+FFFD (not deleted, so `^No Known\xFF Allergies` is
  not a marker). **A clean row's output is the original bytes and encoding, as on `main`:** XWB delivers BINARY strings, and a Latin-1
  byte in an allergen name is a clean row (`assessed: true`, no `:conflict`) whose bytes are the boundary's concern (rpms-rpc#477,
  `Reply#altered?`). Only a UTF-8-tagged string that is not valid UTF-8, which `main` raised on, is scrubbed (U+FFFD) before parsing.
- **Anything unrecognised**, **a marker beside other data**, or **a repeated marker** is the signature of a broker desync, a
  concatenated or a corrupted reply: its rows may belong to another call (or patient), or the list may be truncated. The result is
  `{ assessed: false, nka: false, allergies: [...], conflict: true }`: always `assessed: false`, never `nka`. `allergies` holds the
  clean rows plus, for **every unrecognised line with content**, a flagged entry
  `{ ien: nil, allergen: <line, scrubbed and trimmed, for display>, raw: <the line as the reply holds it>, unrecognised: true }`. It is
  never routed through DataMapper's error or no-data filters (which would drop `-3^PENICILLIN` or `^LATEX`) and no piece position is
  guessed. Marker lines and empty segments never become entries; a whitespace-only, invisible-only, control-only or invalid-byte-only line does,
  with `raw` preserving its bytes and `allergen` the scrubbed display copy (possibly empty: rely on `raw` and `unrecognised`).
  `raw` is the line **as the reply holds it**: the original bytes for a plain reply, but the text *after* alteration for a `Reply` or
  `Reply::Text` that altered it (an invalid byte becomes U+FFFD, a control character becomes a space), so an altered marker's `raw`
  can equal the marker text. A host must read `unrecognised`, `altered` and `conflict`, never compare `raw` to a sentinel.
  **Known limit, shared with `main`:** on the CIA line path a control character inside a line (US, NUL, VT, FF, TAB, ESC, DEL; RS is
  safe only because `CiaClient` splits on it) is replaced by a space *before* the classifier runs, so the line it sits in reads as one
  `altered: true` row. That joins a row to a marker (`1^PENICILLIN\x1f^No Known Allergies` is one row with severity `No Known Allergies`,
  never `nka`) and equally folds a second allergy into the first row's fields (`1^PENICILLIN\x1f2^LATEX` is one row with allergen
  `PENICILLIN 2` and severity `LATEX`), where the same lines in a plain Array are conflicts. `main` returns the identical row without the
  `altered` flag. ORQQAL writes one row or one marker per node (`CIANBACT.m` `OUT`, `ORQQAL.m` `LIST`), so a mid-line control byte can
  only come from a control byte stored inside a GMRA field.
  If the parser ever returned fewer rows than it was given, the reply is a conflict, never `assessed`. A **false**
  conflict is loud and safe, never a false "no known allergies".
- **Clean replies are unchanged** (byte-identical to `main`, including encodings, except that a line terminator inside an Array
  element is split off instead of kept, e.g. `["7^LATEX^MODERATE\n"]` gives severity `MODERATE`) and carry no `:conflict` key and no `:unrecognised`
  key.

**What a host must do.** A host that reads only `:nka` and `:assessed` is safe in the absence direction ("None recorded" cannot appear
beside a real allergy, and a conflicting reply never reads as assessed). **A host that must show a conflicting list as incomplete must
read `:conflict`.** `Allergy.for_patient` returns the allergy entries only, so it returns the surfaced entries of a conflicting reply
too and cannot tell a verified list from a conflicting one: a host that must make that distinction **must use `Allergy.assessment`**
and read `:assessed` and `:conflict`. **Host-visible changes:** a host that renders rows from `for_patient` will now show the text of
an unrecognised line (for example `-3^PENICILLIN^SEVERE^HIVES`) as an entry with a `nil` `:ien`; that is intended. Because those
entries have no IEN, a host that builds identifiers from the allergen text can collide on them, and nothing in the entry marks the
resulting FHIR resource unconfirmed: the host must read `:unrecognised` / `:conflict` (lakeraven-ehr#672). The patient banner does not
read `:conflict` yet (`AllergyListStatus.from_counts` shows any rows as a loaded list; also #672).
Unproven live (ADR 0009): this is decided from the M routine source; the routine cannot produce a conflicting reply.

### Logging

Off by default. Set `RpmsRpc.logger = Rails.logger` (any object with `info` and `warn`) and each
broker RPC call is logged once, as one line: `rpms_rpc.call rpc="ORWPT ID INFO" context="OR CPRS GUI CHART"
duration_ms=12.3 outcome=ok` at `info`, or `... outcome=error error=RpmsRpc::Client::RpcError` (the
exception class only) at `warn`, after which the exception is re-raised unchanged. Parameters, replies
and error messages are never logged: they can carry access/verify codes, signature codes and DFNs. A
logger that raises never changes the call (#1061). The shipped CIA, XWB and BMX clients are
instrumented; a host's own `RpmsRpc::Client` subclass is not. A call is logged after it finishes,
sign-on included (`CIANBRPC AUTH` on CIA, `XUS AV CODE` on XWB/BMX). Sign-on and context-bind steps
are logged with the client's verdict, so an RPC the broker answered but the client rejected is
`outcome=error`. The line may be written while a caller's own wire lock is held (sign-on,
`with_context`), so a host logger should not block. The entry is written with asynchronous interrupts deferred, so a
caller's timeout is never swallowed; a logger must not use Timeout (or anything else that raises into the
calling thread), because its interrupt is deferred past the logger's own frame and escapes from the RPC
call as `Timeout::ExitException`.

### Exception-message sanitization

Apart from the opt-in call log above, the gem doesn't emit logs of its own; the PHI risk vector is
**exception messages** that interpolate raw broker response payloads
(authentication errors, BMX security / application errors, handshake
rejections). Those raise sites pass through `RpmsRpc.sanitize_error`,
which scrubs PHI patterns via `RpmsRpc::PhiSanitizer.sanitize_message`
before the exception propagates to the host.

This is on by default. To opt out — for example, in a local
forensic-capture session where the raw broker payload is what you
need to see:

```ruby
RpmsRpc.configure { |c| c.unsafe_raw_errors = true }
```

Leave this off in production.

### Reply encoding

Every reply `call_rpc` returns, on XWB, BMX and CIA, is an
`RpmsRpc::Reply`: an `Array` of **UTF-8, `valid_encoding?`** Strings, so
`first`, `map`, `join` and indexing work as before and joining a line with a
UTF-8 literal no longer raises `Encoding::CompatibilityError`.

Bytes that are not valid UTF-8 are replaced with U+FFFD, and the reply says
so:

```ruby
reply = client.call_rpc("ORQQAL LIST", dfn)
reply.altered?        # => true when any line had to be altered
reply.altered_lines   # => zero-based indexes of those lines
RpmsRpc::Reply.altered?(x)  # false for anything that is not an altered Reply
```

**Charset: the wire carries stored bytes untranscoded** (rpms-rpc#476). A stored
`0xB7` bullet (`#8994` XWB CREATE CONTEXT's description) arrives as that one byte
over CIA and over BMX on YottaDB, and over XWB on IRIS (rpms-rpc#659), not as the
UTF-8 pair `C2 B7`; the captures are in `test/fixtures/wire_charset/`. One byte cannot
tell Latin-1 from Windows-1252, so the gem declares no site charset: a reply is read
as UTF-8, and a byte that is not is replaced and reported as altered.

Altered text must never read as verified identity: a host that matches on reply
text (an allergen name, a patient name) must check `altered?` and refuse an
altered line.

**What reaches a host, and where the flag lives**

- `RpmsRpc::Allergy.assessment` / `.for_patient` and `RpmsRpc::Patient.lookup`
  put `altered: true|false` on **every clean row** they return. It is true when
  any text of that row had a byte replaced. Two allergens that differ only in a
  byte the gem replaced read identically, and each says `altered: true`: refuse
  them. The key is additive; no existing key changed.
- A surfaced **unrecognised** entry (`unrecognised: true`, in a `conflict: true`
  reply) carries `altered: true` only when it was altered, and has no `altered`
  key otherwise. A missing key there means "not altered", never "clean": the
  entry is unrecognised, and the reply is a conflict, whatever the key says.
- A reply that arrives as one blob (a CIA `call_rpc_global_array` read) is an
  `RpmsRpc::Reply::Text`: a valid-UTF-8
  **String** that answers `altered?`. `RpmsRpc::Reply.altered?(x)` is the safe
  check for either kind.
- A `Reply` and its lines are **frozen** and a `Reply` is built only through
  `Reply.from_wire`. `shift`, `<<` and `clear` raise, because they would leave
  `altered_lines` pointing at the wrong line. `Reply.from_wire(reply)` keeps the
  alterations the reply already carries.
- Every non-mutating transform returns a plain `Array`/`String` and drops the
  flag: `map`, `select`, `reject`, `+`, `-`, `&`, `|`, `*`, `[]`, `slice`,
  `first`, `last`, `take`, `drop`, `reverse`, `rotate`, `sort`, `sort_by`, `uniq`,
  `compact`, `flatten`, `zip`, `each_slice`, and `String#split`. Ask the reply
  first, or carry `RpmsRpc::Reply.altered?(reply)` forward yourself.
  Coercing a `Reply::Text` (`to_s`, `slice`, `+`) likewise yields a plain `String`, which cannot carry a flag, so a control-altered
  Text coerced to a String reads clean; ask the Text first.
- `DataMapper` carries the flag into what it returns (rpms-rpc#478). A row read
  from a line that had a byte replaced says `altered: true`
  (`fetch_one`, `fetch_many`, `fetch_many_or_nil`, `fetch_many!`, `fetch_lines`
  and the `parse_*` methods behind them; a one-row read is flagged when any line
  of its reply was). A clean row has **no** `altered` key, so every shape a host
  already reads is unchanged: refuse a row whose `row[:altered]` is true. A
  String from `fetch_scalar` or `fetch_text` read from an altered reply is a
  `Reply::Text` that answers `altered?`; a clean one is a plain String.
  So the readers that return DataMapper's rows as they come carry it, among
  them `Patient.search`, `Patient.find`, `Patient.find_by_ssn`,
  `Practitioner.find` and `Practitioner.search`.
- A reader that parses raw lines itself (`lines!`, or `call_rpc` and its own
  split) or builds new rows from DataMapper's does **not** carry the flag
  unless it says so: ask the reply first (`client.call_rpc_lines`) before
  trusting its text. `PatientSelection.find` is one: its rows carry the
  name lookup's flag, but not PTINFO's, whose identifiers it merges in.

On CIA, control characters (and DEL) in a line have always become a space; they
still do, and that is now reported as altered too. Valid non-ASCII text is no
longer turned into spaces. So a row whose RPC uses a control character as a
delimiter says `altered: true`: `ORWDAL32 SYMPTOMS`'s synonym rows (`$C(9)`) and
`BSTS GET CONCEPT DETAIL` (`$C(28)` between ICD codes). CIA's reply grammar also
reports a reply altered when it drops more than one trailing empty line, which a
stock `XUS GET USER INFO` reply has, so its row says `altered: true` with no byte
replaced.

## RPC coverage against a backend (the headline number)

The headline is **per pilot scenario, as the role that plays it** (#818).
A live spec declares the openrpms-ux scenarios it proves beside its role (`proves "S-REG-02.6"`), and `rake test:live` records, in each role's summary (`coverage/live/<role>.json`), every spec it ran with its result and the RPCs it sent, each answered, refused or an error.
`rake rpc:coverage` reads those summaries (`LIVE_SUMMARY_DIR=` points at another directory, such as downloaded CI artifacts, at any depth) against the pilot stories in `data/rpc_coverage/pilot.yml` (registration, scheduling and the chart, each with the role STORIES.md gives its persona):

```sh
LIVE_SUMMARY_DIR=tmp/live-artifacts rake rpc:coverage
# pilot scenarios whose calls are all proven live as their role: 3 of 3 (the scenarios live specs declare, in 10 pilot stories)
#   S-REG-02.6   front_desk_clerk  proven  1 spec(s) passed; 4 call(s), all proven
# registered RPCs a role's live spec got an answer to: ... (answered only as the operator, counted nowhere: ...)
```

- A scenario is **proven** when every spec that declares it ran as its role, passed, and sent at least one RPC.
  It is **short** otherwise, and says why: no spec declares it as that role, no run as that role, a spec failed, or a spec was skipped by its tracked issue (`needs "<option>", tracked:`: the role's row does not hold the option).
- The operator's summary is never read for a scenario: XUPROGMODE answers under every option.
  A run whose account's XUPROGMODE disagrees with its role's row records no spec, so it counts toward nothing.
- `coverage/rpc/scenarios.json` holds every row with its specs and calls.

Below that, the coverage number is measured against **one backend's registry**, not against allowlists
(#270):

```sh
rake rpc:coverage
# RPC coverage: 3.2% (157 / 4914 registered on bcer-9.0-20261124-60d39b6-ydb; 678 excluded) · as provider · declared 419 · unregistered names used 1
```

- **Denominator:** every #8994 name on the openrpms release under test (the latest published
  `-ydb` release, or `OPENRPMS_RELEASE=<tag>`, fetched by `rake openrpms:fetch` into
  `tmp/openrpms/<tag>/`; see [docs/conformance/CAPTURE.md](docs/conformance/CAPTURE.md)),
  minus its unreachable RPCs and the reviewed exclusions in `data/rpc_coverage/exclusions.yml`.
- **Unreachable RPCs are excluded from the release's reach classes (#278, #394, #406, #724):** an RPC whose
  routine or entry point is not on the image, that is inactive, that no context lists, or whose
  every context is out of order cannot be called by any client. openrpms publishes that class per
  RPC (in `<tag>-rpcs.json`), and rpc:coverage computes the exclusions from it each run
  (`rake rpc:exclusions` prints them); none is committed, so none goes stale. Out-of-order RPCs get
  their own reason (`context_out_of_order`), since a site can put a context back in service.
  Reviewed reasons (`gui_plumbing`, `write_needs_fixture`, `stock_defect`, `callee_not_public`) are the only ones committed, each reviewed
  like code. ADR 0004's legacy tier (`data/rpc_tiers/legacy.txt`) is read as the third, `legacy_tier`, for
  each RPC in it that no wrapper sends.
- **"Not in FOIA" is not "not real"; registration is the test (openrpms `docs/CLIENTS.md`).** FOIA is a
  partial public copy of what IHS distributes. On bcer-8.3, 550 registered RPCs had backing routines absent
  from the FOIA *source tree*, and every one was legitimate IHS: most from packages registered in `#9.4`
  whose source IHS does not publish (Clinical Reporting BGP, imaging MAG, dental ADE, BPC), the rest from IHS
  namespaces with no `#9.4` row (AKFR, BMQ). The *built image* closes much of that gap, since KIDS installs
  routines FOIA lacks: `bcer-9.0-20261020-f28336e-iris` marks 203 RPCs `no-routine` and 95 `no-entry-point`
  in its reach face. So: never drop or "fix" a mapping because its routine is missing from FOIA; check the
  release's registry and reach face, and treat a name registered nowhere (no `#8994` row on any captured
  build) as the only sign of an invented RPC. Every invented name found so far was client-side.
- **Covered:** a live run on the release's engine, as a test role other than the operator, got an answer that was not a broker error.
  Unit tests do not count, captured replies included: only a live run shows that a server answered.
  The operator holds XUPROGMODE, so the broker answers it under every option; its run only classifies the RPCs the other roles did not reach (`permission_gap`: a role was refused and the operator answered; `operator_only`; `errors_for_both`; ...).
- **Output:** the one-liner and per-status counts on stdout.
  `coverage/rpc/rpcs.tsv` has every registered RPC, one row each, with its status
  (`covered`, `live_error`, `declared_untested`, `not_declared`, `excluded:<reason>`).
  `coverage/rpc/summary.json` has the same numbers as JSON.
- **Direction, not a gate:** `data/rpc_coverage/config.yml` records `minimum_percent`, the last
  coverage value. The number never fails the task. A drop below it prints a NOTE, and so does a
  rise, together with the value to record. Raise it then, and never lower it.
- **Fails on:** more than `max_unregistered` names that rpms-rpc uses but the registry does not
  register (lower it toward 0, #207), a bad exclusion (unknown reason, unregistered name, or an
  excluded RPC that answered live), a malformed registry, or a sign-on code in the live evidence.

The live evidence is committed in `data/rpc_coverage/live/`, one file per engine and test role:
`iris.provider.json`, `iris.operator.json`, `ydb.provider.json`, `ydb.operator.json`, `ydb.bh_provider.json`, `ydb.scheduler.json`, `ydb.front_desk_clerk.json`.
A file's name never carries a build, a date or a commit, so it keeps its name from one build to the next and GitHub diffs it as one file.
Inside, `backend` is the release tag of the build the run was against, and `runs` holds the latest run's header: when it ran (`at`), the rpms-rpc version and commit (`rpms_rpc`), the role, the context, the case count and the tally of verdicts.
`rpcs` gives each RPC the run sent its outcome, `ok` or `error` with the error text.
A file is the latest run, not a history: each run replaces it, and `git log` keeps the runs before it.
Its bytes are canonical (keys sorted at every level, two-space indent, a trailing newline), so a re-run with the same outcomes changes only the run's header, and an RPC that changes outcome changes only its own lines.
`rpc:coverage` reads the files of the release under test's engine (a `-ydb` release reads `ydb.*.json`), and prints a NOTE when a file's build is not the registry's.

A file is refreshed with a read-only run of the API catalogue as one test role, one broker connection at a time:

```sh
VISTA_RPC_ENV=development rake rpc:live BACKEND=bcer-9.0-20261124-60d39b6-ydb ROLE=provider BROKER_HOST=127.0.0.1 BROKER_PORT=19300 \
  [RPMS_ACCESS=... RPMS_VERIFY=...] [RPMS_CONTEXT="CIAV VUECENTRIC"]
git add data/rpc_coverage/live/ydb.provider.json
```

`BACKEND` is the release tag of the build the broker runs, and its engine names the file (`ydb.provider.json` here); a value that is not a release tag is refused.
The pair is the role's published one (README, Test roles); `RPMS_ACCESS` and `RPMS_VERIFY` give a target's own, and `ROLE=operator` needs `RPMS_VERIFY`.
The run is refused, and writes nothing, unless the account it signs on as is the role's and holds XUPROGMODE exactly when the role's row says so: `ROLE=provider` with PROV123's pair stops at "signed on as PROVIDER,TEST, not PROFILE,MD".
`EVIDENCE=<path>` writes the file somewhere else, as the openrpms release gate does.

The codes are read from the environment and never written. The implementation lives in
`tools/rpc_coverage/`, which is not part of the gem.

This repo is public, so the files are too: the schema is closed, the runner refuses to write a file that carries the sign-on pair, and `test/rpc_coverage/role_evidence_test.rb` checks every committed file for every role's published codes and for canonical bytes.
`rpc:coverage` fails when the release's engine has no file for a role other than the operator, rather than reporting 0%.

The same report can be browsed in SimpleCov's HTML interface:

```sh
rake rpc:coverage_html
open coverage/rpc/html/index.html
```

It maps RPC coverage onto SimpleCov's terms:

| SimpleCov | RPC coverage |
|---|---|
| a file | one #9.4 package: the RPCs whose name begins with its namespace prefix (`<tag>-packages_9_4.txt`, from the same release inventory) |
| a line | one registered RPC, with its status and detail |
| hit | `covered` |
| missed | `live_error`, `declared_untested`, `not_declared` |
| never relevant | `excluded:<reason>` |

So each package's percentage uses the headline's arithmetic, and SimpleCov's total is the headline number.
A registered RPC whose namespace has no #9.4 package is grouped under that namespace and labelled "not a #9.4 package".
On the pinned 0930 registry that is 18 namespaces: AKFR, BEHW, BMQ, BMQG, CIAB, CIAZ, DBTS, DDR, FSC, GMV, the PCMM `SC*` RPCs, VAFC, XDR and XQAL.

## API coverage: public methods proven by a live spec

[ADR 0010](docs/adr/0010-the-consumer-contract.md), assertion 2: every public method is proven by a live spec, and a method without one is not part of the contract.
`rake rpc:api_coverage` reports which methods those are.
It is generated from the code on every run; nothing in it is maintained by hand.

```sh
rake rpc:api_coverage            # summary per module; VERBOSE=1 adds one line per method
# API coverage: 50 / 256 public methods proven by a live spec (19.5%)
#   RpmsRpc::Referral                                 19 /  22
#   RpmsRpc::Problem                                  10 /  14
#   RpmsRpc::Patient                                   7 /  12
#   ...
# unresolved: 21 methods have an RPC name static analysis could not resolve
# unregistered RPCs sent: none
```

- **Public methods:** every public singleton method of a module under `RpmsRpc` whose source is in `lib/rpms_rpc/api/`, nested modules included (`RpmsRpc::BehavioralHealth::Groups`).
  Public helpers mixed in from another module count, because a host can call them.
- **RPCs:** static analysis (Prism) of the method body and of every `lib/rpms_rpc` method it calls, binding the arguments it passes.
  A DataMapper mapping (`DataMapper.x`, `DataMapper[:x]`, or `:x` handed to a helper) resolves through the loaded mapping registry; a `call_rpc*` with a string literal or a String constant resolves to that string.
  An RPC name the analysis cannot bind (a helper whose RPC is its own argument, an expression) is listed under `unresolved`, never guessed.
- **Registered:** each RPC is looked up on the #8994 registry of the openrpms release under test (`rake openrpms:fetch`), with its entry point `TAG^ROUTINE`.
- **Live specs:** every `RpmsRpc::Module.method` call site in `test/live/**`, including a call through a constant the file assigns a module (`BH = RpmsRpc::BehavioralHealth`, then `BH::Groups.groups`) or a parameterless one-line helper that returns one (`def maint = RpmsRpc::SchedulingMaintenance`, then `maint.save_access_type`).
  Each live spec runs as the test role whose work it proves (`runs_as`, see Test roles), so a proven method is proven as those roles.
- **Status:** `proven` when a live spec calls the method, `not_in_contract` when none does.
  This is static: whether the spec passes is `rake test:live`'s answer, per role.

The JSON (default `coverage/api/methods.json`, `OUT=` to override) is the input for a resource-oriented view of the API:

```json
{
  "schema": 2,
  "registry": "bcer-9.0-20261012-e7923a4-ydb",
  "roles": ["provider", "nurse", "medical_assistant", "front_desk_clerk", "registration_supervisor", "scheduler", "billing_technician", "operator"],
  "summary": { "proven": 50, "public": 256, "unresolved_methods": 21, "unregistered_rpcs": [],
               "by_module": { "RpmsRpc::Patient": { "proven": 7, "public": 12 } } },
  "methods": [
    {
      "module": "RpmsRpc::Patient",
      "method": "find",
      "arity": 1,
      "params": [{ "name": "dfn", "kind": "req" }],
      "rpcs": [{ "name": "ORWPT SELECT", "registered": true, "entry_point": "SELECT^ORWPT", "reach": "client-callable", "via": "mapping :patient_select" }],
      "unresolved": [],
      "live_specs": ["test/live/patient_live_test.rb:59"],
      "roles": ["provider"],
      "status": "proven"
    }
  ]
}
```

| Field | Meaning |
|---|---|
| `module`, `method` | `RpmsRpc::Patient` and `find`: the call is `RpmsRpc::Patient.find` |
| `arity`, `params` | Ruby's `Method#arity` and `#parameters`; `kind` is `req`, `opt`, `rest`, `keyreq`, `key`, `keyrest` or `block` |
| `rpcs[]` | each RPC the method sends: `name`, `registered` on the release's registry, `entry_point` (`TAG^ROUTINE`, `null` when not registered), `reach` (its class in the release's `rpcs.json`: `client-callable`, `broker-exempt`, `no-context`, ...; `null` when not registered), `via` (`mapping :name` or `literal`) |
| `unresolved[]` | RPC names the analysis could not bind, with where; empty when every send resolved |
| `live_specs[]` | `file:line` of each call in `test/live/` |
| `roles[]` | the test roles those specs run as (each spec's `runs_as`); empty when there are none |
| `status` | `proven` or `not_in_contract` |

The task is offline and reaches no broker. The implementation lives in `tools/api_coverage/`, which is not part of the gem.

## RPC inventory: every RPC on both engines, and what covers it

`rake rpc:inventory` writes one row per RPC registered on an IRIS and a YottaDB openrpms release, as CSV and Markdown.
A row says where the RPC is registered and callable, its contexts and entry point, which clients use it (VueCentric, BPRM, lakeraven-ehr), the rpms-rpc methods that send it with their REST paths, read or write, resource and operation, its live specs and captured replies, and each release's live verdict and wire cases.
The Markdown starts with a summary: counts per engine, how the engines differ, and how much is wrapped, live-tested and captured.

```sh
rake rpc:inventory                        # the newest published release of each engine
rake rpc:inventory IRIS=<tag> YDB=<tag>   # pinned: the same tags and checkout give the same bytes
# EXPLICIT SUCCESS: rpc:inventory wrote tmp/rpc-inventory/rpc-inventory.csv and tmp/rpc-inventory/rpc-inventory.md: 5592 RPCs, ...; not yet accounted for: iris ..., ydb ...
```

Every registered RPC has one disposition per release (`disposition_iris`, `disposition_ydb`), the first that holds:

| Disposition | Meaning |
|---|---|
| `excluded` | a person decided not to wrap it, with a reason, in `data/rpc_coverage/exclusions.yml` |
| `unreachable` | no client can call it on that release, by its reach class (no routine, no entry point, inactive, no context, out of order) |
| `proven` | a wrapper sends it, and the release's live run passed it (`live_*`) |
| `unaccounted` | none of these: the backlog, whose target is 0 |

The success line prints the `unaccounted` count per release, and the Markdown lists those RPCs, VueCentric-observed first.
To move one, wrap it and add its live spec, or add it to `exclusions.yml` with a reason.
An exclusion is never final: an RPC lakeraven-ehr calls cannot be excluded, and the task fails, naming it, when one is.
`clients` names the client applications an RPC is registered for: each option in `contexts`, nested options included where the release carries them, mapped by the reviewed `data/rpc_inventory/context-clients.tsv` (option, client, basis).
`client_scope` says whether that is `one` client, `shared` by several, or `none`.
An option a release lists that the map lacks fails the task, naming it; add its row, with the evidence, in the same pull request.
`app_specific` names the one client application that reaches or uses an RPC, when only one does: its `clients`, with VueCentric when its sessions or binaries name it, lakeraven-ehr when it calls it, and BPRM when it calls its entry point.
It is blank when several clients do, none does, or the one is a class of clients (`any BMX client`) or `unknown`.
It is a marking, not an exclusion: it changes no disposition, and an RPC only VueCentric or lakeraven-ehr reaches stays in the backlog.
The task prints, and the Markdown shows, per client application the RPCs it may call, those `app_specific` gives it, and how those are accounted for, then rows for the RPCs that are no one application's (shared, a class of clients or unknown, no client); the rows sum to the registered total, or the task fails.
Only VueCentric has recorded sessions, so for any other client the label shows permission, not use.

It downloads each release's `<tag>-rpcs.json`, `<tag>-rpms-rpc-live.json`, `<tag>-harness.json` and `<tag>-conformance-<role>.jsonl` (`-operator` and `-provider`; a release gated before roles carries `-programmer` and `-least_privilege`, read as they are) with `gh` into `tmp/openrpms/<tag>/` (`CACHE=` overrides) once, and writes `tmp/rpc-inventory/` (`OUT=`).
Nothing is committed: the output is a view of published releases, as `rake openrpms:matrix` is.
The client lists are snapshots in `data/rpc_inventory/clients/`, each naming its source.
Refresh them from where each kind of evidence lives when a client changes, then commit the four files:

```sh
rake rpc:inventory_clients CLOUD_RPMS=<dir> OPENRPMS=<dir> LAKERAVEN_EHR=<dir> BPRM_XML=<file>
# EXPLICIT SUCCESS: rpc:inventory_clients wrote data/rpc_inventory/clients/: vuecentric-observed.tsv 145, ...
```

| Snapshot | Source |
|---|---|
| `vuecentric-observed.tsv` | the recorded VueCentric sessions, one row per RPC and recording with its calls: CIA activity-log exports in cloud-rpms `evidence/retained/`, `rpc-trace.sh` recordings in cloud-rpms `docs/analyst/rpc-trace/` (kept out of git there) and openrpms `test/fixtures/client-trace/` |
| `vuecentric-named.txt` | the RPC names the released client's binaries carry, cloud-rpms `scripts/shared/client_named_rpcs.tsv` |
| `lakeraven-ehr-methods.txt` | the rpms-rpc public methods lakeraven-ehr's `app/`, `lib/` and `config/` call, keeping those that send an RPC |
| `bprm-entry-points.txt` | the M entry points BPRM's stored procedures call in process, from its stored-procedure XML; the inventory matches them to each release's registered entry points |

Each header names the repository and the last commit that changed what was read, and the sha256 of any file that commit does not pin.
A source that is missing, is not the named repository, or has uncommitted changes there fails with EXPLICIT FAILURE, and all four snapshots stay as they were.
The same sources give the same bytes.
The VueCentric columns count calls: `vuecentric_calls` sums them over the recorded sessions, and `vuecentric_sessions` counts the sessions that made them.
`excluded` carries rpms-rpc's reviewed decision not to wrap an RPC (`gui_plumbing`, `write_needs_fixture`, `stock_defect` or `callee_not_public` in `data/rpc_coverage/exclusions.yml`, or `legacy_tier` for an RPC in `data/rpc_tiers/legacy.txt` that no wrapper sends); the reach classes are in `reach_*`.
The column definitions are in the Markdown and in `tools/rpc_inventory/`.

Each published release carries both files as assets, so a consumer pins one file by the gem's tag and needs no checkout:

```sh
gh release download <rpms-rpc tag> -R lakeraven/rpms-rpc -p rpc-inventory.csv
```

`.github/workflows/openrpms-tags.yml` writes them at the tagged commit as it creates each release, for that openrpms release and the newest published release of the other engine, uploads them and checks the uploaded bytes.
It adds an "RPC inventory" section to the release notes: both openrpms tags, the `rake rpc:inventory IRIS=<tag> YDB=<tag>` command that writes the same bytes, and the columns added or removed since the previous release that carries the CSV.
A column change is listed there, so a consumer that checks the header can see why it stopped matching.
A tagged commit older than these tasks (before rpms-rpc#833) cannot write this inventory; its release goes without it, and its notes say so, rather than carry one written from a later commit that would describe that commit's coverage.

## Opening a patient

An app opens a patient with `RpmsRpc::Patient.open(dfn)` before it reads that patient's records.
It opens the patient the way VueCentric does: it runs RPMS's sensitive-record check (`DG SENSITIVE RECORD ACCESS`, sent the DFN alone) and, once the user chooses to go on, logs the access (`DG SENSITIVE RECORD BULLETIN`, which files a DG SECURITY LOG entry, #38.1, and sends RPMS's bulletin).

```ruby
opening = RpmsRpc::Patient.open(dfn)
case opening.status
when :open        then show_chart(dfn, warning: opening.messages)  # messages is [] unless RPMS sent a warning to show
when :acknowledge then ask_to_continue(opening.messages)            # RPMS's warning; the chart stays closed
when :refused     then explain(opening.messages)                   # RPMS's reason; open nothing
end

# The user saw the warning and chose to go on:
RpmsRpc::Patient.open(dfn, acknowledge: true)  # checks again, logs the access, answers :open
```

`acknowledge: true` sends the bulletin only when the check still asks for acknowledgment, so the log records a decision the user made, and an app that keeps nothing between the warning and the choice cannot log an access RPMS did not ask about.
A check that answers no documented code, or a bulletin RPMS does not file, raises `Client::RpcError`, and nothing opens.
Both calls run under `OR CPRS GUI CHART`; a user whose account lacks that option is refused (`Client::RpcRefusedError`).

## Order checks

`RpmsRpc::Order.check` runs order checks through `ORWDXC ACCEPT` before an order is saved (#454). Each row is `ORID^checkIEN^CDL^text`. A high or unknown severity requires an override. An empty or unparseable reply is reported as order checks unavailable.

The incomplete-checks memory follows the client object, so a host must reuse one client object per broker connection. A fresh wrapper per request around a shared connection loses it, and OPOS then hides the banner (ORWDXC.m:53,214-229). The memo is an `ObjectSpace::WeakKeyMap`: keys are compared with `eql?` and `hash`, not strict object identity.

## Scheduling list reads

`Scheduling.availability`, `all_appointments`, `hospital_locations`, `clinic_setup`, `resources`, `slot_schedule` and `appointments` raise `RpmsRpc::Client::RpcError` when a BSDX list read fails (#481). Hosts must rescue it. A header-only recordset, including a header behind leading spaces, U+FFFD or C0 control characters, is still a genuine empty result (`[]`). That flattened or junk-prefixed shape is handled defensively; no current client is known to produce it. `CiaClient#parse_cia_reply` strips the sequence echo and the `\x00` ack before `Reply.from_wire`, so `call_rpc` does not flatten them into that prefix.

An error row or a blank line behind that prefix is classified like a plain one: the error raises with its numeric code, and a reply of only blank-after-strip lines raises. `resources`, `slot_schedule` and `appointments` parse the classified lines, so a flattened header maps columns the same way as an unflattened one, and a reply with no header row raises (`no recordset header`) whether or not it is framed. The other four list reads still accept an unframed headerless line list whose every non-blank line contains a caret; a non-blank line with no caret raises (`no recordset header`). An ERRORID header line anywhere raises (`ERRORID recordset`); more than one header line otherwise raises (`unexpected second header`). Both paths do. Before any regex, each String chunk is brought to UTF-8: a chunk that is not UTF-8-tagged is duplicated and force-encoded UTF-8, and bytes that are not valid UTF-8 raise (`reply is not valid UTF-8`). A valid binary-tagged reply parses with UTF-8 values.

The message names the RPC and, for a `-N^` row, the numeric code (`broker error -1`), or a fixed phrase (`ERRORID recordset`, `empty reply`, `no recordset header`, `unexpected second header`, `reply is not valid UTF-8`, `unexpected reply type`). Broker text stays out of the message: it can hold a patient name, and `sanitize_error` does not catch mixed-case names. The failure is never `Encoding::CompatibilityError`. `DataMapper#fetch_many` and `#fetch_many_or_nil` on these mappings keep the old contract for direct mapper callers. Only the Scheduling methods changed.

## Scheduling setup

`SchedulingSetup` reads access types, holidays and a clinic's booking rules with DDR in `CIAV VUECENTRIC`. `SchedulingSetup.creates_visit_at_checkin` reads #9009017.2 (the hospital location's IHS scheduling companion entry), field .09 CREATE VISIT AT CHECK-IN. `CHECKIN^BSDX25` creates the PCC visit through `GETVISIT^BSDAPI4` only when that field's external value is `YES` (BSDX25.m:138: `I $$GET1^DIQ(9009017.2,+BSDXC("HOS LOC"),.09)'="YES" Q`). .09 is a set of codes whose internal `1` is external `YES` (observed live). True only when the .09 row's internal is `1` and its external is `YES` (#530).

A reply with no .09 field row raises `Client::RpcError` (fail closed). Any other .09 row is false. A clinic with no #9009017.2 entry raises `Client::RpcError`, as do a nil or error reply. DDR GETS ENTRY DATA for a missing entry answers the bare reply `["[ERROR]"]` (GETS^DIQ raises DIALOG 601, DDR2 writes only `[ERROR]`), so over the wire a missing entry cannot be told from another failure. That raise is deliberate (fail closed). M itself treats a missing entry as no visit, so a host that gets the raise must not assume check-in will create the visit.

## Retry safety

The gem never retries. `RpmsRpc::RetrySafety` and `lib/rpms_rpc/retry_safety.yml` classify each public method as `read`, `idempotent_write`, or `non_idempotent_write`, as advice to hosts. Only `:read` is `auto_retry_safe?`. An unclassified method is never retry-safe. `bundle exec rake rpc:retry_safety` fails when a public method is unclassified or an entry is stale.

## OpenAPI documents: the RPC surface and the client API

rpms-rpc generates two OpenAPI 3.1 documents (#395), and every GitHub release of the gem carries them as assets (`.github/workflows/openapi-release.yml`).

```sh
rake openrpms:fetch    # the release to describe (latest -ydb, or OPENRPMS_RELEASE=<tag>), into tmp/openrpms/
rake openapi:surface   # pkg/openapi/rpc-surface.openapi.json: every RPC that release registers, addressed as a resource
rake openapi:api       # pkg/openapi/client-api.openapi.json: the gem's public methods, each with the RPCs behind it
rake openapi           # both
```

The surface reads one openrpms file, the `<tag>-rpcs.json` of the release `rake openrpms:fetch` recorded (openrpms#732), through `BuildSurface`, after verifying the bytes the fetch checked against the release's asset digests; the client API is `rake rpc:api_coverage`'s analysis.
Both name the gem commit and the build tag, are byte-identical for the same inputs, and fail unless they are valid OpenAPI 3.1 with every verb and path unique.
[docs/openapi.md](docs/openapi.md) defines every `x-rpms` field, the addressing rules and how to fetch the documents from a release.

## PhiSanitizer secret

`RpmsRpc::PhiSanitizer` uses HMAC-SHA256 to hash patient identifiers
into stable, non-reversible tokens for log lines. Under Rails it
reads the secret from `Rails.application.secret_key_base`. Without
Rails, set the secret explicitly so token hashes stay consistent
across processes:

```ruby
RpmsRpc::PhiSanitizer.secret_key = ENV.fetch("PHI_SANITIZER_SECRET")
```

Leaving the secret unset is acceptable for local development
(falls through to a fixed dev string), but **production deployments
must set it** — otherwise log correlation across restarts and
hosts breaks, and the dev fallback gives operators a false sense
of unique tokens.

## Which broker to use

RPMS has three brokers in front of one RPC registry (`^XWB(8994)`). Any of
them will run any RPC the session's context allows, but they are not
interchangeable: part of an RPC's contract can live in the broker it was
written for. **Call each RPC through the broker, and under the context, its own
client uses** ([ADR 0007](docs/adr/0007-call-each-rpc-through-its-own-broker.md)).

| Broker | Client class | Built for | Use it for |
|---|---|---|---|
| CIA | `RpmsRpc::CiaClient` | The VueCentric chart | Chart RPCs under `CIAV VUECENTRIC` |
| XWB | `RpmsRpc::XwbClient` | CPRS and stock VistA clients | The same chart RPCs on stock VistA, under `OR CPRS GUI CHART` |
| BMX | `RpmsRpc::BmxClient` | IHS's .NET applications | Registration (`AGG`), scheduling (`BSDX`), behavioral health (`AMHG`), referrals (`BMC`), each under its own option |

The wire formats differ too:

- **XWB** — `[XWB]1130` prefix, length-prefixed pack format (XWBTCPM).
- **CIA** — `{CIA}` framing (CIANBLIS).
- **BMX** — `{BMX}LLLLL` prefix, two-stage handshake (the monitor spawns the
  session), and a broker-level error returned with every reply (BMXMON,
  BMXMBRK).

The byte-level framing, sign-on order, context and division binding, and
the engine differences for all three are in
[`docs/BROKER-PROTOCOLS.md`](docs/BROKER-PROTOCOLS.md), written for anyone
implementing a client in another language.

The BMX applications' RPCs can report a failure through BMX's error channel
rather than in the reply. Called over CIA, that failure is not delivered and
the reply reads as a success. Where a backend serves no BMX listener, calling
them over CIA is a deviation: label it, and verify a write by reading it back.

Don't infer the protocol from the port — sites can and do remap.

## Testing

```bash
bundle install
bundle exec rake test
```

The test suite is hermetic: no sockets and no running RPMS.
Where a test needs what RPMS answers, it replays replies recorded from a throwaway container of a published openrpms release.
Those replies live in `test/fixtures/captured_replies/`, one YAML file per RPC, each sealed by its SHA-256 and stamped with the release it was recorded on.
`tools/capture_replies.rb` records them from a spec in `tools/captured_replies/`; never edit one by hand, record it again.
The test reads them through the real `CiaClient` or `BmxClient` (`test/rpms_rpc/captured_replies.rb`), so a recorded reply is parsed exactly as a live one is.
The gem ships no fake of RPMS (ADR 0010): a host tests its own logic against a double of its own adapter, and its RPMS behaviour against a container of a published release.
Proof that each public method works on that release comes from the live specs below, run against that container.

The gem is tested against the latest published openrpms YottaDB release, looked up when the tests run, never pinned here (#724).
The gates (every RPC name registered, every RPC callable, every feature served) read its RPC surface, which `rake openrpms:fetch` downloads into `tmp/openrpms/` and records in `tmp/openrpms/current.json`.
The first `rake test` fetches it if needed, and `OPENRPMS_RELEASE=<tag>` names a specific release.
That needs `gh` with read access to lakeraven/openrpms.
`OPENRPMS_OFFLINE=1` keeps the run hermetic: those gate tests skip, each saying so, and the rest read a small fixture inventory cut from a real release.

The oldest openrpms release this version supports is `bcer-9.0-20261201-5340909-ydb`; CI runs the gates against it as well.
It is the first published YottaDB release that registers `LKR FIELD AUDIT`, which `Audit.field_audit` sends.
This line is the one place that names it: `bundle exec rake openrpms:oldest` reads it from here, and a change that needs something this release lacks moves it in the same pull request.

CI runs all of it: the hermetic `Test` job on every pull request and push, and `.github/workflows/openrpms-release.yml`, which runs the gates and the live specs (once per test role, through `bin/live_engine`, as `rake live:ydb` does) against the latest release and uploads `tested-against.json`, and runs the gates against the oldest supported release.
That workflow runs nightly and by hand, never on a pull request: it holds a token that reads the private openrpms repository, and only code already on main gets it.
It does not run on each push to main, since the live specs take about 22 minutes; the night after a push checks it.
So before pushing a branch, run the gates yourself, against the latest release and then the oldest, which reads each release with your own `gh` login:

```sh
bundle exec rake openrpms:fetch test
OPENRPMS_RELEASE="$(bundle exec rake openrpms:oldest)" bundle exec rake openrpms:fetch test
```

### Test results, quickly

`bundle exec rake report:daily` runs the hermetic suite, then the live specs once per test role a spec runs as (see Test roles), prints a summary with one row per role, and writes one markdown file.
It exits non-zero when a suite fails, errors, runs zero tests, its summary cannot be parsed, or the build under test is unknown.

Point it at a broker in either of two ways.

- **An already-running broker.** Set `BROKER_HOST` and `BROKER_PORT` (a loopback address; `rake test:live` refuses any other host), and `BMX_PORT` for that target's BMX broker: a CIA spec that registers a patient runs its duplicate lookup over BMX (#609). `BUILD`, when set, is the build under test; otherwise the build is the tag of the Docker image that publishes that port. A publish bound to `0.0.0.0` or `::` counts only when that host is loopback (`127.0.0.1`, `localhost`, or `::1`). When the tag cannot be determined, the report records `unknown` and the command exits non-zero.
- **A fresh container of the newest `bcer-*-ydb` release.** `FRESH=1` starts that release's image with its CIA broker (9100) and BMX broker (9101) published on free `127.0.0.1` ports, passes the BMX port to each live run as `BMX_PORT`, waits until the CIA connect answers, runs the suites, and removes the container when it finishes, including after a suite failure, a connect timeout, or an interrupt. The build in the report is that release's tag, including when the image is pinned by digest. A `BUILD` value that names a different tag is an error and the suites do not run; a dry run applies the same check. Each run chooses a unique container name, the time plus a random hex token, before `docker run`, and removes only that name. A failed removal is reported and exits non-zero. `FRESH=1 DRY_RUN=1` prints the plan and leaves Docker, coverage, and the suites untouched. The release is the newest published GitHub release. When `gh api` cannot read that list, or `BUILD` does not match that tag, the error is written to the error stream, no plan is printed, and the command exits non-zero.

Each role signs on with its row's published pair (`lib/rpms_rpc/test_roles.rb`), or with `<ROLE>_ACCESS` and `<ROLE>_VERIFY` when they are set (`PROVIDER_ACCESS`, `OPERATOR_VERIFY`, and so on). Every row's pair is the openrpms `-demo` image's, the operator's included (MANAGER,SYSTEM, `SYS123` / `RPMS.000`, the development credential the openrpms README publishes); a target that is not a `-demo` image sets its own, and `<ROLE>_ACCESS` / `<ROLE>_VERIFY` name it. A role whose pair is then blank is skipped, records `missing <ROLE>_ACCESS/<ROLE>_VERIFY`, and the command exits non-zero. Each role's pair is placed in `RPMS_ACCESS` and `RPMS_VERIFY` only inside that role's `rake test:live` child, with `ROLE` and the broker host and port. That child receives `LIVE_DISPOSABLE=1` when `FRESH=1`, and otherwise only when `LIVE_DISPOSABLE=1` is already set. `BROKER_PROTOCOL`, when set, is passed to that child and not to `rake test`. A signing role's electronic signature code is its row's; `<ROLE>_ESIG` (`PROVIDER_ESIG`), when set, is placed in `RPMS_ESIG` in that child only. The codes stay in that child environment. The printed summary, the report, the plan, and the command line carry the variable names only. A published access code (PMD123) is left as it is; verify and signature codes are always scrubbed.

The file is `coverage/daily/<date>-<build>.md` in this checkout, which git ignores: a report is a day's picture, not evidence.
Coverage does not run for `FRESH=1 DRY_RUN=1`.
When `rake rpc:coverage` can run, its headline is included.
When it cannot, the report says why.
`rake rpc:coverage` reads the live evidence from `data/rpc_coverage/live/`, where it is committed.

The same checks can still be run one at a time:

```sh
bundle exec rake report:daily
FRESH=1 DRY_RUN=1 bundle exec rake report:daily
FRESH=1 bundle exec rake report:daily

bundle exec rake test
bundle exec rake rpc:coverage
```

Each of those prints its own summary: minitest's `runs, assertions, failures, errors, skips` line, the live run's skips listed by issue (a live run in which no spec ran fails), and the coverage headline. Any failure exits non-zero.

#### The live specs on either engine

One command runs the live specs as every test role on one engine, the same way CI does.
`bin/live_engine` holds the loop, and the openrpms release workflow's live jobs run that script, one role per job.

```sh
bundle exec rake live:ydb                                   # each role on a fresh container of the release under test
IMAGE=openrpms:main-ba23a823-ydb bundle exec rake live:ydb  # another image, such as a local openrpms build
bundle exec rake "live:ydb[provider,scheduler]"             # only those roles
LIVE_DISPOSABLE=1 bundle exec rake "live:iris[rpms-iris]"   # each role in turn on a running IRIS container
LIVE_DISPOSABLE=1 bundle exec rake "live:both[rpms-iris]"   # live:ydb, then live:iris
```

- **YottaDB.** The image is the one `rake openrpms:fetch` recorded in `tmp/openrpms/current.json`, or `IMAGE=`.
  Each role gets a fresh container with its CIA (9100) and BMX (9101) brokers on free `127.0.0.1` ports.
  The run waits for the container's health check, runs `rake test:live` as the role, and removes the container, also after a failure or an interrupt.
  The container is the run's own, so its writing specs run (`LIVE_DISPOSABLE=1`).
  An image other than the recorded release is named in `LIVE_BUILD`, so its summaries never pass for the release under test.
- **IRIS.** The container is one already running, named in the brackets; openrpms stands one up with `make fresh-up-iris DAT=<IRIS.DAT>` (named `rpms-iris`).
  The run reads its CIA (9200) and BMX (9101) host ports with `docker port`, runs each role in turn, and never starts, restarts or removes the container.
  One database serves every role, so writes accumulate: set `LIVE_DISPOSABLE=1` only for a container you will throw away, as `fresh-up-iris` makes.
  Without it each writing spec fails with `LIVE_DISPOSABLE=1 is not set`.
  `LIVE_BUILD` names the IRIS.DAT's release; without it the summaries name the container and its engine image.
- **The operator** runs only where its published pair is the target's development credential: an image labelled `org.openrpms.profile=demo`, or an IRIS container openrpms' standup made (`org.openrpms.standup=iris`).

Summaries go to `coverage/live/ydb/<role>.json` and `coverage/live/iris/<role>.json` (under `LIVE_SUMMARY_DIR` when it is set), each role's output beside its summary as `<role>.log`, so one engine's run never overwrites the other's.
Each command ends with a table of every role's runs, failures, errors and skips, and exits non-zero when any role failed.
`rake rpc:coverage` reads every summary under `coverage/live`, both engines' included; `LIVE_SUMMARY_DIR=coverage/live/ydb` reads one engine's.

One role runs by hand against any broker on this machine: set `BROKER_HOST`, `BROKER_PORT`, `BMX_PORT` (the same target's BMX broker, which patient registration uses for its duplicate lookup), `ROLE` and, for a throwaway target, `LIVE_DISPOSABLE=1`, then run `bundle exec rake test:live`.
Its summary is `coverage/live/<role>.json`.
`LIVE_BUILD` names the build in the summary; without it the summary names the release `rake openrpms:fetch` recorded.
A file runs on its own the same way, as a role it declares: `bundle exec ruby -Ilib -Itest test/live/<name>_live_test.rb`.
A spec that writes changes the container's data, so start a new container for a clean run.

#### Test roles

A live spec signs on as a test role, the way an app's tests sign on as an Admin or an Org Manager (#452).

- **Persona**: a role at the clinic, such as the provider or the front desk clerk, as openrpms-ux's `docs/product-cycle/PERSONAS.md` defines it.
- **Test role**: what a test signs on as, named for the persona it plays (`provider`, `front_desk_clerk`).
- **RPMS account**: the NEW PERSON (#200) entry behind a role, with its sign-on pair, the broker options its RPCs may run under, and its keys.
- **Programmer**: an account holding XUPROGMODE. The broker answers a programmer under every option, so a programmer's run proves nothing about permissions. Only the operator is one.

A spec declares its role (`runs_as :scheduler`), and a run signs on as one role (`ROLE=scheduler`) and runs only the specs that declare it; the run's summary says how many spec classes ran as that role and how many belong to another.
A spec also declares the openrpms-ux scenarios it proves (`proves "S-SCH-09.1"`), only when its tests exercise the scenario's Given, When and Then as that role; `rake rpc:coverage` reports the pilot ones (above, RPC coverage).
It adds `whole_then: true` only when its tests assert each scenario's whole Then (`proves "S-VIS-11.2", whole_then: true`); otherwise it proves part of it.
A spec that declares no role fails, and so does one run by hand as a role it does not declare.
`PERSONA` is retired: a run that still sets it fails, naming the `ROLE` to set.
`bundle exec rake test:live_roles` lists every spec under the role that runs it.

The declarations are this repository's rows of openrpms-ux's test plan, `docs/product-cycle/tests/rpms-rpc.tsv` there (openrpms-ux `docs/product-cycle/IMPLEMENTATIONS.md`, "Producers").
Each row is one scenario, one test of the spec that declares it, and one role it runs as: interface `rpc`, `full` or `partial` from `whole_then:`, and the role's RPMS account as `as`.
The rows are read from the specs' source, so writing them needs no broker:

```sh
bundle exec rake test:scenario_plan                                # print the rows
bundle exec rake test:scenario_plan:write OPENRPMS_UX=<checkout>   # write them into an openrpms-ux checkout
bundle exec rake test:scenario_plan:check OPENRPMS_UX=<checkout>   # exit 1 when that file is stale, or a spec declares a scenario its STORIES.md does not have
```

Run `:check` against openrpms-ux's main after changing a `proves` line or renaming a test, and land the written file there.

Each role's account is defined once, in `lib/rpms_rpc/test_roles.rb`; the harness, `rake report:daily` and CI all read it.
The accounts are the openrpms build's published demo users (SEEDPERS) on synthetic data, so their pairs are published there. The operator's pair is the `-demo` image's development credential (`SYS123` / `RPMS.000`, openrpms README quick start); a base or deployed image sets its own, and CI's operator run refuses an image whose `org.openrpms.profile` label is not `demo`.
`RPMS_ACCESS`, `RPMS_VERIFY` and `RPMS_ESIG` override a row's codes for a target whose codes differ.

| Role | RPMS account | Access code | Broker options its RPCs run under | Keys | XUPROGMODE | Runs |
|---|---|---|---|---|---|---|
| `provider` | PROFILE,MD | `PMD123` | CIAV VUECENTRIC, BMXRPC, BSDXRPC, BSTSRPC, BMCRPC, OR CPRS GUI CHART, XQAL GUI ALERTS, LKR FIELD AUDIT | PROVIDER, ORES, BMCZMENU | no | chart and clinical reads, notes, orders, visits, problems, vitals, immunizations, referrals, FileMan audit trails, sign-on and broker behaviour |
| `nurse` | PROFILE,RN | `PRN123` | CIAV VUECENTRIC, BMXRPC, BSDXRPC, BSTSRPC, PSB GUI CONTEXT - USER | PROVIDER, ORELSE | no | BCMA medication administrations; the role refusal and key specs |
| `medical_assistant` | PROFILE,MA | `PMA123` | CIAV VUECENTRIC, BMXRPC, BSDXRPC, BSTSRPC | PROVIDER, OREMAS | no | the role refusal and key specs; the BMX context refusal |
| `front_desk_clerk` | PROFILE,REG | `PREG123` | CIAV VUECENTRIC, AGGRPC, BMXRPC, BSDXRPC | AGZMENU | no | patient registration and edits, coverage, tribal enrollment |
| `registration_supervisor` | PROFILE,REGSUP | `PRSUP123` | CIAV VUECENTRIC, AGGRPC, BMXRPC, BSDXRPC | AGZMENU, AGZMGR, AGZVIEWSSN, DGPF ASSIGNMENT | no | the role refusal and key specs |
| `scheduler` | PROFILE,SCHED | `PSCH123` | CIAV VUECENTRIC, AGGRPC, BMXRPC, BSDXRPC | SDZMENU, SDZREGMENU | no | clinics, availability, booking, check-in and check-out, wait list |
| `bh_provider` | PROFILE,BH | `PBH123` | CIAV VUECENTRIC, BMXRPC, AMHGRPC, OR CPRS GUI CHART | PROVIDER, AMHZMENU, AMHZ DATA ENTRY | no | the Behavioral Health specs, and the role refusal spec (since bcer-9.0-20261124-60d39b6-ydb, https://github.com/lakeraven/openrpms/issues/1299) |
| `care_manager` | PROFILE,CM | `PCM123` | CIAV VUECENTRIC, BMXRPC, BQIRPC | none | no | the iCare (BQI) reads, and the role refusal spec (since openrpms main 4f82f270, https://github.com/lakeraven/openrpms/issues/1401) |
| `billing_technician` | PROFILE,BILL | `PBIL123` | none a broker signs on with (no CIAV VUECENTRIC) | ABMZMENU, ABMDZ EDIT CLAIM AND EXPORT, BARZMENU | no | no spec yet; the CIA sign-on refusal uses its pair |
| `operator` | MANAGER,SYSTEM | `SYS123` | every option (XUPROGMODE) | XUPROGMODE | yes | coverage writes (`BQI PATIENT INSURANCE` needs BQIRPC, which no registration role holds; #814) and build setup |

Least privilege means each row is minimal: the role holds what its persona's work needs and no more.
`test/live/role_refusal_live_test.rb` proves every row: it runs as every role a broker signs on, and each option (AGGRPC, BSDXRPC, BMCRPC, AMHGRPC, OR CPRS GUI CHART, BQIRPC and the BMX broker's BMXRPC) answers the roles whose row holds it and refuses the rest.
When a release changes an account's menus, that spec fails and the row moves with the build.
One guard keeps a run honest: right after sign-on it asks whether the account holds XUPROGMODE, and every spec fails when that disagrees with the role's row, so an operator pair under another role's name cannot hide a permission gap.

PROV123 (PROVIDER,TEST) is not a test role; it stays a stack's staging sign-on.
Where a spec needs an option its role's row does not give yet, it says so with `needs "<option>", tracked: "openrpms#NNN"` and is skipped by that issue until the row holds it.
Since bcer-9.0-20261124-60d39b6-ydb every row holds what its specs need: AMHGRPC for the behavioral health provider (https://github.com/lakeraven/openrpms/issues/1299), and OR CPRS GUI CHART and XQAL GUI ALERTS for the provider (https://github.com/lakeraven/openrpms/issues/1276, https://github.com/lakeraven/openrpms/issues/1277). A run against an older release fails: `test/live/role_refusal_live_test.rb` names AMHGRPC or OR CPRS GUI CHART when the release does not grant it, and the notifications spec is refused XQAL GUI ALERTS.
The behavioral health provider holds OR CPRS GUI CHART since openrpms main 4b8a953d (https://github.com/lakeraven/openrpms/pull/1343), which no published release carries yet, so on bcer-9.0-20261124-60d39b6-ydb the role refusal spec fails for that role on that option.
The care manager holds BQIRPC since openrpms main 4f82f270 (https://github.com/lakeraven/openrpms/issues/1401), which no published release carries yet, so on bcer-9.0-20261124-60d39b6-ydb that role cannot sign on.
A row whose account no build carries yet is marked `pending:` with its openrpms issue: it holds no option, and its specs skip by that issue without signing on. When a build carries the account, drop `pending:` and add the role to the role refusal spec.

- **Wire-format tests** construct packet bytes and assert their layout
- **Captured-reply tests** replay what a published release sent through the real broker client and assert what a host receives
- **Live specs** (`test/live/`) call each public method on a container of a published release, as the test role whose work it proves

### Releasing

A version is released by pushing its tag: `.github/workflows/release.yml` creates the GitHub release of that name.

1. In a pull request, set `RpmsRpc::VERSION` in `lib/rpms_rpc/version.rb` to the next version (Versions and releases), and the version in Installation to match. Merge it once its checks pass.
2. Once CI's `Test` and `Lint` have passed on the merge commit, tag it and push the tag:

   ```sh
   git fetch origin
   git tag v0.5.0 origin/main
   git push origin v0.5.0
   ```

3. The workflow refuses, naming why, unless the tag is `v` + `RpmsRpc::VERSION` at its commit, that commit is on main, and CI's `Test` and `Lint` passed on it.
   It then writes the notes, the titles of the pull requests merged since the previous version (`ruby tools/release_notes.rb notes v0.5.0` prints them on a checkout), creates the release as Latest, reads it back, and attaches the two OpenAPI documents (`openapi-release.yml`).
   After a refusal, fix its cause and run it again for the same tag: `gh workflow run release.yml -R lakeraven/rpms-rpc -f tag=v0.5.0`.
   A release is never replaced; a fix goes out as the next version.
4. Read it back: `gh release view v0.5.0 -R lakeraven/rpms-rpc`.

The notes come from the pull request titles, not from `CHANGELOG.md` or `changelog.d/`.
Bundler's `rake release` is not how a version is released: besides tagging, it pushes the gem to rubygems.org.
Its live guard runs on its own, as a check before tagging, for a release that should also carry live proof: `bundle exec rake release:live_guard`.

The live guard passes only when the live summaries in `coverage/live/`, or `LIVE_SUMMARY_DIR`, prove a green run of exactly what the tag would ship (#361, #441); `rake release` runs it first and refuses to tag or push without it.
Each summary is schema 3. It names the openrpms release it ran against (the one `rake openrpms:fetch` recorded), the source it tested, and the suite it ran, and records `passed`.
The source is a SHA-256 over every file the gemspec ships, plus the gemspec, read from the working tree.
The suite is a SHA-256 over every file under `test/live/` plus `data/rpc_coverage/config.yml`, so a change to the specs or the coverage config is a different suite.
`passed` is true only when every non-skipped result passed.
`CHANGELOG.md` is not shipped, so the release section can quote the live summary without invalidating the source fingerprint.
Anything that is shipped does invalidate the source, including the version bump and a README edit. A change under `test/live/` or to the coverage config invalidates the suite.

So the order for that check is: bump the version and finish every shipped file and the live specs, then `rake live:ydb` (every test role, each on a fresh container of the release under test), then `LIVE_SUMMARY_DIR=coverage/live/ydb bundle exec rake release:live_guard`, then tag.
A run during which a shipped file or the live suite changes is not recorded.
A summary from before schema 3, or for another build, source, or suite, or with `passed` other than true, is refused until `rake test:live` is re-run for that role. Delete the file if that role is not part of the release.

The policy on top of that: a CIA summary is required (`<role>.json`); BMX and XWB summaries are optional, but any that is on disk must be green. A summary must have run against the release under test (`build_source` is `release`), so a run that set `LIVE_BUILD` is refused. A file that skipped more than 10% of its runs is refused. The guard's OK line names the directory it read.

## Contributing

Per [ADR 0002](docs/adr/0002-verified-routine-policy.md), every
new RPC must be verified against actual M source in the
[CIVITAS FOIA-RPMS](https://github.com/CivicActions/FOIA-RPMS)
repository before merge. PRs adding new RPCs must include the
M source reference and update [docs/rpcs.md](docs/rpcs.md).

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
