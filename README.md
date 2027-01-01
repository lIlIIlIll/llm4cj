# llm4cj

[![Tests passing](https://github.com/lIlIIlIll/llm4cj/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/lIlIIlIll/llm4cj/actions/workflows/ci.yml)
[![Coverage](https://codecov.io/gh/lIlIIlIll/llm4cj/branch/main/graph/badge.svg)](https://codecov.io/gh/lIlIIlIll/llm4cj)
[![Release](https://img.shields.io/github/v/release/lIlIIlIll/llm4cj)](https://github.com/lIlIIlIll/llm4cj/releases)
[![Cangjie](https://img.shields.io/badge/Cangjie-%3E%3D%201.1.0-f25c2a)](https://cangjie-lang.cn/)
[![License](https://img.shields.io/github/license/lIlIIlIll/llm4cj)](LICENSE)

`llm4cj` 是仓颉的 LLM wire codec 与有界流式传输基础库。它把统一请求映射到明确的协议和 provider dialect，并把固定响应或增量 SSE 事件还原为统一、可验证的状态。

当前成熟度是 **Beta**：适合已经固定 endpoint、dialect、model capability 并拥有回归样本的集成。它不承诺任意 “OpenAI-compatible” 或 “Anthropic-compatible” endpoint 都可直接替换。

本库不管理 API key、endpoint、HTTP client、retry policy、model catalog 或 agent loop。应用负责网络与策略；`llm4cj` 只负责协议边界。

## 快速开始

`v0.3.0` 开发版要求 Cangjie `>= 1.1.0`，包含[相对 v0.2 的不兼容变更](docs/migrating-from-v0.2.md)。`LlmWireJson` 已切换到随包分发的 [Oros JSON](https://github.com/lIlIIlIll/oros/tree/80f3672163febec4314ac1713a42d0351e4343a3/src/core/src/json)，无需另装 JSON 库。本示例使用 RC1 之后的 `LlmWireResult` 接口，请使用相邻源码目录；[RC1 示例](https://github.com/lIlIIlIll/llm4cj/tree/v0.3.0-rc1) 仅适用于旧接口：

```toml
[dependencies]
llm4cj = { path = "../llm4cj" }
```

下面的完整程序完全离线。它从推荐的 Responses dialect 开始，编码请求、解码成功终态并打印文本。

```cj
package llm4cj_external_consumer

import llm4cj.*
import std.convert.*

func messageItems(messages: Array<LlmWireMessage>): Array<LlmWireInputItem> {
    messages.map({message: LlmWireMessage => LlmWireInputItem.Message(message)})
}

main(): Int64 {
    let profile = match (openAiResponsesModelProfile("demo-model")) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(_) => return 1
    }
    let codec = match (openAiResponsesCodec(profile)) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(_) => return 1
    }
    let request = LlmWireRequest("demo-model", LlmWireTranscript(LlmWireInitialContext(), items: messageItems([LlmWireMessage(
            LlmWireRole.User,
            [LlmWireBlock.Text(LlmWireTextBlock("你好"))]
        )])))
    let prepared = match (codec.encodeRequest(request)) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(_) => return 1
    }
    let payload = match (prepared.materialize()) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(_) => return 1
    }
    if (!String.fromUtf8(payload.body).contains("demo-model")) { return 1 }

    let state = match (codec.decodeResponse(LlmWireHttpResponse(
        200, [LlmWireHeader("x-request-id", "req_demo")],
        "{\"id\":\"resp_demo\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"你好，仓颉！\"}]}],\"usage\":{}}".toArray()
    ))) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(_) => return 1
    }
    match (state) {
        case LlmWireResponseState.Terminal(LlmWireTerminal.Completed(reply)) =>
            for (block in reply.blocks) {
                match (block) {
                    case LlmWireOutputBlock.Text(text) => println(text.text)
                    case _ => ()
                }
            }
            0
        case _ => 1
    }
}
```

输出：

```text
你好，仓颉！
```

## 设计要点

- `LlmWireCodec` 同时绑定 protocol、dialect、model capabilities 和 provider 名称；请求始终严格校验，避免只看 envelope 就猜 provider 语义。
- 请求只保存不可变的 `LlmWireTranscript`：初始 instruction/工具池和按时序排列的 message、指令更新、工具声明、激活、撤销。有效工具集合由顺序重放派生。是否启用 streaming 由 `encodeRequest(..., streaming: true)` 决定。
- thinking 默认是 `ProviderDefault`，不会主动发送字段；显式能力若未声明或 dialect 无法表达，会直接报错。
- global terminal 区分 `Completed`、`ProviderFailed` 与 `Cancelled`；每个 choice 再区分 completed、incomplete 和 refused，避免把生成截断或拒绝误当成传输失败。
- Messages 的已知 `thinking` 与 `redacted_thinking` 以 dialect-bound native state 完整保存，只能在同一 dialect 中回放；未知语义 block 返回 `Unsupported`，不会伪装成成功结果。
- public stream decoder 直接接收网络字节，统一拥有 UTF-8、SSE framing、协议状态机和 canonical assembler；底层 SSE 支持 CR、LF、CRLF、BOM、空 `data`、持久 `id`/`retry`、完整事件限额和 EOF 丢弃未结束事件。
- tool arguments 区分完整对象、非法 JSON、非法 shape 与流式 partial；只有完整 JSON object 能进入成功终态或 continuation。严格校验还拒绝孤立、重复、未来匹配、不完整批次，以及 pending call 后的普通对话。
- canonical message 不允许为空；工具结果 turn 必须先用 ToolResult 完整闭合当前 pending calls，随后可以添加普通内容；未闭合时混入内容或在普通内容后放结果会被拒绝。ToolResult content 是有序的 text 或 image 列表，Kimi 当前验证契约只允许一个 text part。ToolCall name 与工具定义使用同一语法。
- Responses 流维护 `item_id` 到 `call_id`/name 的状态映射；DeepSeek Chat 与 Kimi 将 provider-native `reasoning_content` 与同一 assistant message 的 text/tool calls 一起回放。
- Responses 的 `messageSpans` 保留相邻 assistant message 的边界和 phase，贯通 continuation 与 transcript snapshot。OpenAI wire phase 使用 `commentary`、`final_answer` 或缺失值。
- `LlmWireJson.string/array` 与 parse/number/object 一样返回 `LlmWireResult`，构造过程受 8 MiB 与 256 层限制。工具 schema 的 integer 与 enum 使用精确 JSON 值语义。

内置八个 dialect：`openai.responses.v1`、`openai.codex.responses.v1`、`openai.chat.v1`、`anthropic.messages.v1`、`deepseek.responses.v1`、`deepseek.chat.v1`、`deepseek.messages.v1` 与 `kimi.chat.v1`。稳定包通过对应的 model-profile/codec 工厂创建 codec。Codex 订阅的 SIWC 登录、模型目录及 SSE/WS 连续对话见[原生示例](docs/codex-subscription.md)。自定义声明式 dialect、cache pre-warm、custom tool 和 grammar 位于 `llm4cj.experimental`，不享有 v0.3.0 稳定兼容承诺。model 是否真正支持 thinking、tools 或 structured output，仍应由调用方提供 capability。

动态输入还需要绑定具体 model、endpoint、dialect 和契约版本的 endpoint profile。Responses 使用 `additional_tools`，Anthropic 使用预声明池的 `tool_addition`/`tool_removal` 引用，Kimi 使用 `system.tools`；缺少能力时编码前失败。库保证已有输入片段及顺序保持稳定；真实缓存命中和收益尚未验证，见[有序 transcript](docs/ordered-transcript.md)及[缓存实验](docs/cache-experiments.md)。

## 文档

- [安装与首个程序](docs/getting-started.md)
- [实验 API](docs/experimental.md)
- [协议与 dialect](docs/choosing-a-protocol.md)
- [接入 Codex 订阅](docs/codex-subscription.md)
- [请求与响应](docs/requests-and-replies.md)
- [有序 transcript 与动态上下文](docs/ordered-transcript.md)
- [安全分支与 choice 续接](docs/transcript-branching.md)
- [从 v0.2 迁移与 Axyndra 消费契约](docs/migrating-from-v0.2.md)
- [缓存实验与证据边界](docs/cache-experiments.md)
- [流式与传输](docs/streaming-and-transport.md)
- [Tools、thinking 与 structured output](docs/tools-thinking-and-structured-output.md)
- [错误与限制](docs/errors-and-limits.md)
- [从 v0.1 迁移](docs/migrating-from-v0.1.md)
- [API reference](docs/api-reference.md)
- [架构](docs/architecture.md)
- [测试与发布](docs/testing-and-releasing.md)

贡献前运行 `scripts/check.sh`。安全问题请按 [SECURITY.md](SECURITY.md) 私下报告。本项目使用 [Apache-2.0](LICENSE)。
