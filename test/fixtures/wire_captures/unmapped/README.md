# Unmapped wire captures

Verbatim broker replies for RPCs that no public method of rpms-rpc sends yet.
They are evidence for whoever maps one of them next, so the first wire shape an
implementer meets is a captured one and not a belief.
They claim only what was sent and what came back: no mapping, no piece annotations.

They are the last files under `test/fixtures/wire_captures/`.
The rest retired once live specs sent their RPCs (ADR 0009, rpms-rpc#347).

## What each file holds

One YAML file per RPC:

| key | meaning |
| --- | --- |
| `rpc`, `entry_point` | the RPC and the `TAG^ROUTINE` the pinned build registers for it |
| `release_tag`, `image` | the openrpms release and the image, by digest, the broker ran from |
| `client` | the rpms-rpc client and commit that made the calls |
| `captured_at` | UTC time of the capture run |
| `note` | anything the replies do not say for themselves |
| `captures[]` | one entry per call: `inputs`, `context` (what the synthetic inputs point at), `ack` (`data`, or `error` when the CIA ack byte is `\x01`), `raw_return`, `sha256` |

`raw_return` is the reply exactly as `CiaClient#call_rpc_raw` returned it, CIA framing included, sealed by `sha256`.
Do not edit it.
`test/rpms_rpc/unmapped_wire_captures_test.rb` checks the seal, the ack label, and that each RPC and entry point are what the release named registers.

## Where they came from

A container started fresh from the pinned release image with openrpms `make fresh-up TAG=<tag> IMAGE=<image@digest>`, signed on as the build's staging operator, and called read-only with the synthetic patients and notes that image ships.
No customer instance and no write RPC was involved.

## When a method sends one of these RPCs

Write a live spec that sends it as the role that uses it (ADR 0009), and delete its file here in the same change.
If a hermetic test needs the build's bytes, record them with `tools/capture_replies.rb` into `test/fixtures/captured_replies/`.
