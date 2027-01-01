package llm4cj

import std.collection.*
import std.deriving.Derive
import oros.json.*

class MessageStreamBlock {
    let index: Int64
    let nativeType: String
    var callId = ""
    var name = ""
    let text = StringBuilder()
    let arguments = StringBuilder()
    let signature = StringBuilder()
    let citations = ArrayList<LlmWireCitation>()
    var initialPayload: ?JsonNode = None
    var completed = false
    init(index: Int64, nativeType: String) { this.index = index; this.nativeType = nativeType }
}

@Derive[Equatable]
enum MessagesStreamPhase { AwaitingMessageStart | AcceptingBlocks | AcceptingMessageDeltas }

class MessagesStreamDecoder <: StreamLifecycle & WireProtocolStreamDecoder {
    private let codec: LlmWireCodec
    private let budget: StreamBudget
    private var responseId = ""
    private var model = ""
    private var stopReason = ""
    private var usage = LlmWireUsage()
    private var refusal: ?LlmWireRefusalBlock = None
    private var phase = MessagesStreamPhase.AwaitingMessageStart
    private let blocks = ArrayList<MessageStreamBlock>()
    init(codec: LlmWireCodec, limits: LlmWireStreamLimits) { this.codec = codec; this.budget = StreamBudget(limits) }

    public func push(event: SseEvent): LlmWireStreamUpdate { guardedPush(codec, { => budget.inputEvent(); pushActive(event) }) }
    private func pushActive(event: SseEvent): LlmWireStreamUpdate {
        if (event.hasExplicitName && (event.data == "" || event.data == "[DONE]")) {
            invalidWire("llm.json_invalid", "named Messages event requires a JSON payload", provider: codec.provider)
        }
        if (!beforePush(event) || event.data == "" || event.data == "[DONE]") { return LlmWireStreamUpdate() }
        let root = wireObject(parseWireJson(event.data), "Messages stream event", provider: codec.provider)
        let kind = wireRequiredString(root, "type", provider: codec.provider)
        if (event.hasExplicitName && event.event != kind) {
            invalidWire("llm.messages_event_type_mismatch", "Messages SSE event name differs from JSON type", provider: codec.provider)
        }
        match (kind) {
            case "message_start" =>
                rejectMessagesUsageFieldPlacement(codec, root)
                match (phase) { case MessagesStreamPhase.AwaitingMessageStart => phase = MessagesStreamPhase.AcceptingBlocks; case _ => invalidWire("llm.messages_start_duplicate", "Messages stream started more than once", provider: codec.provider) }
                let message = wireObject(wireRequiredField(root, "message", provider: codec.provider), "Messages start message", provider: codec.provider)
                responseId = optionalStringOrEmpty(message, "id", codec.provider); model = optionalStringOrEmpty(message, "model", codec.provider)
                budget.retain(responseId); budget.retain(model)
                mergeMessagesUsage(message)
                LlmWireStreamUpdate(events: [LlmWireEvent.StreamStarted(responseId, model)])
            case "content_block_start" => startMessagesBlock(root)
            case "content_block_delta" => updateMessagesBlock(root)
            case "content_block_stop" => stopMessagesBlock(root)
            case "message_delta" =>
                if (phase != MessagesStreamPhase.AcceptingBlocks && phase != MessagesStreamPhase.AcceptingMessageDeltas) {
                    invalidWire("llm.messages_delta_out_of_phase", "Messages message_delta appeared outside the message-delta phase", provider: codec.provider)
                }
                for (block in blocks where !block.completed) { invalidWire("llm.messages_content_block_incomplete", "Messages message_delta arrived before all content blocks stopped", provider: codec.provider) }
                let delta = wireObject(wireRequiredField(root, "delta", provider: codec.provider), "Messages message delta", provider: codec.provider)
                var observedStopReason = ""
                match (wireOptionalString(delta, "stop_reason", provider: codec.provider)) {
                    case Some(value) =>
                        if (stopReason != "" && stopReason != value) { invalidWire("llm.messages_stop_reason_mismatch", "Messages stop reason changed across message_delta events", provider: codec.provider) }
                        observedStopReason = value
                        stopReason = value
                    case None => ()
                }
                let effectiveStopReason = if (observedStopReason == "") { stopReason } else { observedStopReason }
                let refusalUpdate: ?LlmWireRefusalBlock = if (delta.field("stop_details").isSome() || (observedStopReason == "refusal" && refusal.isNone())) {
                    decodeMessagesStopDetails(codec, delta, effectiveStopReason, "message_delta")
                } else { None }
                match (refusalUpdate) {
                    case Some(value) => refusal = Some(value)
                    case None => ()
                }
                phase = MessagesStreamPhase.AcceptingMessageDeltas
                let events = ArrayList<LlmWireEvent>()
                match (refusalUpdate) { case Some(value) => events.add(LlmWireEvent.RefusalObserved(value)); case None => () }
                mergeMessagesUsage(root)
                match (wireOptionalObject(root, "usage", provider: codec.provider)) {
                    case Some(_) => events.add(LlmWireEvent.UsageUpdated(usage))
                    case None => ()
                }
                LlmWireStreamUpdate(events: events.toArray())
            case "message_stop" =>
                requireMessagesPhase(MessagesStreamPhase.AcceptingMessageDeltas, "llm.messages_stop_out_of_phase", "Messages message_stop must follow one or more message_delta events")
                if (stopReason == "") { invalidWire("llm.messages_stop_reason_missing", "Messages stream ended without a stop reason", provider: codec.provider) }
                let value = messagesTerminal()
                terminal = Some(value)
                LlmWireStreamUpdate(events: [LlmWireEvent.UsageUpdated(usage), LlmWireEvent.TerminalObserved(value)], terminal: Some(value))
            case "error" => providerErrorUpdate(codec, match (root.field("error")) { case Some(value) => value; case None => root }, { value => terminal = Some(value) }, usage: observedUsage())
            case "ping" => LlmWireStreamUpdate()
            case _ => unsupportedSemantic(codec, kind, root, "llm.messages_stream_event_unsupported", eventType: kind)
        }
    }

    private func mergeMessagesUsage(root: JsonNode): Unit {
        let next = mergeWireUsage(usage, decodeMessagesUsage(codec, root), codec.dialect.contract.usageMergeStyle)
        match (next.serviceTier) {
            case Some(value) => budget.replaceRetainedString(usage.serviceTier, value)
            case None => ()
        }
        usage = next
    }

    private func startMessagesBlock(root: JsonNode): LlmWireStreamUpdate {
        requireMessagesPhase(MessagesStreamPhase.AcceptingBlocks, "llm.messages_block_out_of_phase", "Messages content block started outside the block phase")
        let index = wireRequiredInt(root, "index", provider: codec.provider)
        if (index < 0) { invalidWire("llm.messages_block_index_invalid", "Messages block index must be non-negative", provider: codec.provider) }
        if (findMessageBlock(blocks, index).isSome()) { invalidWire("llm.messages_block_duplicate", "Messages stream started the same block index twice", provider: codec.provider) }
        if (index != blocks.size) { invalidWire("llm.messages_block_index_gap", "Messages block indexes must be contiguous and ordered", provider: codec.provider) }
        let payload = wireObject(wireRequiredField(root, "content_block", provider: codec.provider), "Messages content block", provider: codec.provider)
        budget.retain(payload.stringify())
        let nativeType = wireRequiredString(payload, "type", provider: codec.provider)
        if (nativeType != "text" && nativeType != "thinking" && nativeType != "redacted_thinking" && nativeType != "tool_use") {
            unsupportedSemantic(codec, nativeType, root, "llm.messages_stream_block_unsupported", blockIndex: index, eventType: "content_block_start")
        }
        let block = MessageStreamBlock(index, nativeType)
        if (nativeType == "text") { for (citation in decodeMessagesCitations(codec, payload, index)) { block.citations.add(citation) } }
        budget.block(); if (nativeType == "tool_use") { budget.toolCall() }
        block.initialPayload = Some(payload); block.callId = optionalStringOrEmpty(payload, "id", codec.provider); block.name = optionalStringOrEmpty(payload, "name", codec.provider)
        if (nativeType == "tool_use" && (block.callId == "" || block.name == "")) { invalidWire("llm.messages_tool_call_incomplete", "Messages tool_use start is missing id or name", provider: codec.provider) }
        if (nativeType == "tool_use") {
            let input = wireRequiredField(payload, "input", provider: codec.provider)
            if (input.wireKind != WireJsonKind.Object || input.stringify() != "{}") { invalidWire("llm.messages_tool_input_start_nonempty", "Messages streamed tool_use must start with an empty input object", provider: codec.provider) }
        }
        match (wireOptionalString(payload, if (nativeType == "thinking") { "thinking" } else { "text" }, provider: codec.provider)) { case Some(value) => budget.semantic(value, if (nativeType == "thinking") { "reasoning" } else { "text" }); block.text.append(value); case None => () }
        if (nativeType == "thinking") { match (wireOptionalString(payload, "signature", provider: codec.provider)) { case Some(value) => budget.retain(value); block.signature.append(value); case None => () } }
        blocks.add(block)
        if (nativeType == "tool_use") {
            LlmWireStreamUpdate(events: [LlmWireEvent.ToolCallStarted(LlmWireToolIdentity(
                LlmWireEventIdentity(blockIndex: Some(index)), block.callId, block.name
            ))])
        } else {
            let events = ArrayList<LlmWireEvent>()
            events.add(LlmWireEvent.ContentBlockStarted(
                if (nativeType == "text") { LlmWireStreamBlockKind.Text } else { LlmWireStreamBlockKind.Reasoning },
                LlmWireEventIdentity(blockIndex: Some(index))
            ))
            for (citation in block.citations) { events.add(LlmWireEvent.CitationAdded(citation, LlmWireEventIdentity(blockIndex: Some(index)))) }
            LlmWireStreamUpdate(events: events.toArray())
        }
    }

    private func updateMessagesBlock(root: JsonNode): LlmWireStreamUpdate {
        requireMessagesPhase(MessagesStreamPhase.AcceptingBlocks, "llm.messages_block_out_of_phase", "Messages content delta appeared outside the block phase")
        let index = wireRequiredInt(root, "index", provider: codec.provider)
        let block = match (findMessageBlock(blocks, index)) { case Some(value) => value; case None => invalidWire("llm.messages_delta_without_start", "Messages delta references an unknown block", provider: codec.provider) }
        if (block.completed) { invalidWire("llm.messages_delta_after_stop", "Messages delta appeared after content_block_stop", provider: codec.provider) }
        let delta = wireObject(wireRequiredField(root, "delta", provider: codec.provider), "Messages content delta", provider: codec.provider)
        match ((block.nativeType, wireRequiredString(delta, "type", provider: codec.provider))) {
            case ("text", "text_delta") => let value = wireRequiredString(delta, "text", provider: codec.provider); budget.semantic(value, "text"); block.text.append(value); LlmWireStreamUpdate(events: [LlmWireEvent.TextDelta(value, LlmWireEventIdentity(blockIndex: Some(index)))])
            case ("thinking", "thinking_delta") => let value = wireRequiredString(delta, "thinking", provider: codec.provider); budget.semantic(value, "reasoning"); block.text.append(value); LlmWireStreamUpdate(events: [LlmWireEvent.ReasoningDelta(value, LlmWireEventIdentity(blockIndex: Some(index)))])
            case ("thinking", "signature_delta") => let value = wireRequiredString(delta, "signature", provider: codec.provider); budget.retain(value); block.signature.append(value); LlmWireStreamUpdate()
            case ("tool_use", "input_json_delta") => let value = wireRequiredString(delta, "partial_json", provider: codec.provider); budget.semantic(value, "tool"); block.arguments.append(value); LlmWireStreamUpdate(events: [LlmWireEvent.ToolArgumentsDelta(value, LlmWireToolIdentity(LlmWireEventIdentity(blockIndex: Some(index)), block.callId, block.name))])
            case ("text", "citations_delta") =>
                let raw = wireObject(wireRequiredField(delta, "citation", provider: codec.provider), "Messages citation delta", provider: codec.provider)
                budget.retain(raw.stringify())
                let citation = decodeMessagesCitation(codec, raw, index, "content_block_delta")
                block.citations.add(citation)
                LlmWireStreamUpdate(events: [LlmWireEvent.CitationAdded(citation, LlmWireEventIdentity(blockIndex: Some(index)))])
            case _ => invalidWire("llm.messages_delta_type_mismatch", "Messages delta type does not match the started native block", provider: codec.provider)
        }
    }

    private func stopMessagesBlock(root: JsonNode): LlmWireStreamUpdate {
        requireMessagesPhase(MessagesStreamPhase.AcceptingBlocks, "llm.messages_block_out_of_phase", "Messages content block stopped outside the block phase")
        let index = wireRequiredInt(root, "index", provider: codec.provider)
        let block = match (findMessageBlock(blocks, index)) { case Some(value) => value; case None => invalidWire("llm.messages_block_stop_without_start", "Messages stop references an unknown block", provider: codec.provider) }
        if (block.completed) { invalidWire("llm.messages_block_stop_duplicate", "Messages block stopped twice", provider: codec.provider) }
        block.completed = true
        LlmWireStreamUpdate(events: [LlmWireEvent.ContentBlockCompleted(
            match (block.nativeType) { case "text" => LlmWireStreamBlockKind.Text; case "tool_use" => LlmWireStreamBlockKind.ToolCall; case _ => LlmWireStreamBlockKind.Reasoning },
            LlmWireEventIdentity(blockIndex: Some(index))
        )])
    }

    private func messagesTerminal(): LlmWireTerminal {
        let incomplete = stopReason == "max_tokens" || stopReason == "model_context_window_exceeded" || stopReason == "pause_turn"
        if (!incomplete) { for (block in blocks where !block.completed) { invalidWire("llm.messages_content_block_incomplete", "Messages succeeded with an incomplete content block", provider: codec.provider) } }
        let output = ArrayList<LlmWireOutputBlock>()
        for (block in blocks) { output.add(materializeMessageBlock(codec, block, model: if (model == "") { None } else { Some(model) })) }
        match (refusal) { case Some(value) => output.add(LlmWireOutputBlock.Refusal(value)); case None => () }
        let reply = assembleCanonicalReply(
            responseId, model, output.toArray(), usage, stopReason,
            requireExecutableToolCalls: !incomplete
        )
        if (stopReason == "tool_use" || stopReason == "end_turn" || stopReason == "stop_sequence" || stopReason == "refusal") { validateReplyToolStop(reply, stopReason, "tool_use", ["end_turn", "stop_sequence", "refusal"]) }
        match (stopReason) {
            case "end_turn" | "stop_sequence" | "tool_use" | "refusal" => LlmWireTerminal.Completed(reply)
            case "max_tokens" | "model_context_window_exceeded" | "pause_turn" => LlmWireTerminal.Completed(reply)
            case _ => throw withObservedUsage(LlmWireError(LlmWireErrorKind.Unsupported, "llm.messages_stop_reason_unsupported", "unknown Messages stop reason: " + stopReason, provider: codec.provider), observedUsage())
        }
    }

    public func finishTransport(): LlmWireTerminal { finish(codec) }

    protected override func terminalEvidence(): ?JsonNode {
        let open = ArrayList<JsonNode>()
        for (block in blocks where !block.completed) {
            let entry = wireJsonObject([
                WireJsonField("index", wireJsonNumber(block.index.toString())),
                WireJsonField("native_type", wireJsonString(block.nativeType))
            ])
            if (block.callId != "") { entry.put("tool_call_id", wireJsonString(block.callId)) }
            if (block.name != "") { entry.put("name", wireJsonString(block.name)) }
            let pending = block.arguments.toString()
            if (pending != "") { entry.put("tool_input_fragment_bytes", wireJsonNumber(pending.toArray().size.toString())) }
            open.add(entry)
        }
        Some(wireJsonObject([
            WireJsonField("message_start_seen", wireJsonBool(phase != MessagesStreamPhase.AwaitingMessageStart)),
            WireJsonField("stop_reason_seen", wireJsonBool(stopReason != "")),
            WireJsonField("open_content_block_count", wireJsonNumber(open.size.toString())),
            WireJsonField("open_content_blocks", wireJsonArray(open.toArray()))
        ]))
    }

    public override func observedUsage(): ?LlmWireUsage { observedWireUsage(usage) }
    public func cancel(): LlmWireTerminal { cancelStream(codec) }

    private func requireMessagesPhase(expected: MessagesStreamPhase, code: String, message: String): Unit {
        let matches = match ((phase, expected)) {
            case (MessagesStreamPhase.AwaitingMessageStart, MessagesStreamPhase.AwaitingMessageStart) |
                 (MessagesStreamPhase.AcceptingBlocks, MessagesStreamPhase.AcceptingBlocks) |
                 (MessagesStreamPhase.AcceptingMessageDeltas, MessagesStreamPhase.AcceptingMessageDeltas) => true
            case _ => false
        }
        if (!matches) { invalidWire(code, message, provider: codec.provider) }
    }
}

func findMessageBlock(values: ArrayList<MessageStreamBlock>, index: Int64): ?MessageStreamBlock {
    for (value in values where value.index == index) { return Some(value) }
    None
}

func materializeMessageBlock(codec: LlmWireCodec, block: MessageStreamBlock, model!: ?String = None): LlmWireOutputBlock {
    match (block.nativeType) {
        case "text" => LlmWireOutputBlock.Text(LlmWireTextBlock(block.text.toString(), citations: block.citations.toArray()))
        case "tool_use" =>
            let raw = block.arguments.toString()
            LlmWireOutputBlock.ToolCall(LlmWireToolCallBlock(block.callId, block.name, if (!block.completed) { LlmWireToolArguments.Partial(raw) } else { classifyToolArguments(raw) }))
        case "thinking" =>
            let payload = match (block.initialPayload) { case Some(value) => parseWireJson(value.stringify()); case None => wireJsonObject([WireJsonField("type", wireJsonString("thinking"))]) }
            payload.put("thinking", wireJsonString(block.text.toString())); payload.put("signature", wireJsonString(block.signature.toString()))
            LlmWireOutputBlock.NativeReplay(nativeReplayFromPayload(codec.protocol, codec.dialect.compatibilityId, "thinking", payload, modelConstraint: model, blockOrder: block.index, completion: if (block.completed) { LlmWireOpaqueCompletion.Complete } else { LlmWireOpaqueCompletion.Partial }, displayReasoning: Some(block.text.toString())))
        case "redacted_thinking" =>
            let payload = match (block.initialPayload) { case Some(value) => value; case None => wireJsonObject([WireJsonField("type", wireJsonString("redacted_thinking"))]) }
            LlmWireOutputBlock.NativeReplay(nativeReplayFromPayload(codec.protocol, codec.dialect.compatibilityId, "redacted_thinking", payload, modelConstraint: model, blockOrder: block.index, completion: if (block.completed) { LlmWireOpaqueCompletion.Complete } else { LlmWireOpaqueCompletion.Partial }))
        case _ => throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.messages_stream_block_unsupported", "unknown streamed block cannot be materialized")
    }
}
