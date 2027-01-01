package llm4cj

import std.collection.*
import oros.json.*

func encodeResponsesRequest(codec: LlmWireCodec, request: LlmWireRequest, requirements: ArrayList<LlmWireFeatureRequirement>, streaming: Bool): String {
    if (codec.dialect.contract.requestStyle == LlmWireRequestStyle.OpenAiCodexResponses) {
        return encodeCodexRequest(codec, request, requirements, streaming)
    }
    let root = baseRequest(codec, request, streaming); addDialectOptions(codec, root, request, requirements)
    match (request.structuredOutput) {
        case LlmWireStructuredOutput.Text => root.put("text", wireJsonObject([WireJsonField("format", wireJsonObject([WireJsonField("type", wireJsonString("text"))]))]))
        case LlmWireStructuredOutput.JsonObject => root.put("text", wireJsonObject([WireJsonField("format", wireJsonObject([WireJsonField("type", wireJsonString("json_object"))]))]))
        case LlmWireStructuredOutput.JsonSchema(spec) => root.put("text", wireJsonObject([WireJsonField("format", encodeResponsesJsonSchemaFormat(spec))]))
        case _ => ()
    }
    root.put("input", encodeResponsesTranscript(codec, request.transcript)); addResponsesTools(root, initialTranscriptTools(request.transcript))
    writeBoundedRequestJson(root, "llm.request_too_large", "Responses request exceeds the JSON byte or depth limit")
}

func encodeResponsesJsonSchemaFormat(spec: LlmWireJsonSchema): JsonNode {
    let value = wireJsonObject([WireJsonField("type", wireJsonString("json_schema")), WireJsonField("name", wireJsonString(spec.name)), WireJsonField("schema", spec.schema.jsonNode()), WireJsonField("strict", wireJsonBool(spec.strict))])
    if (spec.description != "") { value.put("description", wireJsonString(spec.description)) }; value
}

func addResponsesTools(root: JsonNode, values: Array<LlmWireToolDefinition>): Unit {
    if (values.isEmpty()) { return }
    let tools = wireJsonArray([])
    for (tool in values) { tools.add(encodeResponsesTool(tool)) }
    root.put("tools", tools)
}

func encodeResponsesTranscript(codec: LlmWireCodec, transcript: LlmWireTranscript): JsonNode {
    let input = wireJsonArray([]); let seen = transcriptDeclaredNames(transcript)
    let codex = codec.dialect.contract.requestStyle == LlmWireRequestStyle.OpenAiCodexResponses
    for (instruction in transcript.initialContext.instructions) {
        if (!codex || instruction.role != LlmWireInstructionRole.System) { input.add(responsesInstruction(instruction)) }
    }
    if (codex && !transcript.initialContext.tools.isEmpty()) {
        let declarations = wireJsonObject([]); addResponsesTools(declarations, initialTranscriptTools(transcript))
        input.add(wireJsonObject([WireJsonField("type", wireJsonString("additional_tools")), WireJsonField("role", wireJsonString("developer")), WireJsonField("tools", declarations["tools"])]))
    }
    for (item in transcript.items) { match (item) {
        case LlmWireInputItem.Message(message) => appendResponsesMessage(codec, input, message)
        case LlmWireInputItem.InstructionUpdate(instruction) => input.add(responsesInstruction(instruction))
        case LlmWireInputItem.ToolDeclaration(declaration) =>
            if (seen.add(declaration.tool.name)) {
                let encoded = wireJsonObject([WireJsonField("type", wireJsonString("additional_tools")), WireJsonField("role", wireJsonString("developer"))])
                addResponsesTools(encoded, [declaration.tool]); input.add(encoded)
            }
        case _ => unsupportedRequest("llm.context_update_unsupported", "Responses cannot represent tool visibility changes")
    } }
    input
}

func responsesInstruction(instruction: LlmWireInstruction): JsonNode {
    wireJsonObject([
        WireJsonField("role", wireJsonString(instructionRoleName(instruction.role))),
        WireJsonField("content", wireJsonArray([wireJsonObject([WireJsonField("type", wireJsonString("input_text")), WireJsonField("text", wireJsonString(instruction.text))])]))
    ])
}

func appendResponsesMessage(codec: LlmWireCodec, input: JsonNode, message: LlmWireMessage): Unit {
    let codex = codec.dialect.contract.requestStyle == LlmWireRequestStyle.OpenAiCodexResponses
    let spans = message.messageSpans
    if (!spans.isEmpty()) {
        var cursor: Int64 = 0
        for (span in spans) {
            for (index in cursor..span.blockStart) { appendResponsesStandalone(input, message.blocks[index]) }
            let content = wireJsonArray([])
            for (index in span.blockStart..span.blockStart + span.blockCount) { content.add(encodeResponsesMessageContent(codec, message.role, message.blocks[index])) }
            flushResponsesMessage(input, message.role, content, phase: span.phase, force: true, includeType: codex)
            cursor = span.blockStart + span.blockCount
        }
        for (index in cursor..message.blocks.size) { appendResponsesStandalone(input, message.blocks[index]) }
        return
    }
    var content = wireJsonArray([])
    var phase = LlmWireOutputPhase.Unspecified
    for (block in message.blocks) {
        if (isResponsesMessageContent(block)) {
            let nextPhase = match (block) { case LlmWireBlock.Text(value) => value.phase; case _ => LlmWireOutputPhase.Unspecified }
            if (!content.items.isEmpty() && nextPhase != phase) { flushResponsesMessage(input, message.role, content, phase: phase, includeType: codex); content = wireJsonArray([]) }
            phase = nextPhase
            content.add(encodeResponsesMessageContent(codec, message.role, block))
        } else {
            flushResponsesMessage(input, message.role, content, phase: phase, includeType: codex); content = wireJsonArray([])
            appendResponsesStandalone(input, block)
        }
    }
    flushResponsesMessage(input, message.role, content, phase: phase, includeType: codex)
}

func flushResponsesMessage(input: JsonNode, role: LlmWireRole, content: JsonNode, phase!: LlmWireOutputPhase = LlmWireOutputPhase.Unspecified, force!: Bool = false, includeType!: Bool = false): Unit {
    if (!content.items.isEmpty() || force) {
        let item = wireJsonObject([WireJsonField("role", wireJsonString(roleName(role))), WireJsonField("content", content)])
        if (includeType) { item.put("type", wireJsonString("message")) }
        if (phase != LlmWireOutputPhase.Unspecified) { item.put("phase", wireJsonString(outputPhaseName(phase))) }
        input.add(item)
    }
}

func isResponsesMessageContent(block: LlmWireBlock): Bool {
    match (block) { case LlmWireBlock.Text(_) | LlmWireBlock.Image(_) | LlmWireBlock.Refusal(_) => true; case _ => false }
}

func encodeResponsesMessageContent(codec: LlmWireCodec, role: LlmWireRole, block: LlmWireBlock): JsonNode {
    if (codec.dialect.contract.requestStyle == LlmWireRequestStyle.OpenAiCodexResponses) { match (block) {
        case LlmWireBlock.Text(value) =>
            validateCodexTextReplay(value)
            return wireJsonObject([WireJsonField("type", wireJsonString(if (role == LlmWireRole.Assistant) { "output_text" } else { "input_text" })), WireJsonField("text", wireJsonString(value.text))])
        case _ => ()
    } }
    encodeResponsesContent(block)
}

func encodeResponsesContent(block: LlmWireBlock): JsonNode {
    match (block) {
        case LlmWireBlock.Text(value) => wireJsonObject([WireJsonField("type", wireJsonString("input_text")), WireJsonField("text", wireJsonString(value.text))])
        case LlmWireBlock.Image(value) => match (value.sourceKind) {
            case LlmWireImageSourceKind.File => wireJsonObject([WireJsonField("type", wireJsonString("input_image")), WireJsonField("file_id", wireJsonString(value.data))])
            case _ => wireJsonObject([WireJsonField("type", wireJsonString("input_image")), WireJsonField("image_url", wireJsonString(imageUrl(value))), WireJsonField("detail", wireJsonString(imageDetail(value.detail)))])
        }
        case LlmWireBlock.AudioInput(_) | LlmWireBlock.AudioReplay(_) => unsupportedRequest("llm.audio_dialect_unsupported", "Responses audio is not supported")
        case LlmWireBlock.Reasoning(value) => wireJsonObject([WireJsonField("type", wireJsonString("input_text")), WireJsonField("text", wireJsonString(value.text))])
        case LlmWireBlock.Refusal(value) => wireJsonObject([WireJsonField("type", wireJsonString("input_text")), WireJsonField("text", wireJsonString(value.text))])
        case _ => unsupportedRequest("llm.responses_block_unsupported", "block cannot be encoded as Responses message content")
    }
}

func appendResponsesStandalone(input: JsonNode, block: LlmWireBlock): Unit {
    match (block) {
        case LlmWireBlock.ToolCall(call) => input.add(wireJsonObject([WireJsonField("type", wireJsonString(if (call.kind == LlmWireToolKind.Custom) { "custom_tool_call" } else { "function_call" })), WireJsonField("call_id", wireJsonString(call.callId)), WireJsonField("name", wireJsonString(call.name)), WireJsonField(if (call.kind == LlmWireToolKind.Custom) { "input" } else { "arguments" }, wireJsonString(toolArgumentsRaw(call.arguments)))]))
        case LlmWireBlock.ToolResult(result) => input.add(wireJsonObject([WireJsonField("type", wireJsonString(if (result.kind == LlmWireToolKind.Custom) { "custom_tool_call_output" } else { "function_call_output" })), WireJsonField("call_id", wireJsonString(result.callId)), WireJsonField("output", encodeResponsesToolResult(result))]))
        case LlmWireBlock.NativeReplay(value) => input.add(value.payload())
        case _ => unsupportedRequest("llm.responses_block_unsupported", "display and diagnostic blocks cannot be encoded as request input")
    }
}

func encodeResponsesToolResult(value: LlmWireToolResultBlock): JsonNode {
    if (value.kind == LlmWireToolKind.Custom && value.content.size == 1) { match (value.content[0]) {
        case LlmWireToolResultContent.Text(text) => return wireJsonString(text.text)
        case _ => ()
    } }
    let output = wireJsonArray([])
    for (part in value.content) { match (part) {
        case LlmWireToolResultContent.Text(text) => output.add(wireJsonObject([WireJsonField("type", wireJsonString("input_text")), WireJsonField("text", wireJsonString(text.text))]))
        case LlmWireToolResultContent.Image(image) => output.add(match (image.sourceKind) {
            case LlmWireImageSourceKind.File => wireJsonObject([WireJsonField("type", wireJsonString("input_image")), WireJsonField("file_id", wireJsonString(image.data))])
            case _ => wireJsonObject([WireJsonField("type", wireJsonString("input_image")), WireJsonField("image_url", wireJsonString(imageUrl(image))), WireJsonField("detail", wireJsonString(imageDetail(image.detail)))])
        })
    } }
    output
}
