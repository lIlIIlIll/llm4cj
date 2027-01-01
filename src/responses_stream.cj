package llm4cj

import std.collection.*
import oros.json.*

class ResponseStreamCall {
    let outputIndex: Int64
    let itemId: String
    let callId: String
    let kind: LlmWireToolKind
    var name: String
    let arguments = StringBuilder()
    var completed = false
    init(outputIndex: Int64, itemId: String, callId: String, name: String, kind!: LlmWireToolKind = LlmWireToolKind.Function) { this.outputIndex = outputIndex; this.itemId = itemId; this.callId = callId; this.name = name; this.kind = kind }
    prop inputField: String { get() { if (kind == LlmWireToolKind.Custom) { "input" } else { "arguments" } } }
}

class ResponseStreamPart {
    let index: Int64
    let nativeType: String
    let summary: Bool
    let text = StringBuilder()
    var valueCompleted = false
    var completed = false
    init(index: Int64, nativeType: String, summary!: Bool = false) { this.index = index; this.nativeType = nativeType; this.summary = summary }
}

class ResponseStreamItem {
    let outputIndex: Int64
    let itemId: String
    let nativeType: String
    var phase: LlmWireOutputPhase
    let parts = ArrayList<ResponseStreamPart>()
    var completed = false
    var encryptedContent: ?String = None
    init(outputIndex: Int64, itemId: String, nativeType: String, phase: LlmWireOutputPhase) { this.outputIndex = outputIndex; this.itemId = itemId; this.nativeType = nativeType; this.phase = phase }
}

class ResponsesStreamDecoder <: StreamLifecycle & WireProtocolStreamDecoder {
    private let codec: LlmWireCodec
    private let calls = ArrayList<ResponseStreamCall>()
    private let items = ArrayList<ResponseStreamItem>()
    private let budget: StreamBudget
    private var started = false
    private var createdObserved = false
    private var inProgressObserved = false
    private var responseId = ""
    private var model = ""
    private var usage = LlmWireUsage()
    init(codec: LlmWireCodec, limits: LlmWireStreamLimits) { this.codec = codec; this.budget = StreamBudget(limits) }

    public func push(event: SseEvent): LlmWireStreamUpdate { guardedPush(codec, { =>
        budget.inputEvent()
        if (!beforePush(event) || event.data == "") { return LlmWireStreamUpdate() }
        pushActive(wireObject(parseWireJson(event.data), "Responses stream event", provider: codec.provider))
    }) }
    func pushJson(root: JsonNode): LlmWireStreamUpdate { guardedPush(codec, { => budget.inputEvent(); pushActive(root) }) }
    private func pushActive(root: JsonNode): LlmWireStreamUpdate {
        let kind = wireRequiredString(root, "type", provider: codec.provider)
        if (!started && kind != "response.created" && kind != "response.in_progress" && kind != "response.completed" && kind != "response.incomplete" && kind != "response.failed" && kind != "error") {
            invalidWire("llm.responses_event_before_start", "Responses semantic event appeared before response start", provider: codec.provider)
        }
        match (kind) {
            case "response.created" | "response.in_progress" => startResponsesStream(root, kind)
            case "response.output_text.delta" =>
                let delta = wireRequiredString(root, "delta", provider: codec.provider); budget.semantic(delta, "text")
                appendResponsesPart(root, "output_text", delta, false)
                LlmWireStreamUpdate(events: [LlmWireEvent.TextDelta(delta, LlmWireEventIdentity(
                    outputIndex: Some(requiredIndex(root, "output_index", codec.provider)),
                    contentIndex: Some(requiredIndex(root, "content_index", codec.provider)),
                    itemId: wireRequiredString(root, "item_id", provider: codec.provider), phase: responseItemForEvent(codec, items, root).phase
                ))])
            case "response.reasoning_summary_text.delta" =>
                let delta = wireRequiredString(root, "delta", provider: codec.provider); budget.semantic(delta, "reasoning")
                appendResponsesPart(root, "summary_text", delta, true)
                LlmWireStreamUpdate(events: [LlmWireEvent.ReasoningDelta(delta, LlmWireEventIdentity(
                    outputIndex: Some(requiredIndex(root, "output_index", codec.provider)),
                    summaryIndex: Some(requiredIndex(root, "summary_index", codec.provider)),
                    itemId: wireRequiredString(root, "item_id", provider: codec.provider), phase: responseItemForEvent(codec, items, root).phase
                ))])
            case "response.reasoning_text.delta" =>
                let delta = wireRequiredString(root, "delta", provider: codec.provider); budget.semantic(delta, "reasoning")
                appendResponsesPart(root, "reasoning_text", delta, false)
                LlmWireStreamUpdate(events: [LlmWireEvent.ReasoningDelta(delta, LlmWireEventIdentity(
                    outputIndex: Some(requiredIndex(root, "output_index", codec.provider)),
                    contentIndex: Some(requiredIndex(root, "content_index", codec.provider)),
                    itemId: wireRequiredString(root, "item_id", provider: codec.provider), phase: responseItemForEvent(codec, items, root).phase
                ))])
            case "response.refusal.delta" =>
                let delta = wireRequiredString(root, "delta", provider: codec.provider); budget.semantic(delta, "text")
                appendResponsesPart(root, "refusal", delta, false)
                LlmWireStreamUpdate(events: [LlmWireEvent.RefusalDelta(delta, LlmWireEventIdentity(
                    outputIndex: Some(requiredIndex(root, "output_index", codec.provider)),
                    contentIndex: Some(requiredIndex(root, "content_index", codec.provider)),
                    itemId: wireRequiredString(root, "item_id", provider: codec.provider), phase: responseItemForEvent(codec, items, root).phase
                ))])
            case "response.content_part.added" => startResponsesPart(root, false)
            case "response.content_part.done" => completeResponsesPart(root, false)
            case "response.output_item.added" =>
                let item = wireObject(wireRequiredField(root, "item", provider: codec.provider), "Responses output item", provider: codec.provider)
                let itemType = wireRequiredString(item, "type", provider: codec.provider)
                if (itemType == "message") { validateOptionalIdentity(codec, item, "role", "assistant") }
                let outputIndex = requiredIndex(root, "output_index", codec.provider)
                rejectResponsesItemSemantic(codec, item, outputIndex)
                let itemId = wireRequiredString(item, "id", provider: codec.provider)
                if (outputIndex != items.size || findResponseItem(items, itemId).isSome() || findResponseItemAt(items, outputIndex).isSome()) { invalidWire("llm.responses_output_item_order_invalid", "Responses output item indexes must be contiguous and identities unique", provider: codec.provider) }
                budget.retain(itemId); budget.retain(itemType)
                items.add(ResponseStreamItem(outputIndex, itemId, itemType, decodeResponsesPhase(codec, item, outputIndex)))
                if (itemType == "function_call" || itemType == "custom_tool_call") {
                    budget.block(); budget.toolCall()
                    if (findResponseCall(calls, itemId).isSome()) { invalidWire("llm.responses_function_call_duplicate", "Responses function item was started twice", provider: codec.provider) }
                    let call = ResponseStreamCall(outputIndex, itemId, wireRequiredString(item, "call_id", provider: codec.provider), optionalStringOrEmpty(item, "name", codec.provider), kind: if (itemType == "custom_tool_call") { LlmWireToolKind.Custom } else { LlmWireToolKind.Function })
                    if (call.kind == LlmWireToolKind.Custom && (call.callId == "" || !validToolName(call.name))) { invalidWire("llm.tool_call_incomplete", "custom tool call requires an id and a valid name", provider: codec.provider) }
                    for (previous in calls where previous.callId == call.callId && call.callId != "") { invalidWire("llm.tool_call_id_duplicate", "Responses output repeats a tool call ID", provider: codec.provider) }
                    budget.retain(call.callId); budget.retain(call.name)
                    calls.add(call)
                    let identity = LlmWireToolIdentity(LlmWireEventIdentity(outputIndex: Some(outputIndex), itemId: itemId), call.callId, call.name, kind: call.kind)
                    let events = ArrayList<LlmWireEvent>(); events.add(LlmWireEvent.ToolCallStarted(identity))
                    if (call.kind == LlmWireToolKind.Custom) { match (wireOptionalString(item, "input", provider: codec.provider)) {
                        case Some(prefix) =>
                            budget.semantic(prefix, "tool"); call.arguments.append(prefix)
                            if (prefix != "") { events.add(LlmWireEvent.ToolArgumentsDelta(prefix, identity)) }
                        case None => ()
                    } }
                    LlmWireStreamUpdate(events: events.toArray())
                } else if (itemType == "message" || itemType == "reasoning") { LlmWireStreamUpdate() }
                else { unsupportedSemantic(codec, itemType, item, "llm.responses_stream_block_unsupported", blockIndex: indexOr(root, "output_index", -1, codec.provider), eventType: kind) }
            case "response.function_call_arguments.delta" | "response.custom_tool_call_input.delta" =>
                let call = responseCallForEvent(codec, calls, root)
                if (call.completed) { invalidWire("llm.responses_function_delta_after_done", "Responses function arguments arrived after done", provider: codec.provider) }
                let fragment = wireRequiredString(root, "delta", provider: codec.provider); budget.semantic(fragment, "tool"); call.arguments.append(fragment)
                LlmWireStreamUpdate(events: [LlmWireEvent.ToolArgumentsDelta(fragment, LlmWireToolIdentity(
                    LlmWireEventIdentity(outputIndex: Some(call.outputIndex), itemId: call.itemId), call.callId, call.name, kind: call.kind
                ))])
            case "response.function_call_arguments.done" | "response.custom_tool_call_input.done" => completeResponseCall(root)
            case "response.completed" | "response.incomplete" | "response.failed" =>
                let terminalResponse = wireObject(wireRequiredField(root, "response", provider: codec.provider), "Responses terminal response", provider: codec.provider)
                reconcileResponsesMetadata(terminalResponse)
                usage = mergeWireUsage(usage, decodeResponsesUsage(codec, terminalResponse), codec.dialect.contract.usageMergeStyle)
                let completedCustomInputs = ArrayList<Int64>()
                for (call in calls where call.kind == LlmWireToolKind.Custom && call.completed) { completedCustomInputs.add(call.outputIndex) }
                let state = decodeResponsesResponse(codec, terminalResponse, resolvedPhases: resolveResponsesTerminalPhases(codec, terminalResponse, items), completedCustomInputs: completedCustomInputs.toArray())
                match (state) {
                    case LlmWireResponseState.Terminal(decodedTerminal) =>
                        let value = terminalWithObservedUsage(decodedTerminal, observedUsage())
                        if (!responsesEventMatchesTerminal(kind, value)) {
                            invalidWire("llm.responses_terminal_mismatch", "Responses terminal event type does not match the response status", provider: codec.provider)
                        }
                        match (value) {
                            case LlmWireTerminal.Completed(reply) =>
                                if (!replyHasIncompleteChoice(reply)) {
                                    for (call in calls where !call.completed) { invalidWire("llm.responses_function_call_incomplete", "successful Responses terminal arrived before function arguments completed", provider: codec.provider) }
                                    for (item in items where !item.completed) { invalidWire("llm.responses_output_item_incomplete", "successful Responses terminal arrived before output_item.done", provider: codec.provider) }
                                }
                                reconcileResponsesTerminal(codec, terminalResponse, items, calls)
                            case LlmWireTerminal.ProviderFailed(_) =>
                                if (wireOptionalArray(terminalResponse, "output", provider: codec.provider).isSome()) { reconcileResponsesTerminal(codec, terminalResponse, items, calls) }
                            case LlmWireTerminal.Cancelled(_) => ()
                        }
                        if (items.isEmpty()) { match (value) {
                            case LlmWireTerminal.Completed(reply) => budget.terminalReply(reply)
                            case _ => ()
                        } }
                        terminal = Some(value)
                        let finalEvents = ArrayList<LlmWireEvent>()
                        match (value) { case LlmWireTerminal.Completed(reply) => finalEvents.add(LlmWireEvent.UsageUpdated(reply.usage)); case _ => () }
                        finalEvents.add(LlmWireEvent.TerminalObserved(value))
                        LlmWireStreamUpdate(events: finalEvents.toArray(), terminal: Some(value))
                    case _ => invalidWire("llm.responses_terminal_invalid", "terminal event contains a non-terminal response", provider: codec.provider)
                }
            case "error" =>
                let failure = providerFailure(codec, match (root.field("error")) { case Some(value) => value; case None => root }, usage: observedUsage())
                let contextual = match (wireOptionalInt(root, "status", provider: codec.provider)) {
                    case Some(status) =>
                        if (status < 100 || status > 599) { invalidWire("llm.http_status_invalid", "WebSocket error status must be between 100 and 599", provider: codec.provider) }
                        withHttpFailureContext(failure, status, None, "")
                    case None => failure
                }
                let value = LlmWireTerminal.ProviderFailed(contextual); terminal = Some(value)
                LlmWireStreamUpdate(events: [LlmWireEvent.ProviderFailure(contextual), LlmWireEvent.TerminalObserved(value)], terminal: Some(value))
            case "response.output_item.done" => completeResponsesItem(root)
            case "response.output_text.done" => completeResponsesText(root, "output_text", false)
            case "response.refusal.done" => completeResponsesText(root, "refusal", false)
            case "response.reasoning_summary_part.added" => startResponsesPart(root, true)
            case "response.reasoning_summary_part.done" => completeResponsesPart(root, true)
            case "response.reasoning_summary_text.done" => completeResponsesText(root, "summary_text", true)
            case "response.reasoning_text.done" => completeResponsesText(root, "reasoning_text", false)
            case _ => unsupportedSemantic(codec, kind, root, "llm.responses_stream_event_unsupported", eventType: kind)
        }
    }

    private func startResponsesStream(root: JsonNode, kind: String): LlmWireStreamUpdate {
        let response = wireObject(wireRequiredField(root, "response", provider: codec.provider), "Responses stream metadata", provider: codec.provider)
        reconcileResponsesMetadata(response)
        if (kind == "response.created") {
            if (createdObserved || inProgressObserved) { invalidWire("llm.responses_start_duplicate", "Responses response.created appeared more than once or after response.in_progress", provider: codec.provider) }
            createdObserved = true
        } else {
            if (inProgressObserved) { invalidWire("llm.responses_start_duplicate", "Responses response.in_progress appeared more than once", provider: codec.provider) }
            inProgressObserved = true
        }
        let events = ArrayList<LlmWireEvent>()
        if (!started) { started = true; events.add(LlmWireEvent.StreamStarted(responseId, model)) }
        let nextUsage = decodeResponsesUsage(codec, response)
        if (observedWireUsage(nextUsage).isSome()) {
            usage = mergeWireUsage(usage, nextUsage, codec.dialect.contract.usageMergeStyle)
            events.add(LlmWireEvent.UsageUpdated(usage))
        }
        LlmWireStreamUpdate(events: events.toArray())
    }

    private func reconcileResponsesMetadata(response: JsonNode): Unit {
        match (wireOptionalString(response, "id", provider: codec.provider)) { case Some(value) => if (responseId != "" && responseId != value) { invalidWire("llm.responses_id_mismatch", "Responses response ID changed during streaming", provider: codec.provider) } else if (responseId == "") { budget.retain(value); responseId = value }; case None => () }
        match (wireOptionalString(response, "model", provider: codec.provider)) { case Some(value) => if (model != "" && model != value) { invalidWire("llm.responses_model_mismatch", "Responses model changed during streaming", provider: codec.provider) } else if (model == "") { budget.retain(value); model = value }; case None => () }
    }

    private func startResponsesPart(root: JsonNode, summary: Bool): LlmWireStreamUpdate {
        let item = responseItemForEvent(codec, items, root)
        let part = wireObject(wireRequiredField(root, "part", provider: codec.provider), "Responses content part", provider: codec.provider)
        let nativeType = wireRequiredString(part, "type", provider: codec.provider)
        rejectResponsesContentSemantic(codec, part, requiredIndex(root, if (summary) { "summary_index" } else { "content_index" }, codec.provider), wireRequiredString(root, "type", provider: codec.provider))
        validateResponsePartType(codec, nativeType, summary, part, root)
        let parentCompatible = if (summary) {
            item.nativeType == "reasoning"
        } else if (nativeType == "reasoning_text") {
            item.nativeType == "reasoning"
        } else {
            item.nativeType == "message"
        }
        if (!parentCompatible) { invalidWire("llm.responses_content_parent_mismatch", "Responses content part type does not match its parent output item", provider: codec.provider) }
        let index = requiredIndex(root, if (summary) { "summary_index" } else { "content_index" }, codec.provider)
        if (index != countResponseParts(item.parts, summary)) { invalidWire("llm.responses_content_index_invalid", "Responses content indexes must be contiguous", provider: codec.provider) }
        item.parts.add(ResponseStreamPart(index, nativeType, summary: summary)); budget.block()
        LlmWireStreamUpdate(events: [LlmWireEvent.ContentBlockStarted(
            if (nativeType == "output_text") { LlmWireStreamBlockKind.Text } else if (nativeType == "refusal") { LlmWireStreamBlockKind.Refusal } else { LlmWireStreamBlockKind.Reasoning },
            LlmWireEventIdentity(
                outputIndex: Some(item.outputIndex), contentIndex: if (summary) { None } else { Some(index) },
                summaryIndex: if (summary) { Some(index) } else { None }, itemId: item.itemId, phase: item.phase
            )
        )])
    }

    private func appendResponsesPart(root: JsonNode, nativeType: String, value: String, summary: Bool): Unit {
        let part = responsePartForEvent(codec, items, root, summary)
        if (part.nativeType != nativeType || part.valueCompleted || part.completed) { invalidWire("llm.responses_delta_out_of_phase", "Responses delta does not match an active content part", provider: codec.provider) }
        part.text.append(value)
    }

    private func completeResponsesText(root: JsonNode, nativeType: String, summary: Bool): LlmWireStreamUpdate {
        let part = responsePartForEvent(codec, items, root, summary)
        if (part.nativeType != nativeType) { invalidWire("llm.responses_done_type_mismatch", "Responses done event does not match its content part", provider: codec.provider) }
        if (part.valueCompleted || part.completed) { invalidWire("llm.responses_value_done_duplicate", "Responses content value completed twice or after content_part.done", provider: codec.provider) }
        let value = wireRequiredString(root, if (nativeType == "refusal") { "refusal" } else { "text" }, provider: codec.provider)
        if (part.text.toString() != value) { invalidWire("llm.responses_text_mismatch", "Responses done text does not match streamed deltas", provider: codec.provider) }
        part.valueCompleted = true
        LlmWireStreamUpdate()
    }

    private func completeResponsesPart(root: JsonNode, summary: Bool): LlmWireStreamUpdate {
        let part = responsePartForEvent(codec, items, root, summary)
        if (part.completed) { invalidWire("llm.responses_content_part_done_duplicate", "Responses content part completed twice", provider: codec.provider) }
        if (!part.valueCompleted) { invalidWire("llm.responses_content_value_incomplete", "Responses content_part.done arrived before its value done event", provider: codec.provider) }
        let payload = wireObject(wireRequiredField(root, "part", provider: codec.provider), "Responses content part", provider: codec.provider)
        let nativeType = wireRequiredString(payload, "type", provider: codec.provider)
        rejectResponsesContentSemantic(codec, payload, part.index, wireRequiredString(root, "type", provider: codec.provider))
        if (nativeType != part.nativeType) { invalidWire("llm.responses_done_type_mismatch", "Responses content part type changed at completion", provider: codec.provider) }
        let value = wireRequiredString(payload, if (nativeType == "refusal") { "refusal" } else { "text" }, provider: codec.provider)
        if (value != part.text.toString()) { invalidWire("llm.responses_text_mismatch", "Responses content part completion differs from streamed text", provider: codec.provider) }
        part.completed = true
        LlmWireStreamUpdate(events: [LlmWireEvent.ContentBlockCompleted(
            if (nativeType == "output_text") { LlmWireStreamBlockKind.Text } else if (nativeType == "refusal") { LlmWireStreamBlockKind.Refusal } else { LlmWireStreamBlockKind.Reasoning },
            LlmWireEventIdentity(
                outputIndex: Some(requiredIndex(root, "output_index", codec.provider)),
                contentIndex: if (summary) { None } else { Some(part.index) },
                summaryIndex: if (summary) { Some(part.index) } else { None },
                itemId: wireRequiredString(root, "item_id", provider: codec.provider), phase: responseItemForEvent(codec, items, root).phase
            )
        )])
    }

    private func completeResponsesItem(root: JsonNode): LlmWireStreamUpdate {
        let payload = wireObject(wireRequiredField(root, "item", provider: codec.provider), "Responses output item", provider: codec.provider)
        let itemId = wireRequiredString(payload, "id", provider: codec.provider)
        let item = match (findResponseItem(items, itemId)) {
            case Some(value) => value
            case None => invalidWire("llm.responses_event_without_item", "Responses item completion references an unknown output item", provider: codec.provider)
        }
        if (requiredIndex(root, "output_index", codec.provider) != item.outputIndex) { invalidWire("llm.responses_output_index_mismatch", "Responses output index changed at item completion", provider: codec.provider) }
        if (item.completed) { invalidWire("llm.responses_output_item_done_duplicate", "Responses output item completed twice", provider: codec.provider) }
        for (part in item.parts where !part.completed) { invalidWire("llm.responses_content_part_incomplete", "Responses output item completed with an open content part", provider: codec.provider) }
        match (findResponseCall(calls, item.itemId)) { case Some(call) => if (!call.completed) { invalidWire("llm.responses_function_call_incomplete", "Responses function item completed before arguments", provider: codec.provider) }; case None => () }
        if (wireRequiredString(payload, "type", provider: codec.provider) != item.nativeType) { invalidWire("llm.responses_output_item_mismatch", "Responses output item type changed at completion", provider: codec.provider) }
        rejectResponsesItemSemantic(codec, payload, item.outputIndex)
        item.phase = mergeResponsesPhase(codec, item.phase, decodeResponsesPhase(codec, payload, item.outputIndex))
        if (item.nativeType == "message") {
            validateOptionalIdentity(codec, payload, "role", "assistant")
            let _ = match (wireOptionalArray(payload, "content", provider: codec.provider)) { case Some(value) => value; case None => invalidWire("llm.field_missing", "completed Responses message is missing content", provider: codec.provider) }
        }
        reconcileResponsesTerminalParts(codec, item, payload, false)
        reconcileResponsesTerminalParts(codec, item, payload, true)
        match (findResponseCall(calls, item.itemId)) {
            case Some(call) => if (wireRequiredString(payload, "call_id", provider: codec.provider) != call.callId || wireRequiredString(payload, "name", provider: codec.provider) != call.name || wireRequiredString(payload, call.inputField, provider: codec.provider) != call.arguments.toString()) { invalidWire("llm.responses_terminal_function_mismatch", "completed Responses tool item differs from streamed call", provider: codec.provider) }
            case None => ()
        }
        if (item.nativeType == "reasoning") {
            item.encryptedContent = wireOptionalString(payload, "encrypted_content", provider: codec.provider)
            match (item.encryptedContent) { case Some(value) => budget.retain(value); case None => () }
        }
        item.completed = true
        LlmWireStreamUpdate()
    }

    private func completeResponseCall(root: JsonNode): LlmWireStreamUpdate {
        let itemId = wireRequiredString(root, "item_id", provider: codec.provider)
        let call = responseCallForEvent(codec, calls, root)
        if (call.completed) { invalidWire("llm.responses_function_done_duplicate", "Responses function arguments completed twice", provider: codec.provider) }
        match (wireOptionalString(root, "name", provider: codec.provider)) { case Some(value) => if (call.name != "" && call.name != value) { invalidWire("llm.responses_function_name_mismatch", "Responses function name changed during streaming", provider: codec.provider) } else { call.name = value }; case None => () }
        if (call.name == "") { invalidWire("llm.responses_function_name_missing", "Responses function name was absent from every event", provider: codec.provider) }
        let arguments = wireRequiredString(root, call.inputField, provider: codec.provider)
        let accumulated = call.arguments.toString()
        if (accumulated != "" && accumulated != arguments) { invalidWire("llm.responses_function_arguments_mismatch", "Responses function done arguments do not match streamed fragments", provider: codec.provider) }
        if (accumulated == "") { budget.semantic(arguments, "tool"); call.arguments.append(arguments) }
        call.completed = true
        LlmWireStreamUpdate(events: [LlmWireEvent.ContentBlockCompleted(
            LlmWireStreamBlockKind.ToolCall, LlmWireEventIdentity(outputIndex: Some(call.outputIndex), itemId: itemId)
        )])
    }

    public func finishTransport(): LlmWireTerminal { finish(codec) }

    public override func observedUsage(): ?LlmWireUsage { observedWireUsage(usage) }
    public func cancel(): LlmWireTerminal { cancelStream(codec) }
}

func findResponseItem(values: ArrayList<ResponseStreamItem>, itemId: String): ?ResponseStreamItem {
    for (value in values where value.itemId == itemId) { return Some(value) }
    None
}

func findResponseItemAt(values: ArrayList<ResponseStreamItem>, outputIndex: Int64): ?ResponseStreamItem {
    for (value in values where value.outputIndex == outputIndex) { return Some(value) }
    None
}

func responseItemForEvent(codec: LlmWireCodec, values: ArrayList<ResponseStreamItem>, root: JsonNode): ResponseStreamItem {
    let itemId = wireRequiredString(root, "item_id", provider: codec.provider)
    let item = match (findResponseItem(values, itemId)) {
        case Some(value) => value
        case None => invalidWire("llm.responses_event_without_item", "Responses event references an unknown output item", provider: codec.provider)
    }
    if (requiredIndex(root, "output_index", codec.provider) != item.outputIndex) { invalidWire("llm.responses_output_index_mismatch", "Responses output index changed for an item", provider: codec.provider) }
    if (item.completed) { invalidWire("llm.responses_event_after_item_done", "Responses event appeared after output_item.done", provider: codec.provider) }
    item
}

func responsePartForEvent(codec: LlmWireCodec, values: ArrayList<ResponseStreamItem>, root: JsonNode, summary: Bool): ResponseStreamPart {
    let item = responseItemForEvent(codec, values, root)
    let index = requiredIndex(root, if (summary) { "summary_index" } else { "content_index" }, codec.provider)
    for (part in item.parts where part.summary == summary && part.index == index) { return part }
    invalidWire("llm.responses_event_without_content_part", "Responses event references an unknown content part", provider: codec.provider)
}

func countResponseParts(values: ArrayList<ResponseStreamPart>, summary: Bool): Int64 {
    var count: Int64 = 0
    for (value in values where value.summary == summary) { count++ }
    count
}

func validateResponsePartType(codec: LlmWireCodec, nativeType: String, summary: Bool, payload: JsonNode, root: JsonNode): Unit {
    let allowed = if (summary) { nativeType == "summary_text" } else { nativeType == "output_text" || nativeType == "refusal" || nativeType == "reasoning_text" }
    if (!allowed) { unsupportedSemantic(codec, nativeType, payload, "llm.responses_stream_block_unsupported", blockIndex: indexOr(root, if (summary) { "summary_index" } else { "content_index" }, -1, codec.provider), eventType: wireRequiredString(root, "type", provider: codec.provider)) }
}

func resolveResponsesTerminalPhases(codec: LlmWireCodec, response: JsonNode, streamed: ArrayList<ResponseStreamItem>): Array<LlmWireOutputPhase> {
    let phases = ArrayList<LlmWireOutputPhase>()
    match (wireOptionalArray(response, "output", provider: codec.provider)) {
        case Some(output) => for (index in 0..output.size) {
            let actual = wireObject(output[index], "Responses terminal output item", provider: codec.provider)
            let observed = decodeResponsesPhase(codec, actual, index)
            phases.add(match (findResponseItemAt(streamed, index)) {
                case Some(item) => mergeResponsesPhase(codec, item.phase, observed)
                case None => observed
            })
        }
        case None => ()
    }
    phases.toArray()
}

func reconcileResponsesTerminal(codec: LlmWireCodec, response: JsonNode, streamed: ArrayList<ResponseStreamItem>, calls: ArrayList<ResponseStreamCall>): Unit {
    if (streamed.isEmpty()) { return }
    let output = match (wireOptionalArray(response, "output", provider: codec.provider)) {
        case Some(values) => values
        case None => invalidWire("llm.responses_terminal_output_missing", "Responses terminal omitted streamed output items", provider: codec.provider)
    }
    if (output.size != streamed.size) { invalidWire("llm.responses_terminal_output_mismatch", "Responses terminal output count does not match streamed items", provider: codec.provider) }
    for (expected in streamed) {
        if (expected.outputIndex < 0 || expected.outputIndex >= output.size) { invalidWire("llm.responses_terminal_output_mismatch", "Responses terminal omitted a streamed output index", provider: codec.provider) }
        let actual = wireObject(output[expected.outputIndex], "Responses terminal output item", provider: codec.provider)
        if (wireRequiredString(actual, "type", provider: codec.provider) != expected.nativeType) { invalidWire("llm.responses_terminal_output_mismatch", "Responses terminal output type changed", provider: codec.provider) }
        let _ = mergeResponsesPhase(codec, expected.phase, decodeResponsesPhase(codec, actual, expected.outputIndex))
        match (expected.encryptedContent) { case Some(value) => if (wireOptionalString(actual, "encrypted_content", provider: codec.provider) != Some(value)) { invalidWire("llm.responses_reasoning_mismatch", "Responses terminal encrypted reasoning differs from completed item", provider: codec.provider) }; case None => () }
        match (wireOptionalString(actual, "id", provider: codec.provider)) { case Some(value) => if (value != expected.itemId) { invalidWire("llm.responses_terminal_output_mismatch", "Responses terminal output ID changed", provider: codec.provider) }; case None => () }
        match (findResponseCall(calls, expected.itemId)) {
            case Some(call) =>
                if (wireRequiredString(actual, "call_id", provider: codec.provider) != call.callId || wireRequiredString(actual, "name", provider: codec.provider) != call.name || wireRequiredString(actual, call.inputField, provider: codec.provider) != call.arguments.toString()) {
                    invalidWire("llm.responses_terminal_function_mismatch", "Responses terminal function call differs from streamed identity or arguments", provider: codec.provider)
                }
            case None => ()
        }
        reconcileResponsesTerminalParts(codec, expected, actual, false)
        reconcileResponsesTerminalParts(codec, expected, actual, true)
    }
}

func reconcileResponsesTerminalParts(codec: LlmWireCodec, expected: ResponseStreamItem, actual: JsonNode, summary: Bool): Unit {
    let expectedCount = countResponseParts(expected.parts, summary)
    let field = if (summary) { "summary" } else { "content" }
    let parts: Array<JsonNode> = match (wireOptionalArray(actual, field, provider: codec.provider)) { case Some(values) => values; case None => [] }
    if (parts.size != expectedCount) { invalidWire("llm.responses_terminal_content_mismatch", "Responses terminal content count differs from streamed parts", provider: codec.provider) }
    for (streamed in expected.parts where streamed.summary == summary) {
        let terminalPart = wireObject(parts[streamed.index], "Responses terminal content part", provider: codec.provider)
        if (wireRequiredString(terminalPart, "type", provider: codec.provider) != streamed.nativeType) { invalidWire("llm.responses_terminal_content_mismatch", "Responses terminal content type differs from streamed part", provider: codec.provider) }
        let fieldName = if (streamed.nativeType == "refusal") { "refusal" } else { "text" }
        match (wireOptionalString(terminalPart, fieldName, provider: codec.provider)) {
            case Some(value) => if (value != streamed.text.toString()) { invalidWire("llm.responses_terminal_content_mismatch", "Responses terminal content differs from streamed deltas", provider: codec.provider) }
            case None => if (streamed.text.toString() != "") { invalidWire("llm.responses_terminal_content_mismatch", "Responses terminal omitted streamed content", provider: codec.provider) }
        }
    }
}

func findResponseCall(values: ArrayList<ResponseStreamCall>, itemId: String): ?ResponseStreamCall {
    for (value in values where value.itemId == itemId) { return Some(value) }
    None
}

func responseCallForEvent(codec: LlmWireCodec, values: ArrayList<ResponseStreamCall>, root: JsonNode): ResponseStreamCall {
    let itemId = wireRequiredString(root, "item_id", provider: codec.provider)
    let call = match (findResponseCall(values, itemId)) {
        case Some(value) => value
        case None => invalidWire("llm.responses_arguments_without_item", "Responses function arguments reference an unknown output item", provider: codec.provider)
    }
    if (requiredIndex(root, "output_index", codec.provider) != call.outputIndex) {
        invalidWire("llm.responses_output_index_mismatch", "Responses output index changed for a function-call item", provider: codec.provider)
    }
    let eventType = wireRequiredString(root, "type", provider: codec.provider)
    let customEvent = eventType == "response.custom_tool_call_input.delta" || eventType == "response.custom_tool_call_input.done"
    if (customEvent != (call.kind == LlmWireToolKind.Custom)) { invalidWire("llm.tool_kind_mismatch", "tool input event kind differs from its output item", provider: codec.provider) }
    call
}

func responsesEventMatchesTerminal(kind: String, terminal: LlmWireTerminal): Bool {
    match ((kind, terminal)) {
        case ("response.completed", LlmWireTerminal.Completed(reply)) => !replyHasIncompleteChoice(reply)
        case ("response.incomplete", LlmWireTerminal.Completed(reply)) => replyHasIncompleteChoice(reply)
        case ("response.failed", LlmWireTerminal.ProviderFailed(_)) => true
        case _ => false
    }
}

func replyHasIncompleteChoice(reply: LlmWireReply): Bool {
    for (choice in reply.choices) { match (choice.outcome) { case LlmWireChoiceOutcome.Incomplete(_) => return true; case _ => () } }
    false
}

func indexOr(value: JsonNode, name: String, fallback: Int64, provider: String): Int64 {
    match (wireOptionalInt(value, name, provider: provider)) { case Some(found) => found; case None => fallback }
}

func requiredIndex(value: JsonNode, name: String, provider: String): Int64 {
    match (wireOptionalInt(value, name, provider: provider)) {
        case Some(found) => found
        case None => invalidWire("llm.field_missing", "provider stream event is missing integer field: " + name, provider: provider)
    }
}
