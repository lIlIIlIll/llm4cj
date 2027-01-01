package llm4cj_experimental_consumer

import llm4cj.*
import std.convert.*

main(): Int64 {
    let grammar = LlmWireGrammar(LlmWireGrammarSyntax.Regex, "[a-z]+")
    let tool = LlmWireCustomTool(
        "emit_word",
        format: LlmWireCustomToolFormat.Grammar(grammar)
    )
    if (tool.name != "emit_word" || grammar.definition != "[a-z]+") { return 1 }
    let formats = [LlmWireCustomToolFormatKind.Text, LlmWireCustomToolFormatKind.Regex]
    let profile = match (openAiResponsesModelProfile("demo-model", capabilities: LlmWireCapabilities(
        tools: LlmWireToolCapabilities(enabled: true, customFormats: formats)))) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(_) => return 1
    }
    let codec = match (openAiResponsesCodec(profile)) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(_) => return 1
    }
    let transcript = LlmWireTranscript(LlmWireInitialContext(tools: [LlmWireToolDeclaration(LlmWireToolDefinition.Custom(tool))]), items: [
        LlmWireInputItem.Message(LlmWireMessage(LlmWireRole.User, [LlmWireBlock.Text(LlmWireTextBlock("emit a word"))]))
    ])
    let prepared = match (codec.encodeRequest(LlmWireRequest("demo-model", transcript))) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(_) => return 1
    }
    let body = match (prepared.materialize()) {
        case LlmWireResult.Ok(value) => String.fromUtf8(value.body)
        case LlmWireResult.Err(_) => return 1
    }
    if (!body.contains("\"type\":\"custom\"") || !body.contains("\"syntax\":\"regex\"")) { return 1 }
    let snapshot = match (transcript.snapshot()) { case LlmWireResult.Ok(value) => value; case _ => return 1 }
    let restored = match (LlmWireTranscript.restore(snapshot)) { case LlmWireResult.Ok(value) => value; case _ => return 1 }
    let active = match (restored.effectiveTools) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(_) => return 1
    }
    if (active[0].kind != LlmWireToolKind.Custom) { return 1 }
    0
}
