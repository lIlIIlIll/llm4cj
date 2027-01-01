package llm4cj

import std.unittest.*
import std.unittest.testmacro.*

@Test
class WireResultContractTests {
    @TestCase
    func operationErrorsAreDistinctFromProviderFailures() {
        expectWireError("llm.model_missing", openAiChatModelProfile(" "))
        let profile = testWireValue(openAiChatModelProfile("model"))
        expectWireError("llm.model_profile_dialect_mismatch", anthropicMessagesCodec(profile))
        let codec = testWireValue(openAiChatCodec(profile))
        expectWireError("llm.websocket_dialect_unsupported", codec.newResponsesWebSocketSession())
        for (result in [codec.decodeResponse("{"), codec.decodeResponse(LlmWireHttpResponse(200, [], "{".toArray()))]) {
            match (result) {
                case LlmWireResult.Err(error) =>
                    @Expect(error.code, "llm.json_invalid")
                    @Expect(error.phase, Some(LlmTransportPhase.WireDecode))
                    @Expect(error.dialectId, "openai.chat.v1")
                case _ => @Fail("malformed response was accepted")
            }
        }
        match (codec.decodeResponse(#"{"error":{"message":"slow down","type":"rate_limit"}}"#)) {
            case LlmWireResult.Ok(LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(failure))) =>
                @Expect(failure.message, "slow down")
            case _ => @Fail("a valid provider failure is a wire outcome")
        }
    }

    @TestCase
    func rejectedBuilderEditsLeaveThePriorRequestIntact() {
        let codec = testWireValue(openAiChatCodec(testWireValue(openAiChatModelProfile("model"))))
        let builder = testWireValue(codec.newRequestBuilder())
        testWireValue(builder.setMaxOutputTokens(Some(10)))
        testWireValue(builder.appendMessage(LlmWireMessage(LlmWireRole.User, [LlmWireBlock.Text(LlmWireTextBlock("hello"))])))
        expectWireError("llm.initial_context_already_started", builder.setTranscript(LlmWireTranscript()))
        expectWireError("llm.max_output_tokens_invalid", builder.setMaxOutputTokens(Some(0)))
        match (builder.appendMessage(LlmWireMessage(LlmWireRole.User, []))) {
            case LlmWireResult.Err(error) =>
                @Expect(error.code, "llm.message_empty")
                @Expect(error.phase, Some(LlmTransportPhase.Encode))
                @Expect(error.inputItemIndex, 1)
                @Expect(error.dialectId, "openai.chat.v1")
            case _ => @Fail("empty message was accepted")
        }
        let request = testWireValue(builder.build())
        @Expect(request.transcript.items.size, 1)
        @Expect(request.maxOutputTokens, Some(10))
        let body = testWireValue(testWireValue(codec.encodeRequest(request)).materialize()).body
        @Expect(String.fromUtf8(body).contains("hello"), true)
    }

    @TestCase
    func failedProjectionAndReplayReturnErrors() {
        let history = LlmWireTranscript(items: [LlmWireInputItem.ToolActivation(LlmWireToolDefinitionIdentity("absent"))])
        expectWireError("llm.tool_reference_unknown", history.effectiveTools)
        expectWireError("llm.json_invalid", LlmWireNativeReplayBlock.restore("{"))
        let reply = LlmWireReply(blocks: [LlmWireOutputBlock.Refusal(LlmWireRefusalBlock("no"))])
        expectWireError("llm.continuation_projection_lossy", reply.toContinuationInput())
        expectWireError("llm.continuation_projection_lossy", reply.toContinuationInput(0))
    }

    @TestCase
    func oversizedNativeSnapshotCannotEscapeTheResultChannel() {
        let codec = testWireValue(anthropicMessagesCodec(testWireValue(anthropicMessagesModelProfile("model"))))
        // The reply fits; the replay envelope also retains a display copy of the thinking text.
        let text = String.fromUtf8(Array<Byte>(4194304, repeat: b'x'))
        let body = #"{"content":[{"type":"thinking","signature":"sig","thinking":""# + text +
            #""}],"stop_reason":"end_turn","usage":{}}"#
        match (testWireValue(codec.decodeResponse(body))) {
            case LlmWireResponseState.Terminal(LlmWireTerminal.Completed(reply)) =>
                match (reply.blocks[0]) {
                    case LlmWireOutputBlock.NativeReplay(value) => expectWireError("llm.json_invalid", value.snapshot())
                    case _ => @Fail("expected a native thinking block")
                }
            case _ => @Fail("the response itself fits the input budget")
        }
    }

    @TestCase
    func rejectedWebSocketPreparationDoesNotReplaceActiveResponse() {
        let session = testWireValue(codexTestCodec().newResponsesWebSocketSession())
        let request = codexRequest("model", [codexText("hello")])
        expectWireError("llm.model_profile_mismatch", session.prepare(codexRequest("wrong-model", [codexText("hello")])))
        let frame = testWireValue(session.prepare(request))
        @Expect(String.fromUtf8(frame.body).contains("response.create"), true)
        expectWireError("llm.websocket_response_active", session.prepare(request))
        match (session.cancel()) {
            case LlmWireResult.Ok(LlmWireTerminal.Cancelled(_)) => ()
            case _ => @Fail("active session was not cancellable")
        }
    }
}
