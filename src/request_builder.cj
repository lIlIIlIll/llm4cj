package llm4cj

import std.collection.*

public class LlmWireRequestBuilder {
    private let codec: LlmWireCodec
    private let model: String
    private var initialContext = LlmWireInitialContext()
    private var items = ArrayList<LlmWireInputItem>()
    private var cacheBreakpoints: Array<LlmWireCacheBreakpoint> = []
    private var thinkingMode = LlmWireThinkingMode.ProviderDefault
    private var reasoningEffort = LlmWireReasoningEffort.ProviderDefault
    private var maxOutputTokens: ?Int64 = None
    private var parallelToolCalls: ?Bool = None
    private var serviceTier = LlmWireServiceTier.ProviderDefault
    private var generationSpeed = LlmWireGenerationSpeed.ProviderDefault
    private var promptCache = LlmWirePromptCache.ProviderDefault
    private var promptCacheRoutingKey: ?String = None
    private var toolChoice = LlmWireToolChoice.ProviderDefault
    private var structuredOutput = LlmWireStructuredOutput.ProviderDefault
    private var audioOutput: ?LlmWireAudioOutputOptions = None

    init(codec: LlmWireCodec, model: String) { this.codec = codec; this.model = model }

    public func setInitialContext(context: LlmWireInitialContext): LlmWireResult<Unit> {
        codec.result(LlmTransportPhase.Encode, { =>
            requireNoItems()
            validateInitialShape(context)
            validateCacheBreakpointStructure(context, [], cacheBreakpoints)
            initialContext = context
        })
    }

    public func setTranscript(value: LlmWireTranscript): LlmWireResult<Unit> {
        codec.result(LlmTransportPhase.Encode, { =>
            requireNoItems()
            validateInitialShape(value.initialContext)
            let candidateItems = value.items
            for (index in 0..candidateItems.size) { validateItemShape(candidateItems[index], index) }
            let candidate = ArrayList<LlmWireInputItem>()
            for (item in candidateItems) { candidate.add(item) }
            initialContext = value.initialContext
            items = candidate
            cacheBreakpoints = value.cacheBreakpoints
        })
    }

    public func append(item: LlmWireInputItem): LlmWireResult<Unit> {
        codec.result(LlmTransportPhase.Encode, { =>
            validateItemShape(item, items.size)
            items.add(copyTranscriptItem(item))
        })
    }

    public func appendMessage(message: LlmWireMessage): LlmWireResult<Unit> {
        append(LlmWireInputItem.Message(message))
    }

    private func rejected(error: LlmWireError): LlmWireResult<Unit> {
        LlmWireResult.Err(withCodecContext(error, codec, LlmTransportPhase.Encode))
    }

    private func requireNoItems(): Unit {
        if (items.size != 0) {
            throw LlmWireError(LlmWireErrorKind.InvalidState, "llm.initial_context_already_started", "initial context must be assigned before transcript items",
                inputItemIndex: items.size)
        }
    }
    private func validateInitialShape(context: LlmWireInitialContext): Unit {
        for (instruction in context.instructions) { validateInstructionShape(instruction) }
        for (declaration in context.tools) { validateDeclarationShape(declaration) }
    }
    private func validateInstructionShape(instruction: LlmWireInstruction): Unit {
        if (instruction.text.trimAscii() == "") {
            throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.instruction_empty", "instruction text must not be empty")
        }
    }
    private func validateDeclarationShape(declaration: LlmWireToolDeclaration): Unit {
        if (!validToolName(declaration.tool.name)) {
            throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.tool_name_invalid", "tool names must use the tool-name grammar", toolName: declaration.tool.name, toolVersion: declaration.version)
        }
        validateToolDefinitionShape(declaration.tool)
    }
    private func validateItemShape(item: LlmWireInputItem, itemIndex: Int64): Unit {
        try {
            match (item) {
                case LlmWireInputItem.Message(message) =>
                    if (!messageHasContent(message)) {
                        throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.message_empty", "messages must contain semantic content")
                    }
                    for (block in message.blocks) { validateBlockShape(block) }
                case LlmWireInputItem.InstructionUpdate(instruction) => validateInstructionShape(instruction)
                case LlmWireInputItem.ToolDeclaration(declaration) => validateDeclarationShape(declaration)
                case _ => ()
            }
        }
        catch (error: LlmWireError) { throw withInputItemContext(error, itemIndex) }
    }

    public func setThinking(mode: LlmWireThinkingMode, effort!: LlmWireReasoningEffort = LlmWireReasoningEffort.ProviderDefault): LlmWireResult<Unit> {
        if (let LlmWireThinkingMode.Budget(tokens) <- mode) {
            if (tokens < 1024) { return rejected(LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.thinking_budget_invalid", "thinking budget must be at least 1024 tokens")) }
        }
        if (mode == LlmWireThinkingMode.Disabled && effort != LlmWireReasoningEffort.ProviderDefault) {
            return rejected(LlmWireError(LlmWireErrorKind.Unsupported, "llm.reasoning_effort_mode_unsupported", "disabled thinking cannot use a reasoning effort"))
        }
        this.thinkingMode = mode; this.reasoningEffort = effort
        LlmWireResult.Ok(())
    }

    public func setMaxOutputTokens(value: ?Int64): LlmWireResult<Unit> {
        if (let Some(tokens) <- value) {
            if (tokens <= 0) { return rejected(LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.max_output_tokens_invalid", "maxOutputTokens must be positive")) }
        }
        maxOutputTokens = value
        LlmWireResult.Ok(())
    }

    public func setParallelToolCalls(value: ?Bool): Unit { parallelToolCalls = value }
    public func setServiceTier(value: LlmWireServiceTier): Unit { serviceTier = value }
    public func setGenerationSpeed(value: LlmWireGenerationSpeed): Unit { generationSpeed = value }
    public func setPromptCache(value: LlmWirePromptCache, routingKey!: ?String = None): LlmWireResult<Unit> {
        if (routingKey == Some("")) { return rejected(LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.prompt_cache_routing_key_invalid", "prompt cache routing key must not be empty")) }
        promptCache = value; promptCacheRoutingKey = routingKey
        LlmWireResult.Ok(())
    }
    public func setCacheBreakpoints(values: Array<LlmWireCacheBreakpoint>): LlmWireResult<Unit> {
        codec.result(LlmTransportPhase.Encode, { =>
            validateCacheBreakpointStructure(initialContext, items.toArray(), values)
            cacheBreakpoints = copyValues(values)
        })
    }
    public func setToolChoice(value: LlmWireToolChoice): Unit { toolChoice = value }
    public func setStructuredOutput(value: LlmWireStructuredOutput): Unit { structuredOutput = value }
    public func setAudioOutput(value: ?LlmWireAudioOutputOptions): Unit { audioOutput = value }

    public func build(): LlmWireResult<LlmWireRequest> {
        codec.result(LlmTransportPhase.Encode, { =>
            let request = LlmWireRequest(
                model, LlmWireTranscript(initialContext, items: items.toArray(), cacheBreakpoints: cacheBreakpoints),
                thinkingMode: thinkingMode, reasoningEffort: reasoningEffort, maxOutputTokens: maxOutputTokens,
                parallelToolCalls: parallelToolCalls, serviceTier: serviceTier, generationSpeed: generationSpeed,
                promptCache: promptCache, promptCacheRoutingKey: promptCacheRoutingKey,
                toolChoice: toolChoice, structuredOutput: structuredOutput, audioOutput: audioOutput
            )
            validateWireRequest(codec, request)
            request
        })
    }

    public func reset(): Unit {
        initialContext = LlmWireInitialContext()
        items = ArrayList<LlmWireInputItem>()
        cacheBreakpoints = []
        thinkingMode = LlmWireThinkingMode.ProviderDefault; reasoningEffort = LlmWireReasoningEffort.ProviderDefault
        maxOutputTokens = None; parallelToolCalls = None; serviceTier = LlmWireServiceTier.ProviderDefault
        generationSpeed = LlmWireGenerationSpeed.ProviderDefault; promptCache = LlmWirePromptCache.ProviderDefault
        promptCacheRoutingKey = None; toolChoice = LlmWireToolChoice.ProviderDefault
        structuredOutput = LlmWireStructuredOutput.ProviderDefault
        audioOutput = None
    }
}
