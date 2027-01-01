package llm4cj

import std.collection.*
import std.deriving.Derive
import oros.json.*

@Derive[Equatable]
public enum LlmWireStreamBlockKind { Text | Reasoning | Refusal | ToolCall | Audio }

public class LlmWireEventIdentity {
    public let blockIndex: ?Int64
    public let choiceIndex: ?Int64
    public let toolCallIndex: ?Int64
    public let outputIndex: ?Int64
    public let contentIndex: ?Int64
    public let summaryIndex: ?Int64
    public let itemId: String
    public let phase: LlmWireOutputPhase
    public init(
        blockIndex!: ?Int64 = None, choiceIndex!: ?Int64 = None,
        toolCallIndex!: ?Int64 = None, outputIndex!: ?Int64 = None,
        contentIndex!: ?Int64 = None, summaryIndex!: ?Int64 = None,
        itemId!: String = "", phase!: LlmWireOutputPhase = LlmWireOutputPhase.Unspecified
    ) {
        this.blockIndex = blockIndex; this.choiceIndex = choiceIndex; this.toolCallIndex = toolCallIndex
        this.outputIndex = outputIndex; this.contentIndex = contentIndex; this.summaryIndex = summaryIndex
        this.itemId = itemId
        this.phase = phase
    }
}

public class LlmWireToolIdentity {
    public let location: LlmWireEventIdentity
    public let callId: String
    public let name: String
    public let kind: LlmWireToolKind
    public init(location: LlmWireEventIdentity, callId: String, name: String, kind!: LlmWireToolKind = LlmWireToolKind.Function) {
        this.location = location; this.callId = callId; this.name = name
        this.kind = kind
    }
}

public enum LlmWireEvent {
    StreamStarted(String, String)
    | ContentBlockStarted(LlmWireStreamBlockKind, LlmWireEventIdentity)
    | TextDelta(String, LlmWireEventIdentity)
    | ReasoningDelta(String, LlmWireEventIdentity)
    | RefusalDelta(String, LlmWireEventIdentity)
    | AudioIdObserved(String, LlmWireEventIdentity)
    | AudioDataDelta(LlmWireAudioChunk, LlmWireEventIdentity)
    | AudioTranscriptDelta(String, LlmWireEventIdentity)
    | AudioExpiryObserved(Int64, LlmWireEventIdentity)
    | CitationAdded(LlmWireCitation, LlmWireEventIdentity)
    | RefusalObserved(LlmWireRefusalBlock)
    | ToolCallStarted(LlmWireToolIdentity)
    | ToolArgumentsDelta(String, LlmWireToolIdentity)
    | ContentBlockCompleted(LlmWireStreamBlockKind, LlmWireEventIdentity)
    | UsageUpdated(LlmWireUsage)
    | ChoiceCompleted(Int64, String)
    | TerminalObserved(LlmWireTerminal)
    | ProviderFailure(LlmWireFailure)
}

public class LlmWireStreamUpdate {
    public let events: Array<LlmWireEvent>
    public let terminal: ?LlmWireTerminal
    public init(events!: Array<LlmWireEvent> = [], terminal!: ?LlmWireTerminal = None) {
        this.events = events; this.terminal = terminal
    }
}

interface WireProtocolStreamDecoder {
    func push(event: SseEvent): LlmWireStreamUpdate
    func finishTransport(): LlmWireTerminal
    func cancel(): LlmWireTerminal
    func observedUsage(): ?LlmWireUsage
}

public class LlmWireStreamLimits {
    public let maxTotalSemanticBytes: Int64
    public let maxTextBytes: Int64
    public let maxReasoningBytes: Int64
    public let maxToolArgumentsBytes: Int64
    public let maxRetainedStateBytes: Int64
    public let maxBlocks: Int64
    public let maxToolCalls: Int64
    public let maxEvents: Int64
    public init(
        maxTotalSemanticBytes!: Int64 = 67108864, maxTextBytes!: Int64 = 33554432,
        maxReasoningBytes!: Int64 = 33554432, maxToolArgumentsBytes!: Int64 = 8388608,
        maxRetainedStateBytes!: Int64 = 67108864,
        maxBlocks!: Int64 = 4096, maxToolCalls!: Int64 = 1024, maxEvents!: Int64 = 1048576
    ) {
        if (maxTotalSemanticBytes < 1 || maxTextBytes < 1 || maxReasoningBytes < 1 || maxToolArgumentsBytes < 1 || maxRetainedStateBytes < 1 || maxBlocks < 1 || maxToolCalls < 1 || maxEvents < 1) {
            throw IllegalArgumentException("invalid stream limits")
        }
        this.maxTotalSemanticBytes = maxTotalSemanticBytes; this.maxTextBytes = maxTextBytes
        this.maxReasoningBytes = maxReasoningBytes; this.maxToolArgumentsBytes = maxToolArgumentsBytes
        this.maxRetainedStateBytes = maxRetainedStateBytes
        this.maxBlocks = maxBlocks; this.maxToolCalls = maxToolCalls; this.maxEvents = maxEvents
    }
}

class StreamBudget {
    private let limits: LlmWireStreamLimits
    private var audioBytes: Int64 = 0
    private var totalBytes: Int64 = 0
    private var textBytes: Int64 = 0
    private var reasoningBytes: Int64 = 0
    private var toolArgumentBytes: Int64 = 0
    private var retainedBytes: Int64 = 0
    private var blocks: Int64 = 0
    private var toolCalls: Int64 = 0
    private var events: Int64 = 0
    init(limits: LlmWireStreamLimits) { this.limits = limits }
    func semantic(value: String, kind: String): Unit {
        let size = value.size; totalBytes += size; retainBytes(size)
        if (totalBytes > limits.maxTotalSemanticBytes) { limit("llm.stream_semantic_too_large", "stream semantic output exceeds configured limit") }
        match (kind) {
            case "text" => textBytes += size; if (textBytes > limits.maxTextBytes) { limit("llm.stream_text_too_large", "stream text exceeds configured limit") }
            case "reasoning" => reasoningBytes += size; if (reasoningBytes > limits.maxReasoningBytes) { limit("llm.stream_reasoning_too_large", "stream reasoning exceeds configured limit") }
            case "tool" => toolArgumentBytes += size; if (toolArgumentBytes > limits.maxToolArgumentsBytes) { limit("llm.stream_tool_arguments_too_large", "stream tool arguments exceed configured limit") }
            case _ => ()
        }
    }
    func retain(value: String): Unit { retainBytes(value.size) }
    func replaceRetainedString(previous: ?String, next: String): Unit {
        if (previous == Some(next)) { return }
        let previousBytes = match (previous) { case Some(value) => Int64(value.size); case None => 0 }
        let nextBytes = Int64(next.size)
        if (nextBytes > previousBytes) {
            retainBytes(nextBytes - previousBytes)
            return
        }
        retainedBytes -= previousBytes - nextBytes
    }
    func audio(size: Int64): Unit {
        if (size > AUDIO_MAX_BYTES - audioBytes) { throw audioLimit() }
        if (size > limits.maxTotalSemanticBytes - totalBytes) { limit("llm.stream_semantic_too_large", "stream semantic output exceeds configured limit") }
        retainBytes(size); audioBytes += size; totalBytes += size
    }
    private func retainBytes(size: Int64): Unit {
        if (size > limits.maxRetainedStateBytes - retainedBytes) { limit("llm.stream_retained_state_too_large", "stream retained state exceeds configured limit") }
        retainedBytes += size
    }
    func block(): Unit { blocks++; if (blocks > limits.maxBlocks) { limit("llm.stream_blocks_too_many", "stream produced too many content blocks") } }
    func toolCall(): Unit { toolCalls++; if (toolCalls > limits.maxToolCalls) { limit("llm.stream_tool_calls_too_many", "stream produced too many tool calls") } }
    func terminalReply(reply: LlmWireReply): Unit {
        for (entry in reply.blocks) { match (entry) {
            case LlmWireOutputBlock.Text(value) => block(); semantic(value.text, "text")
            case LlmWireOutputBlock.Audio(value) => block(); audio(value.audioBytes().size); semantic(value.transcript, "text")
            case LlmWireOutputBlock.Reasoning(value) => block(); semantic(value.text, "reasoning")
            case LlmWireOutputBlock.Refusal(value) => block(); semantic(value.text, "text")
            case LlmWireOutputBlock.ToolCall(value) =>
                block(); toolCall()
                match (value.arguments) {
                    case LlmWireToolArguments.Complete(arguments) => semantic(arguments.stringify(), "tool")
                    case LlmWireToolArguments.InvalidJson(raw) => semantic(raw, "tool")
                    case LlmWireToolArguments.Partial(raw) => semantic(raw, "tool")
                    case LlmWireToolArguments.InvalidShape(arguments) => semantic(arguments.stringify(), "tool")
                    case LlmWireToolArguments.Text(raw) => semantic(raw, "tool")
                    case LlmWireToolArguments.PartialText(raw) => semantic(raw, "tool")
                }
            case LlmWireOutputBlock.NativeReplay(value) =>
                block(); retain(value.payload().stringify())
                match (value.displayReasoning) { case Some(display) => semantic(display, "reasoning"); case None => () }
        } }
    }
    func inputEvent(): Unit { events++; if (events > limits.maxEvents) { limit("llm.stream_events_too_many", "stream consumed too many provider events") } }
    private func limit(code: String, message: String): Nothing { throw LlmWireError(LlmWireErrorKind.LimitExceeded, code, message) }
}

public class LlmWireStreamDecoder {
    private let codec: LlmWireCodec
    private let statusCode: Int64
    private let headers: Array<LlmWireHeader>
    private let framing: SseDecoder
    private let protocol: WireProtocolStreamDecoder
    private let maxErrorBodyBytes: Int64
    private let nowEpochMillis: Int64
    private let errorBody = ArrayList<Byte>()
    private var finalTerminal: ?LlmWireTerminal = None
    private var failed: ?LlmWireError = None

    init(
        codec: LlmWireCodec, statusCode: Int64, headers: Array<LlmWireHeader>,
        streamLimits: LlmWireStreamLimits, sseLimits: LlmWireSseLimits,
        nowEpochMillis!: Int64 = 0, responseContext!: ?LlmWireResponseContext = None
    ) {
        if (statusCode < 100 || statusCode > 599) { throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.http_status_invalid", "HTTP status must be between 100 and 599") }
        this.codec = codec; this.statusCode = statusCode; this.headers = copyValues(headers)
        this.maxErrorBodyBytes = sseLimits.maxErrorBodyBytes
        this.nowEpochMillis = nowEpochMillis
        this.framing = SseDecoder(
            maxEventBytes: sseLimits.maxEventBytes, maxLineBytes: sseLimits.maxLineBytes,
            maxBufferedBytes: sseLimits.maxBufferedBytes, maxEventsPerPush: sseLimits.maxEventsPerPush,
            maxOutputBytesPerPush: sseLimits.maxOutputBytesPerPush
        )
        this.protocol = newWireProtocolStreamDecoder(codec, streamLimits, responseContext: responseContext)
    }

    public func push(chunk: String): LlmWireResult<LlmWireStreamUpdate> { push(chunk.toArray()) }

    public func push(chunk: Array<Byte>): LlmWireResult<LlmWireStreamUpdate> {
        match (failed) { case Some(_) => return LlmWireResult.Err(streamFailedError()); case None => () }
        if (finalTerminal.isSome()) { return LlmWireResult.Err(withCodecContext(LlmWireError(LlmWireErrorKind.InvalidState, "llm.stream_closed", "stream decoder is closed"), codec, LlmTransportPhase.StreamFraming)) }
        if (statusCode < 200 || statusCode >= 300) {
            if (Int64(chunk.size) > maxErrorBodyBytes - Int64(errorBody.size)) {
                let error = withCodecContext(LlmWireError(LlmWireErrorKind.BodyLimit, "llm.body_too_large", "provider error body exceeds configured limit"), codec, LlmTransportPhase.WireDecode)
                failed = Some(error); return LlmWireResult.Err(error)
            }
            for (value in chunk) { errorBody.add(value) }
            return LlmWireResult.Ok(LlmWireStreamUpdate())
        }
        match (framing.push(chunk)) {
            case LlmWireResult.Ok(events) => feed(events)
            case LlmWireResult.Err(error) =>
                let contextual = withObservedUsage(withCodecContext(error, codec, LlmTransportPhase.StreamFraming), protocol.observedUsage())
                failed = Some(contextual); LlmWireResult.Err(contextual)
        }
    }

    public func finish(): LlmWireResult<LlmWireStreamUpdate> {
        match (failed) { case Some(_) => return LlmWireResult.Err(streamFailedError()); case None => () }
        if (finalTerminal.isSome()) { return LlmWireResult.Err(withCodecContext(LlmWireError(LlmWireErrorKind.InvalidState, "llm.stream_closed", "stream decoder is closed"), codec, LlmTransportPhase.StreamFraming)) }
        if (statusCode < 200 || statusCode >= 300) {
            return match (decodeHttpResponse(codec, LlmWireHttpResponse(statusCode, headers, errorBody.toArray()), nowEpochMillis)) {
                case LlmWireResult.Ok(LlmWireResponseState.Terminal(value)) =>
                    finalTerminal = Some(value)
                    LlmWireResult.Ok(LlmWireStreamUpdate(events: terminalEvents(value), terminal: finalTerminal))
                case LlmWireResult.Ok(_) =>
                    let error = withCodecContext(LlmWireError(LlmWireErrorKind.InvalidWire, "llm.stream_terminal_missing", "HTTP error response did not produce a terminal"), codec, LlmTransportPhase.WireDecode)
                    failed = Some(error); LlmWireResult.Err(error)
                case LlmWireResult.Err(error) => failed = Some(error); LlmWireResult.Err(error)
            }
        }
        match (framing.finish()) {
            case LlmWireResult.Err(error) =>
                let contextual = withObservedUsage(withCodecContext(error, codec, LlmTransportPhase.StreamFraming), protocol.observedUsage())
                failed = Some(contextual); LlmWireResult.Err(contextual)
            case LlmWireResult.Ok(events) =>
                match (feed(events)) {
                    case LlmWireResult.Err(error) => LlmWireResult.Err(error)
                    case LlmWireResult.Ok(update) => try {
                        finalTerminal = Some(protocol.finishTransport())
                        LlmWireResult.Ok(LlmWireStreamUpdate(events: update.events, terminal: finalTerminal))
                    } catch (error: LlmWireError) { let contextual = withObservedUsage(error, protocol.observedUsage()); failed = Some(contextual); LlmWireResult.Err(contextual) }
                }
        }
    }

    public func cancel(): LlmWireResult<LlmWireTerminal> {
        match (failed) { case Some(_) => return LlmWireResult.Err(streamFailedError()); case None => () }
        if (let Some(value) <- finalTerminal) { return LlmWireResult.Ok(value) }
        try { let value = protocol.cancel(); finalTerminal = Some(value); LlmWireResult.Ok(value) }
        catch (error: LlmWireError) { let contextual = withCodecContext(error, codec, LlmTransportPhase.SemanticAssembly); failed = Some(contextual); LlmWireResult.Err(contextual) }
    }

    // Package-level protocol hooks keep deterministic state-machine tests independent of SSE framing.
    func push(event: SseEvent): LlmWireStreamUpdate { protocol.push(event) }
    func finishTransport(): LlmWireTerminal { protocol.finishTransport() }

    private func feed(values: Array<SseEvent>): LlmWireResult<LlmWireStreamUpdate> {
        let events = ArrayList<LlmWireEvent>()
        var terminal: ?LlmWireTerminal = None
        try {
            for (value in values) {
                let update = protocol.push(value)
                for (semantic in update.events) { events.add(semantic) }
                match (update.terminal) { case Some(found) => terminal = Some(found); case None => () }
            }
            LlmWireResult.Ok(LlmWireStreamUpdate(events: events.toArray(), terminal: terminal))
        } catch (error: LlmWireError) { let contextual = withObservedUsage(withCodecContext(error, codec, LlmTransportPhase.SemanticAssembly), protocol.observedUsage()); failed = Some(contextual); LlmWireResult.Err(contextual) }
    }

    private func streamFailedError(): LlmWireError {
        withCodecContext(LlmWireError(LlmWireErrorKind.InvalidState, "llm.stream_failed", "stream decoder is poisoned by an earlier error"), codec, LlmTransportPhase.StreamFraming)
    }
}

func terminalEvents(value: LlmWireTerminal): Array<LlmWireEvent> {
    match (value) {
        case LlmWireTerminal.Completed(reply) => [LlmWireEvent.UsageUpdated(reply.usage), LlmWireEvent.TerminalObserved(value)]
        case LlmWireTerminal.ProviderFailed(failure) => [LlmWireEvent.ProviderFailure(failure), LlmWireEvent.TerminalObserved(value)]
        case LlmWireTerminal.Cancelled(_) => [LlmWireEvent.TerminalObserved(value)]
    }
}

func newWireProtocolStreamDecoder(codec: LlmWireCodec, limits: LlmWireStreamLimits, responseContext!: ?LlmWireResponseContext = None): WireProtocolStreamDecoder {
    match (codec.protocol) {
        case LlmWireProtocol.Responses => ResponsesStreamDecoder(codec, limits)
        case LlmWireProtocol.ChatCompletions => ChatStreamDecoder(codec, limits, responseContext: responseContext)
        case LlmWireProtocol.Messages => MessagesStreamDecoder(codec, limits)
    }
}

open class StreamLifecycle {
    protected var terminal: ?LlmWireTerminal = None
    protected var closed = false
    private var failed: ?LlmWireError = None

    protected func guardedPush(codec: LlmWireCodec, operation: () -> LlmWireStreamUpdate): LlmWireStreamUpdate {
        match (failed) { case Some(_) => throw withObservedUsage(withCodecContext(LlmWireError(LlmWireErrorKind.InvalidState, "llm.stream_failed", "stream decoder is poisoned by an earlier error"), codec, LlmTransportPhase.SemanticAssembly), observedUsage()); case None => () }
        try { operation() }
        catch (error: LlmWireError) {
            let contextual = withObservedUsage(withCodecContext(error, codec, LlmTransportPhase.SemanticAssembly), observedUsage())
            failed = Some(contextual); throw contextual
        }
    }

    protected func beforePush(event: SseEvent): Bool {
        if (closed) { throw LlmWireError(LlmWireErrorKind.InvalidState, "llm.stream_closed", "stream decoder is closed") }
        match (terminal) {
            case Some(_) =>
                if (event.data == "[DONE]") { return false }
                throw LlmWireError(LlmWireErrorKind.InvalidWire, "llm.stream_event_after_terminal", "semantic stream event appeared after terminal")
            case None => true
        }
    }

    protected func finish(codec: LlmWireCodec): LlmWireTerminal {
        match (failed) { case Some(_) => throw withCodecContext(LlmWireError(LlmWireErrorKind.InvalidState, "llm.stream_failed", "stream decoder is poisoned by an earlier error"), codec, LlmTransportPhase.SemanticAssembly); case None => () }
        if (closed) { throw withCodecContext(LlmWireError(LlmWireErrorKind.InvalidState, "llm.stream_closed", "stream decoder is closed"), codec, LlmTransportPhase.SemanticAssembly) }
        match (terminal) {
            case Some(value) => closed = true; value
            case None =>
                var evidence = wireJsonObject([WireJsonField("reason", wireJsonString("transport_ended_before_terminal"))])
                match (terminalEvidence()) { case Some(value) => evidence.put("stream", value); case None => () }
                let error = LlmWireError(
                    LlmWireErrorKind.InvalidWire, "llm.stream_terminal_missing", "stream ended without a protocol terminal",
                    provider: codec.provider, phase: Some(LlmTransportPhase.SemanticAssembly), protocol: Some(codec.protocol), dialectId: codec.dialect.compatibilityId,
                    diagnosticJson: Some(evidence.stringify()), usage: observedUsage()
                )
                failed = Some(error); throw error
        }
    }

    protected open func terminalEvidence(): ?JsonNode { None }

    // Usage observed on the wire before the stream ended without a terminal.
    // Protocol decoders override this so abandoned attempts can still be
    // billed for what already streamed; the base saw nothing.
    public open func observedUsage(): ?LlmWireUsage { None }

    protected func cancelStream(codec: LlmWireCodec): LlmWireTerminal {
        match (failed) {
            case Some(_) => throw withCodecContext(LlmWireError(LlmWireErrorKind.InvalidState, "llm.stream_failed", "stream decoder is poisoned by an earlier error"), codec, LlmTransportPhase.SemanticAssembly)
            case None => ()
        }
        match (terminal) {
            case Some(value) => value
            case None =>
                let value = LlmWireTerminal.Cancelled(LlmWireFailure(
                    LlmWireFailureKind.Cancelled, "stream decoding was cancelled", provider: codec.provider, usage: observedUsage()
                ))
                terminal = Some(value)
                value
        }
    }
}

func providerErrorUpdate(codec: LlmWireCodec, raw: JsonNode, storeTerminal: (LlmWireTerminal) -> Unit, usage!: ?LlmWireUsage = None): LlmWireStreamUpdate {
    let failure = providerFailure(codec, raw, usage: usage)
    let value = LlmWireTerminal.ProviderFailed(failure)
    storeTerminal(value)
    LlmWireStreamUpdate(events: [LlmWireEvent.ProviderFailure(failure), LlmWireEvent.TerminalObserved(value)], terminal: Some(value))
}
