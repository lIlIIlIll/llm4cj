package llm4cj

import std.collection.*
import oros.json.*

class StreamCall {
    let choiceIndex: Int64
    let toolCallIndex: Int64
    var callId = ""
    var name = ""
    var nativeType = ""
    var started = false
    let arguments = StringBuilder()
    init(choiceIndex: Int64, toolCallIndex: Int64) { this.choiceIndex = choiceIndex; this.toolCallIndex = toolCallIndex }
}

class ChatStreamChoice {
    let index: Int64
    let text = StringBuilder()
    let reasoning = StringBuilder()
    let refusal = StringBuilder()
    let textLogprobs = ArrayList<LlmWireTokenLogprob>()
    let refusalLogprobs = ArrayList<LlmWireTokenLogprob>()
    var finishReason: ?String = None
    var textBlockAccounted = false
    var reasoningBlockAccounted = false
    var refusalBlockAccounted = false
    let audio = ChatAudioState()
    init(index: Int64) { this.index = index }
}

class ChatStreamDecoder <: StreamLifecycle & WireProtocolStreamDecoder {
    private let codec: LlmWireCodec
    private let budget: StreamBudget
    private let responseContext: ?LlmWireResponseContext
    private var responseId = ""
    private var model = ""
    private var started = false
    private var resourceFailureObserved = false
    private let choices = ArrayList<ChatStreamChoice>()
    private let calls = ArrayList<StreamCall>()
    private var usage = LlmWireUsage()
    init(codec: LlmWireCodec, limits: LlmWireStreamLimits, responseContext!: ?LlmWireResponseContext = None) {
        this.codec = codec; this.budget = StreamBudget(limits); this.responseContext = responseContext
    }

    public func push(event: SseEvent): LlmWireStreamUpdate { guardedPush(codec, { => budget.inputEvent(); pushActive(event) }) }
    private func pushActive(event: SseEvent): LlmWireStreamUpdate {
        if (!beforePush(event) || event.data == "") { return LlmWireStreamUpdate() }
        if (event.data == "[DONE]") {
            let value = chatTerminal()
            terminal = Some(value)
            return LlmWireStreamUpdate(events: [LlmWireEvent.UsageUpdated(usage), LlmWireEvent.TerminalObserved(value)], terminal: Some(value))
        }
        let root = wireObject(parseWireJson(event.data), "Chat stream event", provider: codec.provider)
        match (root.field("error")) { case Some(raw) => return providerErrorUpdate(codec, raw, { value => terminal = Some(value) }, usage: observedUsage()); case None => () }
        match (wireOptionalString(root, "id", provider: codec.provider)) {
            case Some(value) => if (responseId != "" && responseId != value) { invalidWire("llm.chat_id_mismatch", "Chat response ID changed during streaming", provider: codec.provider) } else if (responseId == "") { budget.retain(value); responseId = value }
            case None => ()
        }
        match (wireOptionalString(root, "model", provider: codec.provider)) {
            case Some(value) => if (model != "" && model != value) { invalidWire("llm.chat_model_mismatch", "Chat model changed during streaming", provider: codec.provider) } else if (model == "") { budget.retain(value); model = value }
            case None => ()
        }
        let events = ArrayList<LlmWireEvent>()
        if (!started) { started = true; events.add(LlmWireEvent.StreamStarted(responseId, model)) }
        match (wireOptionalObject(root, "usage", provider: codec.provider)) {
            case Some(_) => usage = mergeWireUsage(usage, decodeChatUsage(codec, root), codec.dialect.contract.usageMergeStyle); events.add(LlmWireEvent.UsageUpdated(usage))
            case None => ()
        }
        let wireChoices = match (wireOptionalArray(root, "choices", provider: codec.provider)) { case Some(value) => value; case None => invalidWire("llm.field_missing", "Chat stream event is missing choices", provider: codec.provider) }
        if (resourceFailureObserved) {
            if (!wireChoices.isEmpty()) { invalidWire("llm.chat_event_after_choice_finished", "Chat content appeared after finish_reason", provider: codec.provider) }
            return LlmWireStreamUpdate(events: events.toArray())
        }
        for (raw in wireChoices) {
            let (choiceIndex, reason) = decodeChatChoiceHeader(codec, raw)
            let state = chatChoice(choices, choiceIndex)
            if (state.finishReason.isSome() && audioExpiryTail(raw, state.audio)) { continue }
            if (state.finishReason.isSome()) { invalidWire("llm.chat_event_after_choice_finished", "Chat content appeared after finish_reason", provider: codec.provider) }
            if (reason == "insufficient_system_resource") {
                state.finishReason = Some("insufficient_system_resource")
                resourceFailureObserved = true
                events.add(LlmWireEvent.ChoiceCompleted(choiceIndex, "insufficient_system_resource"))
            }
        }
        if (resourceFailureObserved) { return LlmWireStreamUpdate(events: events.toArray()) }
        for (raw in wireChoices) {
            let choice = wireObject(raw, "Chat stream choice", provider: codec.provider)
            let choiceIndex = wireRequiredInt(choice, "index", provider: codec.provider)
            let state = chatChoice(choices, choiceIndex)
            if (state.finishReason.isSome() && audioExpiryTail(choice, state.audio)) {
                state.audio.push(codec, choice["delta"]["audio"], responseContext, budget, events, LlmWireEventIdentity(choiceIndex: Some(choiceIndex)))
                continue
            }
            if (state.finishReason.isSome()) { invalidWire("llm.chat_event_after_choice_finished", "Chat content appeared after finish_reason", provider: codec.provider) }
            match (wireOptionalObject(choice, "logprobs", provider: codec.provider)) {
                case Some(value) =>
                    budget.retain(value.stringify())
                    for (entry in decodeTokenLogprobs(codec, value, "content", 0, "chat.choice.logprobs")) { state.textLogprobs.add(entry) }
                    for (entry in decodeTokenLogprobs(codec, value, "refusal", 0, "chat.choice.logprobs")) { state.refusalLogprobs.add(entry) }
                case None => ()
            }
            match (wireOptionalObject(choice, "delta", provider: codec.provider)) {
                case Some(delta) =>
                    rejectUnsupportedChatSemantic(codec, delta, "chat.delta", allowAudio: true)
                    match (wireOptionalString(delta, "content", provider: codec.provider)) { case Some(value) => if (value != "" && !state.textBlockAccounted) { budget.block(); state.textBlockAccounted = true }; budget.semantic(value, "text"); state.text.append(value); events.add(LlmWireEvent.TextDelta(value, LlmWireEventIdentity(choiceIndex: Some(choiceIndex)))); case None => () }
                    match (wireOptionalString(delta, "reasoning_content", provider: codec.provider)) { case Some(value) => if (value != "" && !state.reasoningBlockAccounted) { budget.block(); state.reasoningBlockAccounted = true }; budget.semantic(value, "reasoning"); state.reasoning.append(value); events.add(LlmWireEvent.ReasoningDelta(value, LlmWireEventIdentity(choiceIndex: Some(choiceIndex)))); case None => () }
                    match (wireOptionalString(delta, "refusal", provider: codec.provider)) { case Some(value) => if (value != "" && !state.refusalBlockAccounted) { budget.block(); state.refusalBlockAccounted = true }; budget.semantic(value, "text"); state.refusal.append(value); events.add(LlmWireEvent.RefusalDelta(value, LlmWireEventIdentity(choiceIndex: Some(choiceIndex)))); case None => () }
                    match (wireOptionalObject(delta, "audio", provider: codec.provider)) {
                        case Some(value) => state.audio.push(codec, value, responseContext, budget, events, LlmWireEventIdentity(choiceIndex: Some(choiceIndex)))
                        case None => ()
                    }
                    match (wireOptionalArray(delta, "tool_calls", provider: codec.provider)) {
                        case Some(values) => for (entry in values) {
                            let before = calls.size
                            decodeChatCallDelta(codec, choiceIndex, wireObject(entry, "Chat tool call delta", provider: codec.provider), calls, events, budget)
                            if (calls.size > before) { budget.block(); budget.toolCall() }
                        }
                        case None => ()
                    }
                case None => ()
            }
            match (wireOptionalString(choice, "finish_reason", provider: codec.provider)) {
                case Some(reason) =>
                    validateChatFinishReason(reason)
                    state.finishReason = Some(reason)
                    events.add(LlmWireEvent.ChoiceCompleted(choiceIndex, reason))
                case None => ()
            }
        }
        LlmWireStreamUpdate(events: events.toArray())
    }

    private func chatTerminal(): LlmWireTerminal {
        if (resourceFailureObserved) {
            return LlmWireTerminal.ProviderFailed(LlmWireFailure(LlmWireFailureKind.InsufficientSystemResource, "provider reported insufficient system resources", provider: codec.provider, retryable: true, usage: observedUsage()))
        }
        if (choices.isEmpty()) { invalidWire("llm.chat_choice_terminal_missing", "Chat stream ended without any choices", provider: codec.provider) }
        let outputChoices = ArrayList<LlmWireChoice>()
        for (choice in choices) {
            let reason = match (choice.finishReason) { case Some(value) => value; case None => invalidWire("llm.chat_choice_terminal_missing", "Chat stream ended before every choice reported finish_reason", provider: codec.provider) }
            outputChoices.add(materializeChatChoice(choice, reason))
        }
        LlmWireTerminal.Completed(LlmWireReply(
            responseId: responseId, model: model, usage: usage,
            rawStopReason: if (outputChoices.size == 1) { outputChoices[0].rawStopReason } else { "multiple" },
            choices: outputChoices.toArray()
        ))
    }

    private func materializeChatChoice(choice: ChatStreamChoice, reason: String): LlmWireChoice {
        let blocks = ArrayList<LlmWireOutputBlock>()
        let content = choice.text.toString()
        requireChatLogprobContent(codec, content, choice.textLogprobs.toArray())
        if (content != "") { blocks.add(LlmWireOutputBlock.Text(LlmWireTextBlock(content, logprobs: choice.textLogprobs.toArray()))) }
        let thought = choice.reasoning.toString(); if (thought != "") {
            if (chatHasReplayReasoning(codec)) { blocks.add(LlmWireOutputBlock.NativeReplay(chatReasoningReplay(codec, thought, if (model == "") { None } else { Some(model) }, blocks.size))) }
            else { blocks.add(LlmWireOutputBlock.Reasoning(LlmWireReasoningBlock(thought))) }
        }
        let denied = choice.refusal.toString()
        requireChatLogprobContent(codec, denied, choice.refusalLogprobs.toArray())
        if (denied != "") { blocks.add(LlmWireOutputBlock.Refusal(LlmWireRefusalBlock(denied, logprobs: choice.refusalLogprobs.toArray()))) }
        let callCount = countChatCalls(calls, choice.index)
        for (toolCallIndex in 0..callCount) {
            let call = match (findExistingChatCall(calls, choice.index, toolCallIndex)) { case Some(value) => value; case None => invalidWire("llm.chat_tool_call_index_gap", "Chat tool call indexes must be contiguous", provider: codec.provider) }
            if (call.nativeType == "") { invalidWire("llm.chat_tool_call_type_missing", "Chat tool call never declared its type", provider: codec.provider) }
            if (reason != "length" && reason != "content_filter" && (call.callId == "" || call.name == "")) { invalidWire("llm.chat_tool_call_incomplete", "completed Chat tool call is missing id or name", provider: codec.provider) }
            let raw = call.arguments.toString()
            let arguments = classifyToolArguments(raw)
            blocks.add(LlmWireOutputBlock.ToolCall(LlmWireToolCallBlock(call.callId, call.name, arguments)))
        }
        if (choice.audio.observed) { blocks.add(LlmWireOutputBlock.Audio(choice.audio.materialize(codec, responseContext, reason == "stop" && denied == "", blocks.size))) }
        let reply = assembleCanonicalReply(
            responseId, model, blocks.toArray(), LlmWireUsage(), reason,
            requireExecutableToolCalls: reason != "length" && reason != "content_filter"
        )
        if (reason == "stop" || reason == "tool_calls") { validateReplyToolStop(reply, reason, "tool_calls", ["stop"]) }
        LlmWireChoice(choice.index, reply.blocks, inferChoiceOutcome(reason, reply.blocks), rawStopReason: reason)
    }

    private func validateChatFinishReason(reason: String): Unit {
        match (reason) {
            case "stop" | "tool_calls" | "length" | "content_filter" | "insufficient_system_resource" => ()
            case "function_call" => throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.chat_legacy_function_call_unsupported", "legacy Chat function_call streams are not supported", provider: codec.provider)
            case _ => throw withObservedUsage(LlmWireError(LlmWireErrorKind.Unsupported, "llm.chat_finish_reason_unsupported", "unknown Chat finish reason: " + reason, provider: codec.provider), observedUsage())
        }
    }

    public func finishTransport(): LlmWireTerminal {
        finish(codec)
    }

    public override func observedUsage(): ?LlmWireUsage { observedWireUsage(usage) }
    public func cancel(): LlmWireTerminal { cancelStream(codec) }
}

func chatChoice(values: ArrayList<ChatStreamChoice>, index: Int64): ChatStreamChoice {
    if (index < 0) { invalidWire("llm.chat_choice_index_invalid", "Chat choice index must be non-negative") }
    for (value in values where value.index == index) { return value }
    if (index != values.size) { invalidWire("llm.chat_choice_index_invalid", "Chat choice indexes must be contiguous") }
    let created = ChatStreamChoice(index); values.add(created); created
}

func countChatCalls(values: ArrayList<StreamCall>, choiceIndex: Int64): Int64 {
    var count: Int64 = 0
    for (value in values where value.choiceIndex == choiceIndex) { count++ }
    count
}

func decodeChatCallDelta(codec: LlmWireCodec, choiceIndex: Int64, item: JsonNode, calls: ArrayList<StreamCall>, events: ArrayList<LlmWireEvent>, budget: StreamBudget): Unit {
    let index = match (wireOptionalInt(item, "index", provider: codec.provider)) { case Some(value) => value; case None => invalidWire("llm.field_missing", "Chat tool call delta is missing index", provider: codec.provider) }
    if (index < 0) { invalidWire("llm.chat_tool_call_index_invalid", "Chat tool call index must be non-negative", provider: codec.provider) }
    let call = findChatCall(calls, choiceIndex, index)
    match (wireOptionalString(item, "type", provider: codec.provider)) {
        case Some(value) =>
            if (value != "function") { unsupportedSemantic(codec, value, item, "llm.chat_tool_type_unsupported", blockIndex: index, eventType: "chat.delta.tool_calls") }
            if (call.nativeType == "") { budget.retain(value); call.nativeType = value }
        case None => ()
    }
    let id = optionalStringOrEmpty(item, "id", codec.provider)
    if (id != "") {
        if (call.callId != "" && call.callId != id) { invalidWire("llm.chat_tool_call_id_mismatch", "Chat tool call ID changed during streaming", provider: codec.provider) }
        if (call.callId == "") { budget.retain(id); call.callId = id }
    }
    match (wireOptionalObject(item, "function", provider: codec.provider)) {
        case Some(function) =>
            let name = optionalStringOrEmpty(function, "name", codec.provider)
            if (name != "") {
                if (call.name != "" && call.name != name) { invalidWire("llm.chat_tool_call_name_mismatch", "Chat tool call name changed during streaming", provider: codec.provider) }
                if (call.name == "") { budget.retain(name); call.name = name }
            }
            let fragment = optionalStringOrEmpty(function, "arguments", codec.provider)
            if (fragment != "") {
                budget.semantic(fragment, "tool")
                call.arguments.append(fragment)
                if (call.started) { events.add(LlmWireEvent.ToolArgumentsDelta(fragment, chatToolIdentity(call))) }
            }
        case None => ()
    }
    maybeStartChatCall(call, events)
}

func maybeStartChatCall(call: StreamCall, events: ArrayList<LlmWireEvent>): Unit {
    if (call.started || call.nativeType != "function" || call.callId == "" || call.name == "") { return }
    call.started = true
    events.add(LlmWireEvent.ToolCallStarted(chatToolIdentity(call)))
    let pending = call.arguments.toString()
    if (pending != "") { events.add(LlmWireEvent.ToolArgumentsDelta(pending, chatToolIdentity(call))) }
}

func chatToolIdentity(call: StreamCall): LlmWireToolIdentity {
    LlmWireToolIdentity(
        LlmWireEventIdentity(choiceIndex: Some(call.choiceIndex), toolCallIndex: Some(call.toolCallIndex)),
        call.callId, call.name
    )
}

func findChatCall(values: ArrayList<StreamCall>, choiceIndex: Int64, toolCallIndex: Int64): StreamCall {
    match (findExistingChatCall(values, choiceIndex, toolCallIndex)) { case Some(value) => return value; case None => () }
    let created = StreamCall(choiceIndex, toolCallIndex); values.add(created); created
}

func findExistingChatCall(values: ArrayList<StreamCall>, choiceIndex: Int64, toolCallIndex: Int64): ?StreamCall {
    for (value in values where value.choiceIndex == choiceIndex && value.toolCallIndex == toolCallIndex) { return Some(value) }
    None
}
