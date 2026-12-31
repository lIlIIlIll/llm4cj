package llm4cj

import std.unittest.*
import std.unittest.testmacro.*

@Test
class RetryStreamRegressionTests {
    @TestCase
    func httpRetryDateUsesCurrentTimeUnlessExplicitlySupplied() {
        let codec = openAiChatCodec(openAiChatModelProfile("test"))
        let headers = [LlmWireHeader("Retry-After", "Sun, 06 Nov 1994 08:49:37 GMT")]
        let response = LlmWireHttpResponse(429, headers, [])
        match (streamRegressionValue(codec.decodeResponse(response))) {
            case LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(failure)) =>
                @Expect(failure.retryAfterMillis, Some(0))
            case _ => @Fail("HTTP 429 must be a failure")
        }
        match (streamRegressionValue(codec.decodeResponse(response, nowEpochMillis: 0))) {
            case LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(failure)) =>
                @Expect(failure.retryAfterMillis, Some(784111777000))
            case _ => @Fail("explicit epoch must be respected")
        }
        let decoder = streamRegressionValue(codec.newHttpStreamDecoder(429, headers: headers))
        match (streamRegressionValue(decoder.finish()).terminal) {
            case Some(LlmWireTerminal.ProviderFailed(failure)) => @Expect(failure.retryAfterMillis, Some(0))
            case _ => @Fail("missing HTTP failure")
        }
    }

    @TestCase
    func httpFailureSurvivesCancelAndUsesLargestValidRetry() {
        let codec = openAiChatCodec(openAiChatModelProfile("test"))
        let headers = [LlmWireHeader("retry-after", "bad"), LlmWireHeader("Retry-After", "1"),
            LlmWireHeader("RETRY-AFTER", "Sun, 06 Nov 1994 08:49:40 GMT"), LlmWireHeader("retry-after", "2"),
            LlmWireHeader("retry-after", "invalid"), LlmWireHeader("x-request-id", "request")]
        let now: Int64 = 784111777000
        let body = #"{"error":{"message":"slow","type":"rate_limit"}}"#
        match (streamRegressionValue(codec.decodeResponse(LlmWireHttpResponse(429, headers, body.toArray()), nowEpochMillis: now))) {
            case LlmWireResponseState.Terminal(LlmWireTerminal.ProviderFailed(failure)) =>
                @Expect(failure.retryAfterMillis, Some(3000))
            case _ => @Fail("missing fixed HTTP failure")
        }
        let decoder = streamRegressionValue(codec.newHttpStreamDecoder(429, headers: headers, nowEpochMillis: now))
        let _ = streamRegressionValue(decoder.push(body))
        let first = streamRegressionValue(decoder.finish()).terminal.getOrThrow()
        for (terminal in [first, streamRegressionValue(decoder.cancel()), streamRegressionValue(decoder.cancel())]) {
            match (terminal) {
                case LlmWireTerminal.ProviderFailed(failure) =>
                    @Expect(failure.httpStatus, Some(429))
                    @Expect(failure.providerRequestId, "request")
                    @Expect(failure.retryAfterMillis, Some(3000))
                    @Expect(failure.message, "slow")
                case _ => @Fail("cancel replaced the HTTP failure")
            }
        }
        @Expect(decoder.finish().isOk(), false)
        @Expect(decoder.push(body).isOk(), false)
        let early = streamRegressionValue(codec.newHttpStreamDecoder(429))
        for (_ in 0..2) {
            match (streamRegressionValue(early.cancel())) {
                case LlmWireTerminal.Cancelled(_) => @Expect(early.finish().isOk(), false)
                case _ => @Fail("cancel before finish must remain cancelled")
            }
        }
    }

    @TestCase
    func retryDecimalThresholdAndSaturatedSuffixRemainStrict() {
        for ((text, expected) in [
            ("9223372036854775799", 9223372036854775799),
            ("9223372036854775800", 9223372036854775800),
            ("9223372036854775806", 9223372036854775806),
            ("9223372036854775807", Int64.Max),
            ("9223372036854775808", Int64.Max),
            ("92233720368547758080", Int64.Max),
            ("92233720368547758087", Int64.Max),
            ("92233720368547758089", Int64.Max)
        ]) {
            @Expect(parseSseRetryMillis(text), Some(expected))
            @Expect(parseRetryAfterMillis(text, 0), Some(Int64.Max))
            for (suffix in ["/", ":", "x", "+", "-", "x0", "/9", ":0"]) {
                @Expect(parseSseRetryMillis(text + suffix).isNone(), true)
                @Expect(parseRetryAfterMillis(text + suffix, 0).isNone(), true)
            }
        }
        @Expect(parseSseRetryMillis("00000000000000000000000000000001"), Some(1))
        let decoder = SseDecoder()
        let events = streamRegressionValue(decoder.push("retry: 9\ndata: first\n\nretry: 92233720368547758080/\ndata: second\n\nretry: 92233720368547758087:\ndata: third\n\n".toArray()))
        @Expect(events.size, 3)
        for (entry in events) { @Expect(entry.retryMillis, Some(9)) }
    }

    @TestCase
    func retryOverflowStillValidatesEveryDigit() {
        for (valid in ["9223372036854775807", "9223372036854775808", "999999999999999999999999999999999999"]) {
            @Expect(parseSseRetryMillis(valid), Some(Int64.Max)); @Expect(parseRetryAfterMillis(valid, 0), Some(Int64.Max))
            for (invalid in ["x" + valid, valid + "x", valid + "x0", "+" + valid, "-" + valid, valid + ".0"]) {
                @Expect(parseSseRetryMillis(invalid).isNone(), true); @Expect(parseRetryAfterMillis(invalid, 0).isNone(), true)
            }
        }
        for (invalid in ["", "+1", "-1", "1x2", " 1", "1 ", "\t1", "１"]) { @Expect(parseSseRetryMillis(invalid).isNone(), true) }
        @Expect(parseSseRetryMillis("0"), Some(0)); @Expect(parseRetryAfterMillis(" 1 ", 0), Some(1000))
        let decoder = SseDecoder()
        let events = streamRegressionValue(decoder.push("retry: 7\ndata: first\n\nretry: 9223372036854775808x\ndata: second\n\n".toArray()))
        @Expect(events.size, 2); @Expect(events[0].retryMillis, Some(7)); @Expect(events[1].retryMillis, Some(7))
    }
}
