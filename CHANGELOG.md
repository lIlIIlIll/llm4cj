# Changelog

All notable changes are recorded here.

## Unreleased

- Breaking: fallible operations now return `LlmWireResult`, including profile and codec factories, checked builder mutations, string decoding, stream creation, WebSocket preparation, replay and continuation. Handle `Err` before using each value. Constructor preconditions and provider terminal outcomes are unchanged.

## [0.3.0-rc1] - Pre-release

- Use Git tag `v0.3.0-rc1` to try this breaking release candidate. CJPM package metadata remains numeric (`0.3.0`).
- Enforce exact HTTP body lengths, preserve failure outcomes across cancellation, reconcile Retry-After headers, bound SSE dispatch, validate named Messages events and reject duplicate Schema type and required entries.

- Make live Provider Smoke optional while requiring the release tag to match the protected main commit. The manifest distinguishes skipped checks from six verified dialects; explicitly requested evidence remains mandatory.

- Replace the yjson dependency with the pinned Oros JSON source and its pure Cangjie dependencies. Keep the public `LlmWireJson` boundary and bounded streaming writes. Patch the bundled DOM reader to preserve `-0` in scalars, objects and arrays.

- Add bounded deterministic request capability reports shared with strict validation, including custom tools, cache positions and audio checks; keep resolver, clock and header decisions at materialization.

- Add Result-returning transcript prefix forks and selected-choice continuation appends. Preserve complete replay groups and cache coordinates, reject open source histories, and permit only newly appended assistant calls to remain pending.

- Add typed OpenAI Chat WAV/MP3 input and six-format fixed/SSE audio output with explicit capabilities and prepared response context. Preserve audio bytes, transcript and usage, enforce bounded per-field RFC4648 decoding, and require canonical order plus an explicit unexpired clock for closed assistant replay. Persist audio with shared snapshot v3; schema-derived fixtures do not claim live media or provider framing proof.

- Add typed Anthropic cache breakpoints at original transcript positions, explicit model capability checks, ordered 5m/1h TTL validation, Automatic slot accounting, and snapshot v3 persistence with complete offline request oracles.

- Promote custom tools and Text/Regex/Lark grammars to the stable package. Tool declarations now expose tagged Function/Custom definitions; preserve raw Text/PartialText inputs and call/result kind through Responses fixed, streamed, WebSocket and continuation paths. Grammar validation remains explicitly unsupported locally.
- Write transcript snapshot v3 when custom or explicit cache semantics require it, retain v2 bytes for older semantics, and continue reading v1/v2/v3. Bound complete Responses, Chat and Messages request serialization to 8 MiB and depth 256 before appending output. These are breaking 0.3.0 changes; see the migration guide.

- Extract structured JSON from a selected final answer without repairing text or treating refusal and truncation as success. Return typed parse/schema outcomes with bounded diagnostics and reuse the tool-schema evaluator.

- Validate common JSON Schema bounds, const, and allOf/anyOf/oneOf with exact numbers, Unicode lengths, nested boolean schemas, and a shared work budget. Preflight unused schemas and reject unknown rules instead of certifying a supported subset as valid.

- Buffer builder appends without copying earlier items, retaining immutable built snapshots and full validation at build time.

- Add the Codex Responses dialect, bounded WebSocket sessions, and an application-owned subscription example with offline OAuth and transport tests.
- Preserve official Responses message identity, refusal completion, assistant message boundaries and phase through continuation and version 2 snapshots; continue reading version 1 without inventing lost metadata.
- Verify eight dialects against independently reviewed complete fixture oracles, including request, fixed, streamed, WebSocket and replay semantics.

- Validate all retry decimal digits after saturation so overflow cannot hide an invalid suffix.

- Merge all observed Messages delta usage counters and retain the latest accepted usage across terminal and error paths.

- Preserve streamed Chat content/refusal logprobs and make truncated tool argument classification and continuation match fixed responses.

- Make JSON string/array factories return Result, enforce bounded construction before output allocation, and keep successful values readable and immutable.
- Validate schema integer/enum by exact JSON value semantics while preserving original numeric literals.

- Replace the separated request `instructions`, `messages`, and `tools` API with one immutable ordered transcript and its initial context. Remove the old request constructor and builder input setters without compatibility shims.
- Preserve dynamic instruction, tool declaration, activation, and deactivation positions; derive the active tool view by replay and validate historical calls against the definitions active at each point.
- Add versioned transcript snapshots, explicit tool definition identities, deterministic duplicate handling, bounded diagnostics, and endpoint/model/dialect-bound native update capability declarations.
- Encode Responses `additional_tools`, Anthropic predeclared/deferred tool references and native update beta headers, and Kimi `system.tools` without collapsing updates into the initial context or falling back to another protocol.
- Update fixtures, public API snapshots, examples, and external consumers for the breaking contract; document the Axyndra integration boundary and reproducible live cache experiment procedure.
- Keep absent cache usage unknown and distinguish it from reported zero. Offline protocol fixtures prove layout and semantics only; no real provider cache benefit is claimed without a recorded live experiment.

See [the v0.2 migration guide](docs/migrating-from-v0.2.md) and [the transcript ADR](docs/adr/0002-ordered-transcript.md). A release tag, remote consumer result, and live provider/cache evidence are separate gates; this entry does not assert that they have run. Evidence is bound to the published source commit in [the implementation record](docs/issue-27-implementation.md).

## [0.1.1]

- Replace protocol-only entry points with `LlmWireCodec`, explicit provider dialects, model capabilities, and strict-only validation.
- Make thinking provider-default by default and reject unsupported or unrepresentable controls.
- Declare per-dialect tool-result error strategies: Anthropic Messages keeps native `is_error`, DeepSeek Messages encodes failures as a `[tool_error]` content marker instead of the ignored `is_error` field, and Messages dialects without a declared strategy stay fail-closed.
- Add protocol-independent tool input contract validation with three opt-in modes, a bounded first-violation diagnostic, and a permanent split between malformed JSON and schema violations.
- Preserve supported provider-native thinking as dialect-bound `NativeReplay`; reject unknown semantic blocks as `Unsupported` with bounded diagnostics.
- Distinguish pending, succeeded, incomplete, and failed response states, including structured provider failures.
- Add stateful incremental decoders with stable block, item, call, choice, and tool-call identities.
- Preserve DeepSeek `reasoning_content` across tool continuation and Responses native/message ordering.
- Enforce aggregate stream limits, message phases, immutable tool identities, executable tool arguments, and request schema invariants.
- Verify public request, fixed-response, and stream fixtures with deterministic byte fragmentation, and refuse release-asset replacement.
- Rebuild SSE parsing around bytes with CR/LF/CRLF, BOM, empty data, persistent fields, complete-event limits, and RFC-compatible `Retry-After` dates.
- Pin the `yjson` dependency to immutable tag `0.1.0` (previously tracked on `main`); the release gate verifies both manifest tag selection and lock resolution against the tag object, with API, error-code, fixture, coverage, consumer, and provider-smoke release evidence.
- Freeze dialect contracts inside codecs, add model-level image modalities (including DeepSeek Vision file/header encoding), and restrict native reasoning replay to built-in dialect identities.
- Count every provider stream event, preserve failed/incomplete Responses classification, and count both CRLF bytes against SSE event limits.
- Require `[DONE]` for built-in Chat transport completion, coalesce pre-identity tool fragments, enforce Responses value-done ordering, and use current OpenAI prompt-cache TTL mapping.
- Verify Provider Smoke workflow provenance and artifact digests before release, and record them in the release manifest.
- Reject unrepresentable custom thinking dialects and invalid thinking/tool-choice combinations, and fail continuation projection before native replay order can change.
- Encode Chat Files API blocks per dialect, reject unmodeled provider semantics, and make SSE retained-byte accounting incremental.
- Isolate custom dialects, cache pre-warm, custom tools, and grammars in `llm4cj.experimental`; bind pre-warm requests to request-aware response expectations.
- Harden patch coverage against missing DA records, verify API changes against the latest release tag, and preserve SSE events emitted during transport finish.

This release intentionally breaks the v0.1 API. See [the migration guide](docs/migrating-from-v0.1.md).

## [0.1.0] - 2026-08-26

- Extract provider-neutral LLM request, reply, and stream codecs.
- Support OpenAI Responses, Chat Completions, Anthropic Messages, and DeepSeek
  request dialects.
- Add incremental SSE decoding, Retry-After parsing, bounded body reads, and
  structured transport errors.
- Use `yjson` for JSON values and parsing.
