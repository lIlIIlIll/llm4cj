package llm4cj

import std.collection.*
import std.convert.*
import oros.json.*

func encodeWireRequest(codec: LlmWireCodec, request: LlmWireRequest, streaming: Bool, cachePlan!: ResolvedCachePlan = ResolvedCachePlan()): LlmWirePreparedRequest {
    validateEncodingRequestChecks(codec, request, streaming, RequestCheckSink())
    let headers = ArrayList<LlmWireHeader>()
    let requirements = ArrayList<LlmWireFeatureRequirement>()
    let body = match (codec.protocol) {
        case LlmWireProtocol.Responses => encodeResponsesRequest(codec, request, requirements, streaming)
        case LlmWireProtocol.ChatCompletions => encodeChatRequest(codec, request, requirements, streaming)
        case LlmWireProtocol.Messages => encodeMessagesRequest(codec, request, headers, requirements, streaming, cachePlan: cachePlan)
    }
    LlmWirePreparedRequest(body, requiredHeaders: headers.toArray(), featureRequirements: requirements.toArray(), streaming: streaming,
        responseContext: Some(LlmWireResponseContext(codec, request)), audioDeadlines: audioReplayDeadlines(request))
}

func outputTokenName(value: LlmWireOutputTokenField): String {
    match (value) {
        case LlmWireOutputTokenField.MaxOutputTokens => "max_output_tokens"
        case LlmWireOutputTokenField.MaxCompletionTokens => "max_completion_tokens"
        case LlmWireOutputTokenField.MaxTokens => "max_tokens"
    }
}

func baseRequest(codec: LlmWireCodec, request: LlmWireRequest, streaming: Bool): JsonNode {
    let root = wireJsonObject([WireJsonField("model", wireJsonString(request.model))])
    match (request.maxOutputTokens) { case Some(value) => root.put(outputTokenName(codec.dialect.contract.outputTokenField), wireJsonNumber(value.toString())); case None => () }
    if (streaming) { root.put("stream", wireJsonBool(true)) }
    root
}

func addDialectOptions(codec: LlmWireCodec, root: JsonNode, request: LlmWireRequest, requirements: ArrayList<LlmWireFeatureRequirement>): Unit {
    encodeThinking(codec, root, request.thinkingMode, request.reasoningEffort)
    match ((codec.dialect.contract.parallelToolStyle, request.parallelToolCalls)) {
        case (LlmWireParallelToolStyle.OpenAiTopLevel, Some(value)) => root.put("parallel_tool_calls", wireJsonBool(value))
        case _ => ()
    }
    if (request.serviceTier != LlmWireServiceTier.ProviderDefault) { root.put("service_tier", wireJsonString(serviceTierName(request.serviceTier))) }
    match (request.toolChoice) {
        case LlmWireToolChoice.ProviderDefault => ()
        case LlmWireToolChoice.Auto => root.put("tool_choice", wireJsonString("auto"))
        case LlmWireToolChoice.NoTools => root.put("tool_choice", wireJsonString("none"))
        case LlmWireToolChoice.Required => root.put("tool_choice", wireJsonString("required"))
    }
    match (request.promptCacheRoutingKey) { case Some(value) => root.put("prompt_cache_key", wireJsonString(value)); case None => () }
    encodePromptCache(codec, root, request.promptCache, requirements)
}

func encodeThinking(codec: LlmWireCodec, root: JsonNode, mode: LlmWireThinkingMode, effort: LlmWireReasoningEffort): Unit {
    let style = codec.dialect.contract.requestStyle
    match ((style, mode)) {
        case (LlmWireRequestStyle.OpenAiResponses, LlmWireThinkingMode.ProviderDefault) | (LlmWireRequestStyle.OpenAiCodexResponses, LlmWireThinkingMode.ProviderDefault) => putReasoningEffort(root, "reasoning", effort)
        case (LlmWireRequestStyle.OpenAiChat, LlmWireThinkingMode.ProviderDefault) => putScalarReasoningEffort(root, effort)
        case (LlmWireRequestStyle.OpenAiChat, LlmWireThinkingMode.Disabled) => root.put("reasoning_effort", wireJsonString("none"))
        case (LlmWireRequestStyle.OpenAiChat, LlmWireThinkingMode.Enabled) => root.put("reasoning_effort", wireJsonString(if (effort == LlmWireReasoningEffort.ProviderDefault) { "medium" } else { wireReasoningEffort(effort) }))
        case (LlmWireRequestStyle.DeepSeekChat, LlmWireThinkingMode.Disabled) | (LlmWireRequestStyle.DeepSeekMessages, LlmWireThinkingMode.Disabled) => root.put("thinking", wireJsonObject([WireJsonField("type", wireJsonString("disabled"))]))
        case (LlmWireRequestStyle.DeepSeekChat, LlmWireThinkingMode.Enabled) =>
            root.put("thinking", wireJsonObject([WireJsonField("type", wireJsonString("enabled"))]))
            putScalarReasoningEffort(root, effort)
        case (LlmWireRequestStyle.DeepSeekMessages, LlmWireThinkingMode.Enabled) =>
            root.put("thinking", wireJsonObject([WireJsonField("type", wireJsonString("enabled"))]))
            if (effort != LlmWireReasoningEffort.ProviderDefault) { root.put("output_config", wireJsonObject([WireJsonField("effort", wireJsonString(wireReasoningEffort(effort)))])) }
        case (LlmWireRequestStyle.DeepSeekResponses, LlmWireThinkingMode.ProviderDefault) => putReasoningEffort(root, "reasoning", effort)
        case (LlmWireRequestStyle.DeepSeekResponses, LlmWireThinkingMode.Disabled) => root.put("reasoning", wireJsonObject([WireJsonField("effort", wireJsonString("none"))]))
        case (LlmWireRequestStyle.DeepSeekResponses, LlmWireThinkingMode.Enabled) => root.put("reasoning", wireJsonObject([WireJsonField("effort", wireJsonString(if (effort == LlmWireReasoningEffort.ProviderDefault) { "high" } else { wireReasoningEffort(effort) }))]))
        case (_, LlmWireThinkingMode.ProviderDefault) => ()
        case (LlmWireRequestStyle.AnthropicMessages, LlmWireThinkingMode.Disabled) => root.put("thinking", wireJsonObject([WireJsonField("type", wireJsonString("disabled"))]))
        case (LlmWireRequestStyle.AnthropicMessages, LlmWireThinkingMode.Budget(tokens)) => root.put("thinking", wireJsonObject([WireJsonField("type", wireJsonString("enabled")), WireJsonField("budget_tokens", wireJsonNumber(tokens.toString()))]))
        case (LlmWireRequestStyle.AnthropicMessages, LlmWireThinkingMode.Adaptive) =>
            root.put("thinking", wireJsonObject([WireJsonField("type", wireJsonString("adaptive"))]))
            if (effort != LlmWireReasoningEffort.ProviderDefault) { root.put("output_config", wireJsonObject([WireJsonField("effort", wireJsonString(wireReasoningEffort(effort)))])) }
        case _ => unsupportedRequest("llm.thinking_not_representable", "thinking mode cannot be represented by this dialect")
    }
}

func putScalarReasoningEffort(root: JsonNode, effort: LlmWireReasoningEffort): Unit {
    if (effort != LlmWireReasoningEffort.ProviderDefault) { root.put("reasoning_effort", wireJsonString(wireReasoningEffort(effort))) }
}

func putReasoningEffort(root: JsonNode, field: String, effort: LlmWireReasoningEffort): Unit {
    if (effort != LlmWireReasoningEffort.ProviderDefault) { root.put(field, wireJsonObject([WireJsonField("effort", wireJsonString(wireReasoningEffort(effort)))])) }
}

func encodePromptCache(codec: LlmWireCodec, root: JsonNode, value: LlmWirePromptCache, requirements: ArrayList<LlmWireFeatureRequirement>): Unit {
    for (requirement in cacheFeatureRequirements(codec, value)) { requirements.add(requirement) }
    match (value) {
        case LlmWirePromptCache.ProviderDefault => ()
        case LlmWirePromptCache.Automatic(lifetime) => match (codec.dialect.contract.promptCacheStyle) {
            case LlmWirePromptCacheStyle.OpenAi =>
                if (lifetime != LlmWirePromptCacheLifetime.ProviderDefault) { root.put("prompt_cache_options", wireJsonObject([WireJsonField("ttl", wireJsonString(cacheLifetimeName(lifetime)))])) }
            case LlmWirePromptCacheStyle.Anthropic =>
                let cacheControl = wireJsonObject([WireJsonField("type", wireJsonString("ephemeral"))])
                if (lifetime == LlmWirePromptCacheLifetime.OneHour) { cacheControl.put("ttl", wireJsonString("1h")) }
                root.put("cache_control", cacheControl)
            case LlmWirePromptCacheStyle.ProviderAutomatic => ()
            case LlmWirePromptCacheStyle.Unsupported => unsupportedRequest("llm.cache_unsupported", "automatic prompt caching is not supported")
        }
    }
}

func serviceTierName(value: LlmWireServiceTier): String { match (value) { case LlmWireServiceTier.Auto => "auto"; case LlmWireServiceTier.Default => "default"; case LlmWireServiceTier.StandardOnly => "standard_only"; case LlmWireServiceTier.Flex => "flex"; case LlmWireServiceTier.Priority => "priority"; case LlmWireServiceTier.Fast => "fast"; case LlmWireServiceTier.Ultrafast => "ultrafast"; case _ => "" } }
func cacheLifetimeName(value: LlmWirePromptCacheLifetime): String { match (value) { case LlmWirePromptCacheLifetime.FiveMinutes => "5m"; case LlmWirePromptCacheLifetime.ThirtyMinutes => "30m"; case LlmWirePromptCacheLifetime.OneHour => "1h"; case LlmWirePromptCacheLifetime.TwentyFourHours => "24h"; case _ => "" } }
func wireReasoningEffort(value: LlmWireReasoningEffort): String { match (value) { case LlmWireReasoningEffort.Minimal => "minimal"; case LlmWireReasoningEffort.Low => "low"; case LlmWireReasoningEffort.Medium => "medium"; case LlmWireReasoningEffort.High => "high"; case LlmWireReasoningEffort.XHigh => "xhigh"; case LlmWireReasoningEffort.Max => "max"; case LlmWireReasoningEffort.ProviderDefault => "" } }

func toolArgumentsRaw(arguments: LlmWireToolArguments): String {
    match (arguments) {
        case LlmWireToolArguments.Complete(value) => value.stringify()
        case LlmWireToolArguments.InvalidJson(raw) => raw
        case LlmWireToolArguments.InvalidShape(value) => value.stringify()
        case LlmWireToolArguments.Text(raw) => raw
        case LlmWireToolArguments.Partial(_) | LlmWireToolArguments.PartialText(_) => throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.tool_arguments_partial", "partial tool arguments cannot be encoded")
    }
}

func roleName(role: LlmWireRole): String { match (role) { case LlmWireRole.User => "user"; case LlmWireRole.Assistant => "assistant" } }
func instructionRoleName(role: LlmWireInstructionRole): String { match (role) { case LlmWireInstructionRole.System => "system"; case LlmWireInstructionRole.Developer => "developer" } }
func imageDetail(value: LlmWireImageDetail): String { match (value) { case LlmWireImageDetail.Auto => "auto"; case LlmWireImageDetail.Low => "low"; case LlmWireImageDetail.High => "high" } }
func imageUrl(value: LlmWireImageBlock): String { match (value.sourceKind) { case LlmWireImageSourceKind.Url => value.data; case LlmWireImageSourceKind.Base64 => "data:" + value.mediaType + ";base64," + value.data; case LlmWireImageSourceKind.File => throw LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.image_file_shape_invalid", "file images require a provider-native file_id field") } }

func decodeWireResponse(codec: LlmWireCodec, source: String, responseContext!: ?LlmWireResponseContext = None): LlmWireResponseState {
    let root = wireObject(parseWireJson(source), "provider response", provider: codec.provider)
    match (codec.protocol) {
        case LlmWireProtocol.Responses => decodeResponsesResponse(codec, root)
        case LlmWireProtocol.ChatCompletions => decodeChatResponse(codec, root, responseContext: responseContext)
        case LlmWireProtocol.Messages => decodeMessagesResponse(codec, root)
    }
}

func decodeHttpResponse(codec: LlmWireCodec, response: LlmWireHttpResponse, nowEpochMillis: Int64, responseContext!: ?LlmWireResponseContext = None): LlmWireResult<LlmWireResponseState> {
    if (response.statusCode < 100 || response.statusCode > 599) {
        return LlmWireResult.Err(withCodecContext(
            LlmWireError(LlmWireErrorKind.InvalidRequest, "llm.http_status_invalid", "HTTP status must be between 100 and 599"),
            codec, LlmTransportPhase.ResponseHeaders
        ))
    }
    let headers = response.headers
    let requestId = responseHeader(headers, ["x-request-id", "request-id"])
    var retryAfter: ?Int64 = None
    for (header in headers where header.name == "retry-after") {
        retryAfter = mergeRetryAfter(retryAfter, header.value, nowEpochMillis)
    }
    if (response.body.size > LLM_JSON_MAX_BYTES) { return LlmWireResult.Err(withCodecContext(LlmWireError(LlmWireErrorKind.BodyLimit, "llm.body_too_large", "HTTP JSON response exceeds 8 MiB"), codec, LlmTransportPhase.WireDecode)) }
    let source = try { String.fromUtf8(response.body) } catch (_: Exception) {
        return LlmWireResult.Err(withCodecContext(LlmWireError(
            LlmWireErrorKind.InvalidWire, "llm.response_utf8_invalid", "HTTP response body is not valid UTF-8",
            httpStatus: Some(response.statusCode), providerRequestId: requestId
        ), codec, LlmTransportPhase.WireDecode))
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
        try { return LlmWireResult.Ok(decodeWireResponse(codec, source, responseContext: responseContext)) }
        catch (error: LlmWireError) {
            return LlmWireResult.Err(withHttpContext(withCodecContext(error, codec, LlmTransportPhase.WireDecode), response.statusCode, retryAfter, requestId))
        }
    }
    if (codec.dialect.compatibilityId == "openai.codex.responses.v1") {
        try {
            let root = wireObject(parseWireJson(source), "Codex HTTP error", provider: codec.provider)
            match (root.field("detail")) {
                case Some(detail) =>
                    let usage = observedWireUsage(decodeResponsesUsage(codec, root))
                    let failure = if (detail.wireKind == WireJsonKind.Object) { providerFailure(codec, detail, usage: usage) }
                        else { LlmWireFailure(LlmWireFailureKind.ProviderError, if (detail.wireKind == WireJsonKind.Text) { detail.text } else { detail.stringify() }, provider: codec.provider, usage: usage) }
                    return LlmWireResult.Ok(LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(LlmWireFailure(
                        failure.kind, failure.message, provider: codec.provider, providerErrorCode: failure.providerErrorCode,
                        providerErrorType: failure.providerErrorType, httpStatus: Some(response.statusCode), retryAfterMillis: retryAfter,
                        retryable: httpStatusRetryable(response.statusCode), providerRequestId: requestId,
                        diagnosticJson: Some(boundedFailureDiagnostic(root)), usage: failure.usage
                    ))))
                case None => ()
            }
        } catch (error: LlmWireError) {
            return LlmWireResult.Err(withHttpContext(withCodecContext(error, codec, LlmTransportPhase.WireDecode), response.statusCode, retryAfter, requestId))
        }
    }
    try {
        let decoded = decodeWireResponse(codec, source)
        match (decoded) {
            case LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(failure)) =>
                LlmWireResult.Ok(LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(withHttpFailureContext(failure, response.statusCode, retryAfter, requestId))))
            case LlmWireResponseState.Terminal(LlmWireTerminal.Completed(reply)) =>
                LlmWireResult.Ok(httpFailureState(codec, response.statusCode, retryAfter, requestId, usage: observedWireUsage(reply.usage)))
            case LlmWireResponseState.Pending(LlmWirePendingReply.Queued(reply)) =>
                LlmWireResult.Ok(httpFailureState(codec, response.statusCode, retryAfter, requestId, usage: observedWireUsage(reply.usage)))
            case LlmWireResponseState.Pending(LlmWirePendingReply.InProgress(reply)) =>
                LlmWireResult.Ok(httpFailureState(codec, response.statusCode, retryAfter, requestId, usage: observedWireUsage(reply.usage)))
            case LlmWireResponseState.Terminal(LlmWireTerminal.Cancelled(failure)) =>
                LlmWireResult.Ok(httpFailureState(codec, response.statusCode, retryAfter, requestId, usage: failure.usage))
        }
    } catch (error: LlmWireError) {
        LlmWireResult.Ok(httpFailureState(codec, response.statusCode, retryAfter, requestId, usage: error.usage))
    }
}

func responseHeader(headers: Array<LlmWireHeader>, names: Array<String>): String {
    for (header in headers) { for (name in names where header.name == name) { return header.value } }
    ""
}

func httpStatusRetryable(status: Int64): Bool { status == 408 || status == 409 || status == 429 || status >= 500 }

func httpFailureState(codec: LlmWireCodec, status: Int64, retryAfter: ?Int64, requestId: String, usage!: ?LlmWireUsage = None): LlmWireResponseState {
    LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(LlmWireFailure(
        LlmWireFailureKind.ProviderError, "provider returned HTTP " + status.toString(),
        provider: codec.provider, retryable: httpStatusRetryable(status), httpStatus: Some(status),
        retryAfterMillis: retryAfter, providerRequestId: requestId, usage: usage
    )))
}

func withHttpFailureContext(failure: LlmWireFailure, status: Int64, retryAfter: ?Int64, requestId: String): LlmWireFailure {
    LlmWireFailure(
        failure.kind, failure.message, provider: failure.provider,
        providerErrorCode: failure.providerErrorCode, providerErrorType: failure.providerErrorType,
        retryable: failure.retryable || httpStatusRetryable(status), httpStatus: Some(status),
        retryAfterMillis: retryAfter, providerRequestId: requestId, usage: failure.usage, diagnosticJson: failure.diagnosticJson
    )
}

func withHttpContext(error: LlmWireError, status: Int64, retryAfter: ?Int64, requestId: String): LlmWireError {
    LlmWireError(
        error.kind, error.code, error.message, retryable: error.retryable,
        httpStatus: Some(status), retryAfterMillis: retryAfter, provider: error.provider,
        providerErrorCode: error.providerErrorCode, providerErrorType: error.providerErrorType,
        diagnosticJson: error.diagnosticJson, phase: error.phase, protocol: error.protocol,
        dialectId: error.dialectId, eventType: error.eventType, blockIndex: error.blockIndex,
        toolCallId: error.toolCallId, providerRequestId: requestId,
        inputItemIndex: error.inputItemIndex, toolName: error.toolName, toolVersion: error.toolVersion,
        missingCapability: error.missingCapability, profileId: error.profileId, contractVersion: error.contractVersion,
        usage: error.usage
    )
}

func decodeTokenLogprobs(codec: LlmWireCodec, value: JsonNode, field: String, blockIndex: Int64, eventType: String): Array<LlmWireTokenLogprob> {
    let _ = blockIndex
    let _ = eventType
    let output = ArrayList<LlmWireTokenLogprob>()
    match (wireOptionalArray(value, field, provider: codec.provider)) {
        case None => ()
        case Some(items) => for (raw in items) {
            let item = wireObject(raw, "token logprob", provider: codec.provider)
            let candidates = ArrayList<LlmWireTokenLogprobCandidate>()
            match (wireOptionalArray(item, "top_logprobs", provider: codec.provider)) {
                case Some(values) => for (candidateRaw in values) {
                    let candidate = wireObject(candidateRaw, "top token logprob", provider: codec.provider)
                    candidates.add(LlmWireTokenLogprobCandidate(
                        wireRequiredString(candidate, "token", provider: codec.provider),
                        numericJsonField(candidate, "logprob", codec.provider), bytes: decodeLogprobBytes(candidate, codec.provider)
                    ))
                }
                case None => ()
            }
            output.add(LlmWireTokenLogprob(
                wireRequiredString(item, "token", provider: codec.provider),
                numericJsonField(item, "logprob", codec.provider), bytes: decodeLogprobBytes(item, codec.provider),
                topLogprobs: candidates.toArray()
            ))
        }
    }
    output.toArray()
}

func numericJsonField(value: JsonNode, name: String, provider: String): LlmWireJson {
    let found = wireRequiredField(value, name, provider: provider)
    if (found.wireKind != WireJsonKind.Number) { invalidWire("llm.field_type_invalid", name + " must be a number", provider: provider) }
    LlmWireJson.fromJsonNode(found)
}

func decodeLogprobBytes(value: JsonNode, provider: String): Array<Int64> {
    let output = ArrayList<Int64>()
    match (wireOptionalArray(value, "bytes", provider: provider)) {
        case Some(items) => for (raw in items) {
            if (raw.wireKind != WireJsonKind.Number) { invalidWire("llm.field_type_invalid", "logprob bytes must contain integers", provider: provider) }
            var byte: Int64 = 0
            try { byte = Int64.parse(raw.numberText) } catch (_: Exception) { invalidWire("llm.integer_invalid", "logprob byte is not an integer", provider: provider) }
            if (byte < 0) { invalidWire("llm.logprob_byte_invalid", "logprob byte must be between 0 and 255", provider: provider) }
            if (byte > 255) { invalidWire("llm.logprob_byte_invalid", "logprob byte must be between 0 and 255", provider: provider) }
            output.add(byte)
        }
        case None => ()
    }
    output.toArray()
}

func validateOptionalIdentity(codec: LlmWireCodec, value: JsonNode, field: String, expected: String): Unit {
    match (wireOptionalString(value, field, provider: codec.provider)) {
        case Some(actual) => if (actual != expected) { invalidWire("llm.envelope_identity_mismatch", "provider response identity field " + field + " did not match " + expected, provider: codec.provider) }
        case None => ()
    }
}

func classifyToolArguments(raw: String): LlmWireToolArguments {
    try {
        let value = parseWireJson(raw)
        if (value.wireKind == WireJsonKind.Object) { LlmWireToolArguments.Complete(LlmWireJson.fromJsonNode(value)) }
        else { LlmWireToolArguments.InvalidShape(LlmWireJson.fromJsonNode(value)) }
    } catch (_: LlmWireError) { LlmWireToolArguments.InvalidJson(raw) }
}

func nativeFromNative(codec: LlmWireCodec, payload: JsonNode, nativeType: String, display: ?String, modelConstraint: ?String, blockOrder: Int64): LlmWireNativeReplayBlock {
    nativeReplayFromPayload(codec.protocol, codec.dialect.compatibilityId, nativeType, payload, modelConstraint: modelConstraint, blockOrder: blockOrder, displayReasoning: display)
}

func providerFailure(codec: LlmWireCodec, raw: JsonNode, usage!: ?LlmWireUsage = None): LlmWireFailure {
    let error = wireObject(raw, "provider error", provider: codec.provider)
    LlmWireFailure(
        LlmWireFailureKind.ProviderError,
        match (wireOptionalString(error, "message", provider: codec.provider)) { case Some(value) => value; case None => "provider returned an error" },
        provider: codec.provider,
        providerErrorCode: match (wireOptionalString(error, "code", provider: codec.provider)) { case Some(value) => value; case None => "" },
        providerErrorType: match (wireOptionalString(error, "type", provider: codec.provider)) { case Some(value) => value; case None => "" },
        usage: usage, diagnosticJson: Some(boundedFailureDiagnostic(error))
    )
}

func boundedFailureDiagnostic(value: JsonNode): String {
    let output = WireJsonOutput(retainLimit: 65536)
    try { value.writeJson(output, options: JsonWriteOptions(maxOutputBytes: 65536, maxDepth: LLM_JSON_MAX_DEPTH)) }
    catch (_: JsonException) { throw LlmWireError(LlmWireErrorKind.BodyLimit, "llm.failure_diagnostic_too_large", "provider error diagnostic exceeds 64 KiB") }
    output.text()
}

func optionalStringOrEmpty(value: JsonNode, name: String, provider: String): String {
    match (wireOptionalString(value, name, provider: provider)) { case Some(found) => found; case None => "" }
}

func optionalStringOrNone(value: JsonNode, name: String, provider: String): ?String { wireOptionalString(value, name, provider: provider) }

func wireOptionalUsageInt(value: JsonNode, name: String, provider: String): ?Int64 {
    match (wireOptionalInt(value, name, provider: provider)) {
        case Some(found) => if (found < 0) { invalidWire("llm.usage_negative", name + " must be non-negative", provider: provider) } else { Some(found) }
        case None => None
    }
}
