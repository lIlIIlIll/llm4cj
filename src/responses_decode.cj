package llm4cj

import std.collection.*
import oros.json.*

func decodeResponsesResponse(codec: LlmWireCodec, root: JsonNode, resolvedPhases!: Array<LlmWireOutputPhase> = [], completedCustomInputs!: Array<Int64> = []): LlmWireResponseState {
    match (wireOptionalObject(root, "error", provider: codec.provider)) { case Some(error) => return LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(providerFailure(codec, error, usage: observedWireUsage(decodeResponsesUsage(codec, root))))); case None => () }
    validateOptionalIdentity(codec, root, "object", "response")
    let status = wireRequiredString(root, "status", provider: codec.provider)
    if (status == "completed" || status == "incomplete") {
        let _ = match (wireOptionalArray(root, "output", provider: codec.provider)) { case Some(value) => value; case None => invalidWire("llm.field_missing", "terminal Responses response is missing output", provider: codec.provider) }
    }
    let reply = try {
        responsesReply(codec, root, resolvedPhases: resolvedPhases, completedCustomInputs: completedCustomInputs)
    } catch (error: LlmWireError) {
        throw withObservedUsage(error, observedWireUsage(decodeResponsesUsage(codec, root)))
    }
    match (status) {
        case "queued" => LlmWireResponseState.Pending(LlmWirePendingReply.Queued(reply))
        case "in_progress" => LlmWireResponseState.Pending(LlmWirePendingReply.InProgress(reply))
        case "completed" => LlmWireResponseState.Terminal(LlmWireTerminal.Completed(reply))
        case "incomplete" => LlmWireResponseState.Terminal(LlmWireTerminal.Completed(replyWithChoiceOutcome(
            reply, LlmWireChoiceOutcome.Incomplete(incompleteReason(root))
        )))
        case "failed" => LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(match (wireOptionalObject(root, "error", provider: codec.provider)) { case Some(error) => providerFailure(codec, error, usage: observedWireUsage(reply.usage)); case None => LlmWireFailure(LlmWireFailureKind.ProviderError, "provider response failed", provider: codec.provider, usage: observedWireUsage(reply.usage)) }))
        case "cancelled" => LlmWireResponseState.Terminal(LlmWireTerminal.Cancelled(LlmWireFailure(LlmWireFailureKind.Cancelled, "provider response was cancelled", provider: codec.provider, usage: observedWireUsage(reply.usage))))
        case _ => throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.responses_status_unsupported", "unknown Responses status: " + status, provider: codec.provider, usage: observedWireUsage(reply.usage))
    }
}

func replyWithChoiceOutcome(reply: LlmWireReply, outcome: LlmWireChoiceOutcome): LlmWireReply {
    LlmWireReply(
        responseId: reply.responseId, model: reply.model, usage: reply.usage,
        rawStopReason: reply.rawStopReason,
        choices: [LlmWireChoice(0, reply.blocks, outcome, rawStopReason: reply.rawStopReason, messageSpans: reply.choices[0].messageSpans)]
    )
}

func responsesReply(codec: LlmWireCodec, root: JsonNode, resolvedPhases!: Array<LlmWireOutputPhase> = [], completedCustomInputs!: Array<Int64> = []): LlmWireReply {
    let blocks = ArrayList<LlmWireOutputBlock>()
    let spans = ArrayList<LlmWireAssistantMessageSpan>()
    let toolCallIds = HashSet<String>()
    let customCallIds = HashSet<String>()
    match (wireOptionalArray(root, "output", provider: codec.provider)) {
        case Some(items) => for (itemIndex in 0..items.size) {
            let raw = items[itemIndex]
            let item = wireObject(raw, "Responses output item", provider: codec.provider)
            let kind = wireRequiredString(item, "type", provider: codec.provider)
            rejectResponsesItemSemantic(codec, item, itemIndex)
            match (kind) {
                case "message" =>
                    validateOptionalIdentity(codec, item, "role", "assistant")
                    let phase = if (itemIndex < resolvedPhases.size) { mergeResponsesPhase(codec, resolvedPhases[itemIndex], decodeResponsesPhase(codec, item, itemIndex)) } else { decodeResponsesPhase(codec, item, itemIndex) }
                    let blockStart = blocks.size
                    match (wireOptionalString(item, "status", provider: codec.provider)) { case Some(value) => if (value != "completed" && value != "incomplete" && value != "in_progress") { invalidWire("llm.responses_message_status_invalid", "Responses message output has an invalid status", provider: codec.provider) }; case None => () }
                    match (wireOptionalArray(item, "content", provider: codec.provider)) {
                    case Some(content) => for (contentIndex in 0..content.size) { decodeResponsesContent(codec, wireObject(content[contentIndex], "Responses content block", provider: codec.provider), blocks, contentIndex, phase) }
                    case None => invalidWire("llm.field_missing", "Responses message output is missing content", provider: codec.provider)
                }
                    spans.add(LlmWireAssistantMessageSpan(blockStart, blocks.size - blockStart, phase: phase))
                case "function_call" =>
                    let rawArguments = wireRequiredString(item, "arguments", provider: codec.provider)
                    let callId = wireRequiredString(item, "call_id", provider: codec.provider)
                    if (customCallIds.contains(callId)) {
                        invalidWire("llm.tool_call_id_duplicate", "Responses output repeats a tool call ID", provider: codec.provider)
                    }
                    let _ = toolCallIds.add(callId)
                    blocks.add(LlmWireOutputBlock.ToolCall(LlmWireToolCallBlock(callId, wireRequiredString(item, "name", provider: codec.provider), classifyToolArguments(rawArguments))))
                case "custom_tool_call" =>
                    requireResponsesCustomTool(codec, item, itemIndex)
                    let callId = wireRequiredString(item, "call_id", provider: codec.provider)
                    if (!toolCallIds.add(callId)) {
                        invalidWire("llm.tool_call_id_duplicate", "Responses output repeats a tool call ID", provider: codec.provider)
                    }
                    let _ = customCallIds.add(callId)
                    let rawInput = wireRequiredString(item, "input", provider: codec.provider)
                    let status = wireOptionalString(item, "status", provider: codec.provider)
                    if (status.isSome() && status != Some("completed") && status != Some("incomplete") && status != Some("in_progress")) { invalidWire("llm.responses_custom_status_invalid", "custom tool call has an invalid status", provider: codec.provider) }
                    let complete = wireRequiredString(root, "status", provider: codec.provider) == "completed" || status == Some("completed") || completedCustomInputs.contains(itemIndex)
                    if (complete && status.isSome() && status != Some("completed")) { invalidWire("llm.responses_custom_status_mismatch", "custom input completion conflicts with item status", provider: codec.provider) }
                    blocks.add(LlmWireOutputBlock.ToolCall(LlmWireToolCallBlock(callId, wireRequiredString(item, "name", provider: codec.provider), if (complete) { LlmWireToolArguments.Text(rawInput) } else { LlmWireToolArguments.PartialText(rawInput) })))
                case "reasoning" => blocks.add(LlmWireOutputBlock.NativeReplay(nativeFromNative(codec, item, kind, responsesReasoningDisplay(item, codec.provider), optionalStringOrNone(root, "model", codec.provider), blocks.size)))
                case _ => unsupportedSemantic(codec, kind, item, "llm.responses_block_unsupported", blockIndex: itemIndex)
            }
        }
        case None => ()
    }
    assembleCanonicalReply(
        optionalStringOrEmpty(root, "id", codec.provider), optionalStringOrEmpty(root, "model", codec.provider),
        blocks.toArray(), decodeResponsesUsage(codec, root), wireRequiredString(root, "status", provider: codec.provider),
        requireExecutableToolCalls: wireRequiredString(root, "status", provider: codec.provider) == "completed", messageSpans: spans.toArray()
    )
}

func decodeResponsesContent(codec: LlmWireCodec, block: JsonNode, output: ArrayList<LlmWireOutputBlock>, blockIndex: Int64, phase: LlmWireOutputPhase): Unit {
    if (codec.dialect.compatibilityId == "openai.codex.responses.v1") { rejectResponsesContentSemantic(codec, block, blockIndex, "response.content_part") }
    let kind = wireRequiredString(block, "type", provider: codec.provider)
    match (kind) {
        case "output_text" =>
            output.add(LlmWireOutputBlock.Text(LlmWireTextBlock(
                wireRequiredString(block, "text", provider: codec.provider),
                annotations: decodeResponsesAnnotations(codec, block, blockIndex),
                logprobs: decodeTokenLogprobs(codec, block, "logprobs", blockIndex, "response.output_text"),
                phase: phase
            )))
        case "refusal" => output.add(LlmWireOutputBlock.Refusal(LlmWireRefusalBlock(wireRequiredString(block, "refusal", provider: codec.provider))))
        case _ => unsupportedSemantic(codec, kind, block, "llm.responses_block_unsupported", blockIndex: blockIndex)
    }
}

func decodeResponsesPhase(codec: LlmWireCodec, item: JsonNode, blockIndex: Int64): LlmWireOutputPhase {
    match (wireOptionalString(item, "phase", provider: codec.provider)) {
        case Some("commentary") => LlmWireOutputPhase.Commentary
        case Some("final_answer") => LlmWireOutputPhase.Final
        case Some(value) => unsupportedSemantic(codec, "phase:" + value, item["phase"], "llm.responses_semantic_unsupported", blockIndex: blockIndex, eventType: "response.output_item")
        case None => LlmWireOutputPhase.Unspecified
    }
}

func rejectResponsesItemSemantic(codec: LlmWireCodec, item: JsonNode, blockIndex: Int64): Unit {
    let phase = decodeResponsesPhase(codec, item, blockIndex)
    if (phase != LlmWireOutputPhase.Unspecified && wireRequiredString(item, "type", provider: codec.provider) != "message") {
        unsupportedSemantic(codec, "phase", item["phase"], "llm.responses_semantic_unsupported", blockIndex: blockIndex, eventType: "response.output_item")
    }
    match (wireOptionalString(item, "namespace", provider: codec.provider)) {
        case Some(value) => if (value != "") { unsupportedSemantic(codec, "namespace", item["namespace"], "llm.responses_semantic_unsupported", blockIndex: blockIndex, eventType: "response.output_item") }
        case None => ()
    }
    if (wireRequiredString(item, "type", provider: codec.provider) == "custom_tool_call") {
        requireResponsesCustomTool(codec, item, blockIndex)
    }
}

func requireResponsesCustomTool(codec: LlmWireCodec, item: JsonNode, blockIndex: Int64): Unit {
    if (item.field("created_by").isSome()) {
        throw LlmWireError(
            LlmWireErrorKind.Unsupported, "llm.custom_tool_semantic_unsupported",
            "custom tool actor metadata cannot be represented safely", provider: codec.provider,
            diagnosticJson: Some("{\"native_type\":\"created_by\"}"), phase: Some(LlmTransportPhase.SemanticAssembly),
            protocol: Some(codec.protocol), dialectId: codec.dialect.compatibilityId, blockIndex: blockIndex
        )
    }
    if (codec.dialect.contract.customToolFormats.isEmpty()) { unsupportedSemantic(codec, "custom_tool_call", item, "llm.custom_tool_unsupported", blockIndex: blockIndex) }
    let callId = wireRequiredString(item, "call_id", provider: codec.provider)
    let name = wireRequiredString(item, "name", provider: codec.provider)
    if (callId == "" || !validToolName(name)) {
        invalidWire("llm.tool_call_incomplete", "custom tool call requires an id and a valid name", provider: codec.provider)
    }
    match (item.field("async")) {
        case Some(value) =>
            if (value.wireKind != WireJsonKind.Boolean) { invalidWire("llm.field_type_invalid", "async must be a boolean", provider: codec.provider) }
            if (value.bool) { unsupportedSemantic(codec, "async", value, "llm.custom_tool_semantic_unsupported", blockIndex: blockIndex) }
        case None => ()
    }
    match (wireOptionalObject(item, "caller", provider: codec.provider)) {
        case Some(value) =>
            if (wireRequiredString(value, "type", provider: codec.provider) != "direct" || value.fields.size != 1) { unsupportedSemantic(codec, "caller", value, "llm.custom_tool_semantic_unsupported", blockIndex: blockIndex) }
        case None => ()
    }
    match (item.field("namespace")) {
        case Some(value) => if (value.wireKind != WireJsonKind.Text) { invalidWire("llm.field_type_invalid", "custom tool namespace must be a string", provider: codec.provider) }
        case None => ()
    }
}

func mergeResponsesPhase(codec: LlmWireCodec, known: LlmWireOutputPhase, observed: LlmWireOutputPhase): LlmWireOutputPhase {
    if (observed == LlmWireOutputPhase.Unspecified) { return known }
    if (known != LlmWireOutputPhase.Unspecified && known != observed) { invalidWire("llm.responses_phase_mismatch", "Responses assistant message phase changed", provider: codec.provider) }
    observed
}

// Streaming keeps failing closed until annotations and logprobs are represented in payload events.
func rejectResponsesContentSemantic(codec: LlmWireCodec, block: JsonNode, blockIndex: Int64, eventType: String): Unit {
    rejectNonEmptySemanticArray(codec, block, "annotations", "llm.responses_semantic_unsupported", blockIndex, eventType)
    rejectNonEmptySemanticArray(codec, block, "logprobs", "llm.responses_semantic_unsupported", blockIndex, eventType)
}

func decodeResponsesAnnotations(codec: LlmWireCodec, block: JsonNode, blockIndex: Int64): Array<LlmWireAnnotation> {
    let output = ArrayList<LlmWireAnnotation>()
    match (wireOptionalArray(block, "annotations", provider: codec.provider)) {
        case None => ()
        case Some(values) => for (raw in values) {
            let value = wireObject(raw, "Responses output annotation", provider: codec.provider)
            let kind = wireRequiredString(value, "type", provider: codec.provider)
            match (kind) {
                case "url_citation" => output.add(LlmWireAnnotation.UrlCitation(LlmWireCitation(
                    LlmWireCitationKind.Url, startIndex: wireOptionalInt(value, "start_index", provider: codec.provider),
                    endIndex: wireOptionalInt(value, "end_index", provider: codec.provider),
                    url: wireRequiredString(value, "url", provider: codec.provider),
                    title: match (wireOptionalString(value, "title", provider: codec.provider)) { case Some(found) => found; case None => "" }
                )))
                case "file_citation" => output.add(LlmWireAnnotation.FileCitation(LlmWireCitation(
                    LlmWireCitationKind.File, startIndex: wireOptionalInt(value, "index", provider: codec.provider),
                    fileId: wireRequiredString(value, "file_id", provider: codec.provider),
                    filename: match (wireOptionalString(value, "filename", provider: codec.provider)) { case Some(found) => found; case None => "" }
                )))
                case _ => unsupportedSemantic(codec, kind, value, "llm.responses_annotation_unsupported", blockIndex: blockIndex, eventType: "response.output_text")
            }
        }
    }
    output.toArray()
}

func rejectNonEmptySemanticArray(codec: LlmWireCodec, value: JsonNode, field: String, code: String, blockIndex: Int64, eventType: String): Unit {
    match (wireOptionalArray(value, field, provider: codec.provider)) {
        case Some(items) => if (!items.isEmpty()) { unsupportedSemantic(codec, field, value[field], code, blockIndex: blockIndex, eventType: eventType) }
        case None => ()
    }
}

func responsesReasoningDisplay(item: JsonNode, provider: String): ?String {
    let output = StringBuilder()
    for (fieldName in ["summary", "content"]) {
        match (item.field(fieldName)) {
            case None => ()
            case Some(value) =>
                if (value.wireKind == WireJsonKind.Null) { continue }
                if (value.wireKind == WireJsonKind.Text) { output.append(value.text); continue }
                if (value.wireKind != WireJsonKind.List) {
                    invalidWire("llm.field_type_invalid", fieldName + " must be a string, array, or null", provider: provider)
                }
                for (raw in value.items) {
                    let part = wireObject(raw, "Responses reasoning part", provider: provider)
                    match (wireOptionalString(part, "text", provider: provider)) {
                        case Some(text) => output.append(text)
                        case None => ()
                    }
                }
        }
    }
    let value = output.toString()
    if (value == "") { None } else { Some(value) }
}

func incompleteReason(root: JsonNode): LlmWireIncompleteReason {
    match (wireOptionalObject(root, "incomplete_details")) {
        case Some(details) => match (wireOptionalString(details, "reason")) {
            case Some("max_output_tokens") => LlmWireIncompleteReason.MaxTokens
            case Some("content_filter") => LlmWireIncompleteReason.ContentFilter
            case Some(value) => LlmWireIncompleteReason.Other(value)
            case None => LlmWireIncompleteReason.Other("incomplete")
        }
        case None => LlmWireIncompleteReason.Other("incomplete")
    }
}

func decodeResponsesUsage(codec: LlmWireCodec, root: JsonNode): LlmWireUsage {
    match (wireOptionalObject(root, "usage", provider: codec.provider)) {
        case None => LlmWireUsage()
        case Some(usage) =>
            let inputDetails = match (wireOptionalObject(usage, "input_tokens_details", provider: codec.provider)) { case Some(value) => value; case None => wireJsonObject([]) }
            let outputDetails = match (wireOptionalObject(usage, "output_tokens_details", provider: codec.provider)) { case Some(value) => value; case None => wireJsonObject([]) }
            LlmWireUsage(
                inputTokens: wireOptionalUsageInt(usage, "input_tokens", codec.provider), outputTokens: wireOptionalUsageInt(usage, "output_tokens", codec.provider),
                reasoningTokens: wireOptionalUsageInt(outputDetails, "reasoning_tokens", codec.provider), cacheReadTokens: wireOptionalUsageInt(inputDetails, "cached_tokens", codec.provider),
                cacheWriteTokens: wireOptionalUsageInt(inputDetails, "cache_write_tokens", codec.provider), totalTokens: wireOptionalUsageInt(usage, "total_tokens", codec.provider),
                serviceTier: wireOptionalString(root, "service_tier", provider: codec.provider),
                source: LlmWireUsageSource.ProviderReported(codec.provider, codec.dialect.compatibilityId)
            )
    }
}
