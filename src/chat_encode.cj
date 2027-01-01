package llm4cj

import std.collection.*
import oros.json.*

func encodeChatRequest(codec: LlmWireCodec, request: LlmWireRequest, requirements: ArrayList<LlmWireFeatureRequirement>, streaming: Bool): String {
    let root = baseRequest(codec, request, streaming); addDialectOptions(codec, root, request, requirements)
    match (request.audioOutput) { case Some(value) =>
        root.put("modalities", wireJsonArray([wireJsonString("text"), wireJsonString("audio")]))
        root.put("audio", wireJsonObject([WireJsonField("format", wireJsonString(audioFormatName(value.format))), WireJsonField("voice", wireJsonString(audioVoiceName(value.voice)))]))
        case None => ()
    }
    match (request.structuredOutput) {
        case LlmWireStructuredOutput.Text => root.put("response_format", wireJsonObject([WireJsonField("type", wireJsonString("text"))]))
        case LlmWireStructuredOutput.JsonObject => root.put("response_format", wireJsonObject([WireJsonField("type", wireJsonString("json_object"))]))
        case LlmWireStructuredOutput.JsonSchema(spec) => root.put("response_format", wireJsonObject([WireJsonField("type", wireJsonString("json_schema")), WireJsonField("json_schema", encodeChatJsonSchemaSpec(spec))]))
        case _ => ()
    }
    root.put("messages", encodeChatTranscript(codec, request.transcript)); addChatTools(root, initialTranscriptTools(request.transcript))
    writeBoundedRequestJson(root, "llm.request_too_large", "Chat request exceeds the JSON byte or depth limit")
}

func encodeChatJsonSchemaSpec(spec: LlmWireJsonSchema): JsonNode {
    let value = wireJsonObject([WireJsonField("name", wireJsonString(spec.name)), WireJsonField("schema", spec.schema.jsonNode()), WireJsonField("strict", wireJsonBool(spec.strict))])
    if (spec.description != "") { value.put("description", wireJsonString(spec.description)) }; value
}

func addChatTools(root: JsonNode, values: Array<LlmWireToolDefinition>): Unit {
    if (values.isEmpty()) { return }
    let tools = wireJsonArray([])
    for (definition in values) { let tool = requireFunctionTool(definition); tools.add(wireJsonObject([
        WireJsonField("type", wireJsonString("function")), WireJsonField("function", wireJsonObject([
            WireJsonField("name", wireJsonString(tool.name)), WireJsonField("description", wireJsonString(tool.description)), WireJsonField("parameters", tool.inputSchema.jsonNode())
        ]))
    ])) }
    root.put("tools", tools)
}

func encodeChatTranscript(codec: LlmWireCodec, transcript: LlmWireTranscript): JsonNode {
    let messages = wireJsonArray([]); let seen = transcriptDeclaredNames(transcript)
    for (instruction in transcript.initialContext.instructions) {
        messages.add(wireJsonObject([WireJsonField("role", wireJsonString(instructionRoleName(instruction.role))), WireJsonField("content", wireJsonString(instruction.text))]))
    }
    for (item in transcript.items) { match (item) {
        case LlmWireInputItem.Message(message) => appendChatMessage(codec, messages, message)
        case LlmWireInputItem.InstructionUpdate(instruction) => messages.add(wireJsonObject([WireJsonField("role", wireJsonString(instructionRoleName(instruction.role))), WireJsonField("content", wireJsonString(instruction.text))]))
        case LlmWireInputItem.ToolDeclaration(declaration) =>
            if (seen.add(declaration.tool.name)) {
                // The absence of content is part of the Kimi native contract.
                let encoded = wireJsonObject([WireJsonField("role", wireJsonString("system"))]); addChatTools(encoded, [declaration.tool]); messages.add(encoded)
            }
        case _ => unsupportedRequest("llm.context_update_unsupported", "Chat dialect cannot represent tool visibility changes")
    } }
    messages
}

func appendChatMessage(codec: LlmWireCodec, messages: JsonNode, message: LlmWireMessage): Unit {
    let content = StringBuilder(); let contentParts = wireJsonArray([]); let calls = wireJsonArray([])
    var hasImage = false; var reasoningContent: ?String = None; var audioReplay: ?LlmWireAssistantAudioReplayBlock = None
    for (block in message.blocks) { match (block) {
        case LlmWireBlock.Text(value) => content.append(value.text); contentParts.add(wireJsonObject([WireJsonField("type", wireJsonString("text")), WireJsonField("text", wireJsonString(value.text))]))
        case LlmWireBlock.ToolResult(result) => messages.add(wireJsonObject([WireJsonField("role", wireJsonString("tool")), WireJsonField("tool_call_id", wireJsonString(result.callId)), WireJsonField("content", if (codec.dialect.contract.requestStyle == LlmWireRequestStyle.KimiChat) { encodeKimiToolResult(result) } else { encodeChatToolResult(codec, result) })]))
        case LlmWireBlock.ToolCall(call) => calls.add(wireJsonObject([WireJsonField("id", wireJsonString(call.callId)), WireJsonField("type", wireJsonString("function")), WireJsonField("function", wireJsonObject([WireJsonField("name", wireJsonString(call.name)), WireJsonField("arguments", wireJsonString(toolArgumentsRaw(call.arguments)))]))]))
        case LlmWireBlock.NativeReplay(value) =>
            if (!chatHasReplayReasoning(codec) || value.nativeType != "reasoning_content") { unsupportedRequest("llm.chat_opaque_unsupported", "Chat Completions cannot replay this native block") }
            reasoningContent = Some(wireRequiredString(value.payload(), "reasoning_content", provider: codec.provider))
        case LlmWireBlock.Opaque(_) => unsupportedRequest("llm.chat_opaque_unsupported", "Chat Completions cannot replay diagnostic blocks")
        case LlmWireBlock.Reasoning(_) | LlmWireBlock.Refusal(_) => unsupportedRequest("llm.chat_block_unsupported", "display-only blocks cannot be encoded as request input")
        case LlmWireBlock.Image(value) => hasImage = true; contentParts.add(encodeChatImage(codec, value))
        case LlmWireBlock.AudioInput(value) => hasImage = true; contentParts.add(wireJsonObject([
            WireJsonField("type", wireJsonString("input_audio")), WireJsonField("input_audio", wireJsonObject([
                WireJsonField("format", wireJsonString(audioFormatName(value.format))), WireJsonField("data", wireJsonString(encodeAudioBase64(value.audioBytes())))
            ]))]))
        case LlmWireBlock.AudioReplay(value) => audioReplay = Some(value)
    } }
    let text = content.toString()
    if (text != "" || hasImage || !calls.items.isEmpty() || reasoningContent.isSome() || audioReplay.isSome()) {
        let encoded = wireJsonObject([WireJsonField("role", wireJsonString(roleName(message.role))), WireJsonField("content", if (hasImage) { contentParts } else { wireJsonString(text) })])
        match (reasoningContent) { case Some(value) => encoded.put("reasoning_content", wireJsonString(value)); case None => () }
        match (audioReplay) { case Some(value) => encoded.put("audio", wireJsonObject([WireJsonField("id", wireJsonString(value.id))])); case None => () }
        if (!calls.items.isEmpty()) { encoded.put("tool_calls", calls) }
        messages.add(encoded)
    }
}

func chatHasReplayReasoning(codec: LlmWireCodec): Bool {
    codec.dialect.contract.requestStyle == LlmWireRequestStyle.DeepSeekChat || codec.dialect.contract.requestStyle == LlmWireRequestStyle.KimiChat
}

func encodeChatImage(codec: LlmWireCodec, value: LlmWireImageBlock): JsonNode {
    match (value.sourceKind) {
        case LlmWireImageSourceKind.File =>
            if (codec.dialect.contract.requestStyle == LlmWireRequestStyle.OpenAiChat) {
                wireJsonObject([
                    WireJsonField("type", wireJsonString("file")),
                    WireJsonField("file", wireJsonObject([WireJsonField("file_id", wireJsonString(value.data))]))
                ])
            } else {
                wireJsonObject([WireJsonField("type", wireJsonString("file")), WireJsonField("file_id", wireJsonString(value.data))])
            }
        case _ => wireJsonObject([WireJsonField("type", wireJsonString("image_url")), WireJsonField("image_url", wireJsonObject([WireJsonField("url", wireJsonString(imageUrl(value))), WireJsonField("detail", wireJsonString(imageDetail(value.detail)))]))])
    }
}

func encodeChatToolResult(codec: LlmWireCodec, value: LlmWireToolResultBlock): JsonNode {
    let output = wireJsonArray([])
    for (part in value.content) { match (part) {
        case LlmWireToolResultContent.Text(text) => output.add(wireJsonObject([WireJsonField("type", wireJsonString("text")), WireJsonField("text", wireJsonString(text.text))]))
        case LlmWireToolResultContent.Image(image) => output.add(encodeChatImage(codec, image))
    } }
    output
}

func encodeKimiToolResult(result: LlmWireToolResultBlock): JsonNode {
    validateKimiToolResultShape(result)
    if (result.content.size == 1) { match (result.content[0]) {
        case LlmWireToolResultContent.Text(value) => return wireJsonString(value.text)
        case _ => ()
    } }
    unsupportedRequest("llm.kimi_tool_result_content_unsupported", "Kimi's verified tool-result contract requires one text content part")
}
