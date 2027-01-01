package llm4cj

import std.collection.*
import oros.json.*

func encodeMessagesRequest(codec: LlmWireCodec, request: LlmWireRequest, headers: ArrayList<LlmWireHeader>, requirements: ArrayList<LlmWireFeatureRequirement>, streaming: Bool, cachePlan!: ResolvedCachePlan = ResolvedCachePlan()): String {
    let root = baseRequest(codec, request, streaming); encodeThinking(codec, root, request.thinkingMode, request.reasoningEffort)
    if (!request.transcript.initialContext.instructions.isEmpty()) {
        let system = wireJsonArray([])
        let instructions = request.transcript.initialContext.instructions
        for (index in 0..instructions.size) { system.add(cachePlan.decorate(LlmWireCachePosition.InitialInstruction(index), wireJsonObject([WireJsonField("type", wireJsonString("text")), WireJsonField("text", wireJsonString(instructions[index].text))]))) }
        root.put("system", system)
    }
    if (request.serviceTier != LlmWireServiceTier.ProviderDefault) { root.put("service_tier", wireJsonString(serviceTierName(request.serviceTier))) }
    if (request.generationSpeed != LlmWireGenerationSpeed.ProviderDefault) {
        root.put("speed", wireJsonString(generationSpeedName(request.generationSpeed)))
        if (request.generationSpeed == LlmWireGenerationSpeed.Fast) {
            headers.add(LlmWireHeader("anthropic-beta", "fast-mode-2026-02-01"))
            for (requirement in generationFeatureRequirements(codec, request.generationSpeed)) { requirements.add(requirement) }
        }
    }
    var toolChoice: ?JsonNode = match (request.toolChoice) {
        case LlmWireToolChoice.ProviderDefault => None
        case LlmWireToolChoice.Auto => Some(wireJsonObject([WireJsonField("type", wireJsonString("auto"))]))
        case LlmWireToolChoice.NoTools => Some(wireJsonObject([WireJsonField("type", wireJsonString("none"))]))
        case LlmWireToolChoice.Required => Some(wireJsonObject([WireJsonField("type", wireJsonString("any"))]))
    }
    match (request.parallelToolCalls) {
        case Some(value) =>
            let choice = match (toolChoice) { case Some(found) => found; case None => wireJsonObject([WireJsonField("type", wireJsonString("auto"))]) }
            choice.put("disable_parallel_tool_use", wireJsonBool(!value)); toolChoice = Some(choice)
        case None => ()
    }
    match (toolChoice) { case Some(value) => root.put("tool_choice", value); case None => () }
    match (request.structuredOutput) {
        case LlmWireStructuredOutput.JsonSchemaDocument(schema) =>
            let existing = match (root.field("output_config")) { case Some(value) => value; case None => wireJsonObject([]) }
            existing.put("format", wireJsonObject([WireJsonField("type", wireJsonString("json_schema")), WireJsonField("schema", schema.jsonNode())])); root.put("output_config", existing)
        case _ => ()
    }
    encodePromptCache(codec, root, request.promptCache, requirements)
    if (requestHasFileImage(request)) { headers.add(LlmWireHeader("anthropic-beta", "files-api-2025-04-14")) }
    root.put("messages", encodeMessagesTranscript(codec, request.transcript, headers, cachePlan: cachePlan))
    addMessagesInitialTools(root, request.transcript, cachePlan: cachePlan)
    writeBoundedRequestJson(root, "llm.request_too_large", "Messages request exceeds the JSON byte or depth limit")
}

internal func encodeAnthropicCachePrewarm(codec: LlmWireCodec, request: LlmWireRequest): LlmWirePreparedRequest {
    if (codec.dialect.contract.requestStyle != LlmWireRequestStyle.AnthropicMessages) {
        throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.cache_prewarm_dialect_unsupported", "cache pre-warm is experimental and only supports Anthropic Messages")
    }
    match (request.maxOutputTokens) {
        case Some(0) => ()
        case _ => throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.cache_prewarm_tokens_invalid", "cache pre-warm requires max output tokens equal to zero")
    }
    match (request.promptCache) {
        case LlmWirePromptCache.Automatic(_) => ()
        case _ => if (request.transcript.cacheBreakpoints.isEmpty()) { throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.cache_prewarm_cache_missing", "cache pre-warm requires automatic or explicit prompt caching") }
    }
    if (request.thinkingMode != LlmWireThinkingMode.ProviderDefault || request.reasoningEffort != LlmWireReasoningEffort.ProviderDefault) {
        throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.cache_prewarm_thinking_unsupported", "cache pre-warm cannot enable thinking or effort")
    }
    match (request.structuredOutput) {
        case LlmWireStructuredOutput.ProviderDefault | LlmWireStructuredOutput.Text => ()
        case _ => throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.cache_prewarm_structured_output_unsupported", "cache pre-warm cannot request structured output")
    }
    if (request.toolChoice == LlmWireToolChoice.Required) {
        throw LlmWireError(LlmWireErrorKind.Unsupported, "llm.cache_prewarm_tool_choice_unsupported", "cache pre-warm cannot require a tool")
    }
    let cachePlan = validateWireRequest(codec, request, allowCachePrewarm: true)
    encodeWireRequest(codec, request, false, cachePlan: cachePlan)
}

func generationSpeedName(value: LlmWireGenerationSpeed): String { match (value) { case LlmWireGenerationSpeed.Standard => "standard"; case LlmWireGenerationSpeed.Fast => "fast"; case _ => "" } }

func encodeMessagesTranscript(codec: LlmWireCodec, transcript: LlmWireTranscript, headers: ArrayList<LlmWireHeader>, cachePlan!: ResolvedCachePlan = ResolvedCachePlan()): JsonNode {
    let messages = wireJsonArray([])
    let declaredNames = transcriptDeclaredNames(transcript)
    var needsToolBeta = false
    for (declaration in transcript.initialContext.tools where declaration.deferred) { needsToolBeta = true }
    let items = transcript.items
    for (itemIndex in 0..items.size) { match (items[itemIndex]) {
        case LlmWireInputItem.Message(message) =>
            let content = wireJsonArray([])
            for (index in 0..message.blocks.size) { content.add(cachePlan.decorate(LlmWireCachePosition.MessageBlock(itemIndex, index), encodeMessagesContent(codec, message.blocks[index]))) }
            messages.add(wireJsonObject([WireJsonField("role", wireJsonString(roleName(message.role))), WireJsonField("content", content)]))
        case LlmWireInputItem.InstructionUpdate(value) => messages.add(wireJsonObject([WireJsonField("role", wireJsonString("system")), WireJsonField("content", wireJsonArray([cachePlan.decorate(LlmWireCachePosition.Item(itemIndex), wireJsonObject([WireJsonField("type", wireJsonString("text")), WireJsonField("text", wireJsonString(value.text))]))]))]))
        case LlmWireInputItem.ToolActivation(identity) =>
            needsToolBeta = true
            let message = anthropicToolReference("tool_addition", identity)
            let _ = cachePlan.decorate(LlmWireCachePosition.Item(itemIndex), message["content"].items[0])
            messages.add(message)
        case LlmWireInputItem.ToolDeactivation(identity) =>
            needsToolBeta = true
            let message = anthropicToolReference("tool_removal", identity)
            let _ = cachePlan.decorate(LlmWireCachePosition.Item(itemIndex), message["content"].items[0])
            messages.add(message)
        case LlmWireInputItem.ToolDeclaration(value) =>
            if (declaredNames.add(value.tool.name)) { unsupportedRequest("llm.context_update_unsupported", "Messages reference contract cannot declare a new tool schema mid-conversation") }
    } }
    if (needsToolBeta) { for (header in codec.dialect.contract.contextUpdates.requiredHeaders) { headers.add(header) } }
    messages
}

func anthropicToolReference(operation: String, identity: LlmWireToolDefinitionIdentity): JsonNode {
    wireJsonObject([WireJsonField("role", wireJsonString("system")), WireJsonField("content", wireJsonArray([
        wireJsonObject([WireJsonField("type", wireJsonString(operation)), WireJsonField("tool", wireJsonObject([
            WireJsonField("type", wireJsonString("tool_reference")), WireJsonField("name", wireJsonString(identity.name))
        ]))])
    ]))])
}

func addMessagesInitialTools(root: JsonNode, transcript: LlmWireTranscript, cachePlan!: ResolvedCachePlan = ResolvedCachePlan()): Unit {
    let tools = wireJsonArray([]); let seen = HashSet<String>()
    let declarations = transcript.initialContext.tools
    for (index in 0..declarations.size) {
        let declaration = declarations[index]
        if (!seen.add(declaration.tool.name)) { continue }
        let tool = requireFunctionTool(declaration.tool)
        let value = wireJsonObject([WireJsonField("name", wireJsonString(tool.name)), WireJsonField("description", wireJsonString(tool.description)), WireJsonField("input_schema", tool.inputSchema.jsonNode())])
        if (declaration.deferred) { value.put("defer_loading", wireJsonBool(true)) }
        tools.add(cachePlan.decorate(LlmWireCachePosition.InitialTool(index), value))
    }
    if (!tools.items.isEmpty()) { root.put("tools", tools) }
}

func encodeMessagesContent(codec: LlmWireCodec, block: LlmWireBlock): JsonNode {
    match (block) {
        case LlmWireBlock.Text(value) => wireJsonObject([WireJsonField("type", wireJsonString("text")), WireJsonField("text", wireJsonString(value.text))])
        case LlmWireBlock.Image(value) =>
            encodeMessagesImage(value)
        case LlmWireBlock.ToolCall(value) => wireJsonObject([
            WireJsonField("type", wireJsonString("tool_use")), WireJsonField("id", wireJsonString(value.callId)),
            WireJsonField("name", wireJsonString(value.name)), WireJsonField("input", toolArgumentsObject(value.arguments))
        ])
        case LlmWireBlock.ToolResult(value) => encodeMessagesToolResultBlock(codec, value)
        case LlmWireBlock.NativeReplay(value) => value.payload()
        case LlmWireBlock.AudioInput(_) | LlmWireBlock.AudioReplay(_) => unsupportedRequest("llm.audio_dialect_unsupported", "Messages audio is not supported")
        case LlmWireBlock.Reasoning(_) | LlmWireBlock.Refusal(_) | LlmWireBlock.Opaque(_) => unsupportedRequest("llm.messages_block_unsupported", "display and diagnostic blocks cannot be encoded as request content")
    }
}

const messagesToolErrorMarker: String = "[tool_error]"

func encodeMessagesToolResultBlock(codec: LlmWireCodec, value: LlmWireToolResultBlock): JsonNode {
    let errorStyle = codec.dialect.contract.toolErrorStyle
    let fields = ArrayList<WireJsonField>()
    fields.add(WireJsonField("type", wireJsonString("tool_result")))
    fields.add(WireJsonField("tool_use_id", wireJsonString(value.callId)))
    fields.add(WireJsonField("content", if (value.isError && errorStyle == LlmWireToolErrorStyle.ContentMarker) { encodeMessagesErrorMarkedContent(value) } else { encodeMessagesToolResult(value) }))
    if (errorStyle == LlmWireToolErrorStyle.NativeField) { fields.add(WireJsonField("is_error", wireJsonBool(value.isError))) }
    wireJsonObject(fields.toArray())
}

func encodeMessagesToolResult(value: LlmWireToolResultBlock): JsonNode {
    let output = wireJsonArray([])
    for (part in value.content) { match (part) {
        case LlmWireToolResultContent.Text(text) => output.add(wireJsonObject([WireJsonField("type", wireJsonString("text")), WireJsonField("text", wireJsonString(text.text))]))
        case LlmWireToolResultContent.Image(image) => output.add(encodeMessagesImage(image))
    } }
    output
}

func encodeMessagesErrorMarkedContent(value: LlmWireToolResultBlock): JsonNode {
    let output = wireJsonArray([])
    output.add(wireJsonObject([WireJsonField("type", wireJsonString("text")), WireJsonField("text", wireJsonString(messagesToolErrorMarker))]))
    for (part in value.content) { match (part) {
        case LlmWireToolResultContent.Text(text) => output.add(wireJsonObject([WireJsonField("type", wireJsonString("text")), WireJsonField("text", wireJsonString(text.text))]))
        case LlmWireToolResultContent.Image(image) => output.add(encodeMessagesImage(image))
    } }
    output
}

func encodeMessagesImage(value: LlmWireImageBlock): JsonNode {
    let source = match (value.sourceKind) {
        case LlmWireImageSourceKind.Url => wireJsonObject([WireJsonField("type", wireJsonString("url")), WireJsonField("url", wireJsonString(value.data))])
        case LlmWireImageSourceKind.Base64 => wireJsonObject([WireJsonField("type", wireJsonString("base64")), WireJsonField("media_type", wireJsonString(value.mediaType)), WireJsonField("data", wireJsonString(value.data))])
        case LlmWireImageSourceKind.File => wireJsonObject([WireJsonField("type", wireJsonString("file")), WireJsonField("file_id", wireJsonString(value.data))])
    }
    wireJsonObject([WireJsonField("type", wireJsonString("image")), WireJsonField("source", source)])
}

func requestHasFileImage(request: LlmWireRequest): Bool {
    for (message in replayTranscript(request.transcript).messages) { for (block in message.blocks) { match (block) {
        case LlmWireBlock.Image(value) => if (value.sourceKind == LlmWireImageSourceKind.File) { return true }
        case LlmWireBlock.ToolResult(value) => for (part in value.content) { match (part) {
            case LlmWireToolResultContent.Image(image) => if (image.sourceKind == LlmWireImageSourceKind.File) { return true }
            case _ => ()
        } }
        case _ => ()
    } } }
    false
}

func toolArgumentsObject(arguments: LlmWireToolArguments): JsonNode {
    match (arguments) {
        case LlmWireToolArguments.Complete(value) => if (value.jsonNode().wireKind == WireJsonKind.Object) { value.jsonNode() } else { throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.tool_arguments_shape_invalid", "tool arguments must be an object") }
        case LlmWireToolArguments.InvalidShape(_) => throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.tool_arguments_shape_invalid", "tool arguments must be an object")
        case LlmWireToolArguments.InvalidJson(_) => throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.tool_arguments_json_invalid", "tool arguments must contain valid JSON")
        case LlmWireToolArguments.Partial(_) => throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.tool_arguments_partial", "partial tool arguments cannot be encoded")
        case LlmWireToolArguments.Text(_) | LlmWireToolArguments.PartialText(_) => unsupportedRequest("llm.custom_tool_unsupported", "this dialect cannot represent custom tool input")
    }
}
