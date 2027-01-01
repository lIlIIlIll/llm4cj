package llm4cj

import std.collection.*
import oros.json.*

func decodeMessagesResponse(codec: LlmWireCodec, root: JsonNode): LlmWireResponseState {
    if (optionalStringOrEmpty(root, "type", codec.provider) == "error") {
        let error = match (root.field("error")) { case Some(value) => value; case None => root }
        return LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(providerFailure(codec, error, usage: observedWireUsage(decodeMessagesUsage(codec, root)))))
    }
    validateOptionalIdentity(codec, root, "type", "message")
    validateOptionalIdentity(codec, root, "role", "assistant")
    let content = match (wireOptionalArray(root, "content", provider: codec.provider)) { case Some(value) => value; case None => invalidWire("llm.field_missing", "Messages response is missing content", provider: codec.provider) }
    let blocks = ArrayList<LlmWireOutputBlock>()
    let modelConstraint = optionalStringOrNone(root, "model", codec.provider)
    for (blockIndex in 0..content.size) {
        let raw = content[blockIndex]
        let block = wireObject(raw, "Messages content block", provider: codec.provider)
        let kind = wireRequiredString(block, "type", provider: codec.provider)
        match (kind) {
            case "text" =>
                blocks.add(LlmWireOutputBlock.Text(LlmWireTextBlock(
                    wireRequiredString(block, "text", provider: codec.provider),
                    citations: decodeMessagesCitations(codec, block, blockIndex)
                )))
            case "tool_use" =>
                let input = wireRequiredField(block, "input", provider: codec.provider)
                let arguments = if (input.wireKind == WireJsonKind.Object) { LlmWireToolArguments.Complete(LlmWireJson.fromJsonNode(input)) } else { LlmWireToolArguments.InvalidShape(LlmWireJson.fromJsonNode(input)) }
                blocks.add(LlmWireOutputBlock.ToolCall(LlmWireToolCallBlock(wireRequiredString(block, "id", provider: codec.provider), wireRequiredString(block, "name", provider: codec.provider), arguments)))
            case "thinking" => blocks.add(LlmWireOutputBlock.NativeReplay(nativeFromNative(codec, block, kind, wireOptionalString(block, "thinking", provider: codec.provider), modelConstraint, blockIndex)))
            case "redacted_thinking" => blocks.add(LlmWireOutputBlock.NativeReplay(nativeFromNative(codec, block, kind, None, modelConstraint, blockIndex)))
            case _ => unsupportedSemantic(codec, kind, block, "llm.messages_block_unsupported", blockIndex: blockIndex)
        }
    }
    let stop = wireRequiredString(root, "stop_reason", provider: codec.provider)
    let stopRefusal = decodeMessagesStopDetails(codec, root, stop, "message")
    match (stopRefusal) { case Some(value) => blocks.add(LlmWireOutputBlock.Refusal(value)); case None => () }
    let reply = assembleCanonicalReply(
        optionalStringOrEmpty(root, "id", codec.provider), optionalStringOrEmpty(root, "model", codec.provider),
        blocks.toArray(), decodeMessagesUsage(codec, root), stop,
        requireExecutableToolCalls: stop != "max_tokens" && stop != "model_context_window_exceeded" && stop != "pause_turn"
    )
    if (stop == "tool_use" || stop == "end_turn" || stop == "stop_sequence" || stop == "refusal") { validateReplyToolStop(reply, stop, "tool_use", ["end_turn", "stop_sequence", "refusal"]) }
    match (stop) {
        case "end_turn" | "stop_sequence" | "tool_use" => LlmWireResponseState.Terminal(LlmWireTerminal.Completed(reply))
        case "refusal" => LlmWireResponseState.Terminal(LlmWireTerminal.Completed(reply))
        case "max_tokens" | "model_context_window_exceeded" | "pause_turn" => LlmWireResponseState.Terminal(LlmWireTerminal.Completed(reply))
        case _ => throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.messages_stop_reason_unsupported", "unknown Messages stop reason: " + stop, provider: codec.provider)
    }
}

func decodeMessagesCitations(codec: LlmWireCodec, block: JsonNode, blockIndex: Int64): Array<LlmWireCitation> {
    let output = ArrayList<LlmWireCitation>()
    match (wireOptionalArray(block, "citations", provider: codec.provider)) {
        case None => ()
        case Some(items) => for (raw in items) {
            let value = wireObject(raw, "Messages citation", provider: codec.provider)
            output.add(decodeMessagesCitation(codec, value, blockIndex, "message.content"))
        }
    }
    output.toArray()
}

func decodeMessagesCitation(codec: LlmWireCodec, value: JsonNode, blockIndex: Int64, eventType: String): LlmWireCitation {
    let kind = wireRequiredString(value, "type", provider: codec.provider)
    let citedText = wireRequiredString(value, "cited_text", provider: codec.provider)
    match (kind) {
        case "char_location" => LlmWireCitation(
            LlmWireCitationKind.CharacterRange, citedText: citedText,
            documentIndex: Some(wireRequiredInt(value, "document_index", provider: codec.provider)),
            documentTitle: wireRequiredString(value, "document_title", provider: codec.provider),
            startIndex: Some(wireRequiredInt(value, "start_char_index", provider: codec.provider)),
            endIndex: Some(wireRequiredInt(value, "end_char_index", provider: codec.provider)),
            fileId: match (wireOptionalString(value, "file_id", provider: codec.provider)) { case Some(found) => found; case None => "" }
        )
        case "page_location" => LlmWireCitation(
            LlmWireCitationKind.PageRange, citedText: citedText,
            documentIndex: Some(wireRequiredInt(value, "document_index", provider: codec.provider)),
            documentTitle: wireRequiredString(value, "document_title", provider: codec.provider),
            startPage: Some(wireRequiredInt(value, "start_page_number", provider: codec.provider)),
            endPage: Some(wireRequiredInt(value, "end_page_number", provider: codec.provider)),
            fileId: match (wireOptionalString(value, "file_id", provider: codec.provider)) { case Some(found) => found; case None => "" }
        )
        case "content_block_location" => LlmWireCitation(
            LlmWireCitationKind.ContentBlockRange, citedText: citedText,
            documentIndex: Some(wireRequiredInt(value, "document_index", provider: codec.provider)),
            documentTitle: wireRequiredString(value, "document_title", provider: codec.provider),
            startBlock: Some(wireRequiredInt(value, "start_block_index", provider: codec.provider)),
            endBlock: Some(wireRequiredInt(value, "end_block_index", provider: codec.provider)),
            fileId: match (wireOptionalString(value, "file_id", provider: codec.provider)) { case Some(found) => found; case None => "" }
        )
        case "web_search_result_location" => LlmWireCitation(
            LlmWireCitationKind.WebSearchResult, citedText: citedText,
            url: wireRequiredString(value, "url", provider: codec.provider),
            title: wireRequiredString(value, "title", provider: codec.provider)
        )
        case "search_result_location" => LlmWireCitation(
            LlmWireCitationKind.SearchResult, citedText: citedText,
            documentIndex: wireOptionalInt(value, "search_result_index", provider: codec.provider),
            documentTitle: match (wireOptionalString(value, "source", provider: codec.provider)) { case Some(found) => found; case None => "" },
            startBlock: wireOptionalInt(value, "start_block_index", provider: codec.provider),
            endBlock: wireOptionalInt(value, "end_block_index", provider: codec.provider)
        )
        case _ => unsupportedSemantic(codec, kind, value, "llm.messages_citation_unsupported", blockIndex: blockIndex, eventType: eventType)
    }
}

func decodeMessagesStopDetails(codec: LlmWireCodec, value: JsonNode, stopReason: String, eventType: String): ?LlmWireRefusalBlock {
    match (value.field("stop_details")) {
        case Some(details) =>
            if (details.wireKind == WireJsonKind.Null) {
                if (stopReason == "refusal") { invalidWire("llm.messages_refusal_details_missing", "Messages refusal is missing stop_details", provider: codec.provider) }
                None
            } else {
                let object = wireObject(details, "Messages stop_details", provider: codec.provider)
                let kind = wireRequiredString(object, "type", provider: codec.provider)
                if (stopReason != "refusal" || kind != "refusal") {
                    unsupportedSemantic(codec, kind, object, "llm.messages_stop_details_unsupported", eventType: eventType)
                }
                Some(LlmWireRefusalBlock(
                    "", category: wireOptionalString(object, "category", provider: codec.provider),
                    explanation: wireOptionalString(object, "explanation", provider: codec.provider)
                ))
            }
        case None => if (stopReason == "refusal") {
            invalidWire("llm.messages_refusal_details_missing", "Messages refusal is missing stop_details", provider: codec.provider)
        } else { None }
    }
}

func rejectMessagesUsageFieldPlacement(codec: LlmWireCodec, root: JsonNode): Unit {
    match (root.field("service_tier")) {
        case Some(value) => unsupportedSemantic(codec, "service_tier", value, "llm.messages_usage_field_unsupported")
        case None => ()
    }
}

func decodeMessagesUsage(codec: LlmWireCodec, root: JsonNode): LlmWireUsage {
    rejectMessagesUsageFieldPlacement(codec, root)
    match (wireOptionalObject(root, "usage", provider: codec.provider)) {
        case None => LlmWireUsage()
        case Some(usage) =>
            let serverTools = match (wireOptionalObject(usage, "server_tool_use", provider: codec.provider)) { case Some(value) => value; case None => wireJsonObject([]) }
            LlmWireUsage(
                inputTokens: wireOptionalUsageInt(usage, "input_tokens", codec.provider), outputTokens: wireOptionalUsageInt(usage, "output_tokens", codec.provider),
                cacheReadTokens: wireOptionalUsageInt(usage, "cache_read_input_tokens", codec.provider), cacheWriteTokens: wireOptionalUsageInt(usage, "cache_creation_input_tokens", codec.provider),
                webSearchRequests: wireOptionalUsageInt(serverTools, "web_search_requests", codec.provider), webFetchRequests: wireOptionalUsageInt(serverTools, "web_fetch_requests", codec.provider),
                serviceTier: wireOptionalString(usage, "service_tier", provider: codec.provider),
                source: LlmWireUsageSource.ProviderReported(codec.provider, codec.dialect.compatibilityId)
            )
    }
}
