package llm4cj

import std.collection.*
import oros.json.*

func decodeChatResponse(codec: LlmWireCodec, root: JsonNode, responseContext!: ?LlmWireResponseContext = None): LlmWireResponseState {
    match (wireOptionalObject(root, "error", provider: codec.provider)) { case Some(error) => return LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(providerFailure(codec, error, usage: observedWireUsage(decodeChatUsage(codec, root))))); case None => () }
    validateOptionalIdentity(codec, root, "object", "chat.completion")
    let choices = match (wireOptionalArray(root, "choices", provider: codec.provider)) { case Some(value) => value; case None => invalidWire("llm.field_missing", "Chat response is missing choices", provider: codec.provider) }
    let usage = decodeChatUsage(codec, root)
    let decodedChoices = ArrayList<LlmWireChoice>()
    var audioBytes: Int64 = 0
    try {
        var position = 0
        var resourceFailureObserved = false
        for (choiceNode in choices) {
            let (index, reason) = decodeChatChoiceHeader(codec, choiceNode, requireFinishReason: true)
            if (index != position) { invalidWire("llm.chat_choice_index_invalid", "Chat choices must use contiguous indexes in array order", provider: codec.provider) }
            if (reason == "insufficient_system_resource") { resourceFailureObserved = true }
            position++
        }
        if (resourceFailureObserved) {
            return LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(LlmWireFailure(
                LlmWireFailureKind.InsufficientSystemResource, "provider reported insufficient system resources", provider: codec.provider, retryable: true, usage: observedWireUsage(usage)
            )))
        }
        for (choiceNode in choices) {
            let choice = wireObject(choiceNode, "Chat choice", provider: codec.provider)
            let index = wireRequiredInt(choice, "index", provider: codec.provider)
            let decoded = decodeChatChoice(codec, root, choice, index, responseContext: responseContext, remainingAudioBytes: AUDIO_MAX_BYTES - audioBytes)
            for (block in decoded.blocks) { match (block) { case LlmWireOutputBlock.Audio(value) => audioBytes += value.audioBytes().size; case _ => () } }
            decodedChoices.add(decoded)
        }
    } catch (error: LlmWireError) {
        throw withObservedUsage(error, observedWireUsage(usage))
    }
    if (decodedChoices.isEmpty()) { invalidWire("llm.chat_choices_empty", "Chat response choices must not be empty", provider: codec.provider, usage: observedWireUsage(usage)) }
    let reply = LlmWireReply(
        responseId: optionalStringOrEmpty(root, "id", codec.provider), model: optionalStringOrEmpty(root, "model", codec.provider),
        usage: usage, rawStopReason: if (decodedChoices.size == 1) { decodedChoices[0].rawStopReason } else { "multiple" },
        choices: decodedChoices.toArray()
    )
    LlmWireResponseState.Terminal(LlmWireTerminal.Completed(reply))
}

func decodeChatChoiceHeader(codec: LlmWireCodec, raw: JsonNode, requireFinishReason!: Bool = false): (Int64, String) {
    let choice = wireObject(raw, "Chat choice", provider: codec.provider)
    let index = wireRequiredInt(choice, "index", provider: codec.provider)
    let reason = if (requireFinishReason) { wireRequiredString(choice, "finish_reason", provider: codec.provider) }
        else { optionalStringOrEmpty(choice, "finish_reason", codec.provider) }
    (index, reason)
}

func decodeChatChoice(codec: LlmWireCodec, root: JsonNode, choice: JsonNode, index: Int64, responseContext!: ?LlmWireResponseContext = None, remainingAudioBytes!: Int64 = AUDIO_MAX_BYTES): LlmWireChoice {
    let stop = wireRequiredString(choice, "finish_reason", provider: codec.provider)
    let message = match (wireOptionalObject(choice, "message", provider: codec.provider)) { case Some(value) => value; case None => invalidWire("llm.field_missing", "Chat choice is missing message", provider: codec.provider) }
    validateOptionalIdentity(codec, message, "role", "assistant")
    rejectUnsupportedChatSemantic(codec, message, "message", allowAudio: true)
    let blocks = ArrayList<LlmWireOutputBlock>()
    let choiceLogprobs = match (wireOptionalObject(choice, "logprobs", provider: codec.provider)) { case Some(value) => value; case None => wireJsonObject([]) }
    let contentLogprobs = decodeTokenLogprobs(codec, choiceLogprobs, "content", 0, "chat.choice.logprobs")
    let refusalLogprobs = decodeTokenLogprobs(codec, choiceLogprobs, "refusal", 0, "chat.choice.logprobs")
    let content = optionalStringOrEmpty(message, "content", codec.provider)
    let refusal = optionalStringOrEmpty(message, "refusal", codec.provider)
    requireChatLogprobContent(codec, content, contentLogprobs)
    requireChatLogprobContent(codec, refusal, refusalLogprobs)
    match (wireOptionalString(message, "content", provider: codec.provider)) {
        case Some(value) => if (value != "") { blocks.add(LlmWireOutputBlock.Text(LlmWireTextBlock(
            value, logprobs: contentLogprobs
        ))) }
        case None => ()
    }
    match (wireOptionalString(message, "reasoning_content", provider: codec.provider)) {
        case Some(value) => if (value != "") {
            if (chatHasReplayReasoning(codec)) { blocks.add(LlmWireOutputBlock.NativeReplay(chatReasoningReplay(codec, value, optionalStringOrNone(root, "model", codec.provider), blocks.size))) }
            else { blocks.add(LlmWireOutputBlock.Reasoning(LlmWireReasoningBlock(value))) }
        }
        case None => ()
    }
    match (wireOptionalString(message, "refusal", provider: codec.provider)) {
        case Some(value) => if (value != "") { blocks.add(LlmWireOutputBlock.Refusal(LlmWireRefusalBlock(
            value, logprobs: refusalLogprobs
        ))) }
        case None => ()
    }
    match (wireOptionalArray(message, "tool_calls", provider: codec.provider)) {
        case Some(calls) => for (raw in calls) {
            let call = wireObject(raw, "Chat tool call", provider: codec.provider)
            let incomplete = stop == "length" || stop == "content_filter"
            let callType = match (wireOptionalString(call, "type", provider: codec.provider)) {
                case Some(value) => value
                case None => invalidWire("llm.chat_tool_call_type_missing", "Chat tool call never declared its type", provider: codec.provider)
            }
            if (callType != "function") { unsupportedSemantic(codec, callType, call, "llm.chat_tool_type_unsupported", eventType: "message.tool_calls") }
            let function = match (wireOptionalObject(call, "function", provider: codec.provider)) {
                case Some(value) => value
                case None => if (incomplete) { wireJsonObject([]) } else { invalidWire("llm.field_missing", "Chat tool call is missing function", provider: codec.provider) }
            }
            blocks.add(LlmWireOutputBlock.ToolCall(LlmWireToolCallBlock(
                if (incomplete) { optionalStringOrEmpty(call, "id", codec.provider) } else { wireRequiredString(call, "id", provider: codec.provider) },
                if (incomplete) { optionalStringOrEmpty(function, "name", codec.provider) } else { wireRequiredString(function, "name", provider: codec.provider) },
                classifyToolArguments(if (incomplete) { optionalStringOrEmpty(function, "arguments", codec.provider) } else { wireRequiredString(function, "arguments", provider: codec.provider) })
            )))
        }
        case None => ()
    }
    match (wireOptionalObject(message, "audio", provider: codec.provider)) {
        case Some(value) => blocks.add(LlmWireOutputBlock.Audio(decodeFixedChatAudio(codec, value, responseContext, stop == "stop" && refusal == "", remainingAudioBytes, blocks.size)))
        case None => ()
    }
    let reply = assembleCanonicalReply(
        optionalStringOrEmpty(root, "id", codec.provider), optionalStringOrEmpty(root, "model", codec.provider),
        blocks.toArray(), decodeChatUsage(codec, root), stop,
        requireExecutableToolCalls: stop != "length" && stop != "content_filter"
    )
    if (stop == "stop" || stop == "tool_calls") { validateReplyToolStop(reply, stop, "tool_calls", ["stop"]) }
    match (stop) {
        case "stop" | "tool_calls" => LlmWireChoice(index, reply.blocks, inferChoiceOutcome(stop, reply.blocks), rawStopReason: stop)
        case "function_call" => throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.chat_legacy_function_call_unsupported", "legacy Chat function_call responses are not supported", provider: codec.provider)
        case "length" => LlmWireChoice(index, reply.blocks, LlmWireChoiceOutcome.Incomplete(LlmWireIncompleteReason.Length), rawStopReason: stop)
        case "content_filter" => LlmWireChoice(index, reply.blocks, LlmWireChoiceOutcome.Incomplete(LlmWireIncompleteReason.ContentFilter), rawStopReason: stop)
        case _ => throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.chat_finish_reason_unsupported", "unknown Chat finish reason: " + stop, provider: codec.provider)
    }
}

func rejectUnsupportedChatSemantic(codec: LlmWireCodec, value: JsonNode, eventType: String, allowAudio!: Bool = false): Unit {
    for (field in ["function_call", "audio"]) {
        if (field == "audio" && allowAudio) { continue }
        match (value.field(field)) {
            case Some(payload) => if (payload.wireKind != WireJsonKind.Null) {
                unsupportedSemantic(codec, field, payload, "llm.chat_semantic_unsupported", eventType: eventType)
            }
            case None => ()
        }
    }
    match (wireOptionalArray(value, "annotations", provider: codec.provider)) {
        case Some(items) => if (!items.isEmpty()) { unsupportedSemantic(codec, "annotations", value["annotations"], "llm.chat_semantic_unsupported", eventType: eventType) }
        case None => ()
    }
}

func requireChatLogprobContent(codec: LlmWireCodec, content: String, logprobs: Array<LlmWireTokenLogprob>): Unit {
    if (content == "" && !logprobs.isEmpty()) {
        invalidWire("llm.chat_logprobs_without_content", "Chat token logprobs require corresponding text or refusal content", provider: codec.provider)
    }
}

func chatReasoningReplay(codec: LlmWireCodec, text: String, modelConstraint: ?String, blockOrder: Int64): LlmWireNativeReplayBlock {
    nativeReplayFromPayload(
        LlmWireProtocol.ChatCompletions, codec.dialect.compatibilityId, "reasoning_content",
        wireJsonObject([WireJsonField("type", wireJsonString("reasoning_content")), WireJsonField("reasoning_content", wireJsonString(text))]),
        modelConstraint: modelConstraint, blockOrder: blockOrder, displayReasoning: Some(text)
    )
}

func decodeChatUsage(codec: LlmWireCodec, root: JsonNode): LlmWireUsage {
    match (wireOptionalObject(root, "usage", provider: codec.provider)) {
        case None => LlmWireUsage()
        case Some(usage) =>
            let inputDetails = match (wireOptionalObject(usage, "prompt_tokens_details", provider: codec.provider)) { case Some(value) => value; case None => wireJsonObject([]) }
            let outputDetails = match (wireOptionalObject(usage, "completion_tokens_details", provider: codec.provider)) { case Some(value) => value; case None => wireJsonObject([]) }
            LlmWireUsage(
                inputTokens: wireOptionalUsageInt(usage, "prompt_tokens", codec.provider), outputTokens: wireOptionalUsageInt(usage, "completion_tokens", codec.provider),
                audioInputTokens: wireOptionalUsageInt(inputDetails, "audio_tokens", codec.provider), audioOutputTokens: wireOptionalUsageInt(outputDetails, "audio_tokens", codec.provider),
                reasoningTokens: wireOptionalUsageInt(outputDetails, "reasoning_tokens", codec.provider), cacheReadTokens: wireOptionalUsageInt(inputDetails, "cached_tokens", codec.provider),
                cacheWriteTokens: wireOptionalUsageInt(inputDetails, "cache_write_tokens", codec.provider), totalTokens: wireOptionalUsageInt(usage, "total_tokens", codec.provider),
                serviceTier: wireOptionalString(root, "service_tier", provider: codec.provider),
                source: LlmWireUsageSource.ProviderReported(codec.provider, codec.dialect.compatibilityId)
            )
    }
}
