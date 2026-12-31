# 测试与发布

本地完整门禁：

```sh
scripts/check.sh
scripts/coverage.sh
scripts/check_contract.py
scripts/check_api_compat.py
scripts/benchmark_streaming.sh
```

SDK 1.2.0 默认优化下的 consumer/probe 编译已复现 bundled LLVM `llc -O2` 崩溃：失败发生在 yjson 的 X86 DAG instruction selection；保存的失败 IR 在默认与无限 stack 下均失败。上游 [yjson CI](https://github.com/lIlIIlIll/yjson/blob/0f2071a0ad59ad43a369abe51abaceaf873f0c63/.github/workflows/ci.yml) 与 [ci_job.sh](https://github.com/lIlIIlIll/yjson/blob/0f2071a0ad59ad43a369abe51abaceaf873f0c63/scripts/ci_job.sh) 对这类入口采用显式 `-O1` workaround。

`verify (stable-latest)` 与受保护 Provider Smoke 的 probe build 显式设置 `LLM4CJ_CONSUMER_COMPILE_OPTION=-O1`。consumer/probe wrapper 在入口项目的临时 manifest 写入 `override-compile-option`，它影响**整个入口项目及全部依赖**，并在成功或失败退出时恢复原 manifest。文档程序、fixture probe、缓存 probe 及 benchmark 的 build/check/run 使用同一作用域；缓存实验记录实际生效选项。minimum job 不设置此变量；核心库自己的 check/build/test 与 coverage 继续使用默认优化。workaround profile 通过不能称为默认优化 consumer profile 通过；它不改变协议、工具链/依赖版本、测试数量或覆盖率门槛。配置 Provider Smoke 的编译选项不表示本候选已运行真实 smoke。

需要复现该明确资格范围时使用：

```sh
LLM4CJ_CONSUMER_COMPILE_OPTION=-O1 scripts/check.sh
```

CI required contexts 固定为：

- `verify (minimum-1.1.0)`；
- `verify (stable-latest)`；
- `coverage`；
- `contract`；
- `pr-metadata`。

PR body 必须恰好声明一条 `Risk: routine` 或 `Risk: high`。高风险 PR 关联本仓库 open issue，并由有写权限的成员对当前完整 head SHA 留下 `/land <sha>`；新 push 使旧确认失效。重复风险声明会失败，即使两条内容相同。

nightly 是定时 advisory，不阻塞发布。provider smoke 是手动 workflow，只能从受保护 `main` 当前 SHA 运行，并绑定 `provider-smoke` GitHub Environment；输入 SHA 必须等于 workflow 的 trusted `github.sha`。secret-bearing job 不 checkout 任意 candidate。每个响应会通过 public codec 解码，artifact 只保留 provider、dialect、状态和 HTTP status，不写出 key、request body 或原始 response body。

`scripts/check.sh` 还会在临时目录中以外部 cjpm consumer 导入稳定 `llm4cj`、`llm4cj.experimental` 及 transcript 消费程序。这证明包边界在已记录的编译选项下对真实依赖方可用；实验 consumer 的成功只证明可构建和可运行，不把实验声明纳入稳定兼容承诺。

覆盖率门槛是 project line 90%、project branch 80%、patch line 95%、patch branch 85%。patch branch 门槛高于 project branch，同时为 cjcov/gcov 计入的整数溢出、数组边界和异常处理等编译器生成分支保留余量。patch gate 从 cjcov 保留的 `.gcov` 文件取得可插桩行集合；任一新增可执行行缺少 LCOV `DA:` record 都会直接失败，不能通过缩小分母获得假绿。

`scripts/check_api_compat.py` 从规范稳定 `vX.Y.Z` 标签中选择数值最高的历史基线。仅当根包生产源码和 manifest 与 HEAD 字节一致时，排除 peeled commit 等于 HEAD 的 candidate 标签；脏工作树的同版本变更仍与已发布标签比较。标签版本必须与其 manifest 一致，无历史基线时失败。shape 变化必须伴随 SemVer breaking bump；同时更新当前快照不能绕过检查。报告在成功和失败时均包含 baselineTag、baselineCommit、candidateCommit、candidateTag、candidateSourceDirty；无法选定的字段为 null。

API shape 是可审查的词法子集：包括 public class/struct/enum/interface 头及注解、enum cases、显式 public 成员及接口隐式公开成员，保留修饰符、泛型/where、参数名/类型/命名标记/默认值、返回类型和 property get/set。实现体与注释不参与 shape。未验证 macro 展开、条件编译语义、extend、type alias、主构造器、隐式生成成员、modal/FFI 特殊语法及插值表达式解析，不能将该 gate 当作编译器 AST 或完整 ABI 检查。更新可读快照后运行正常检查：

```sh
python3 scripts/check_contract.py --write-api-shape
python3 scripts/check_contract.py
```

`scripts/check.sh` 调用 `python3 scripts/check_fixtures.py`，覆盖八个命名 dialect。`fixtures/manifest.json` 保存来源、场景、dialect 和独立手写 oracle；fixed 与 stream 分别对照完整 oracle 后，再比较两条路径，随后核对 continuation、适用的 snapshot version、restore 与 encode。流式样本覆盖整包、1/3/7 字节分片、CRLF 与尾 CR。oracle 必须按来源审阅后手工更新，没有自动接受当前输出的更新命令；来源和离线回归不代表 live provider 已运行。

同一 manifest 的 `public_checks` 注册 schema、structured output、显式缓存、音频、transcript 分支及请求能力报告 fixture，全部纳入精确 fixture digest。`check-cache` 固定调用 `scripts/check_cache_fixtures.py` 并复用刚构建的公共 probe；20 个缓存场景各自比较 direct、restore、builder 与独立完整 oracle，共 60 次比较，再核对路径一致性。`check-transcript-branches` 固定调用 `scripts/check_transcript_branch_fixtures.py`，比较三个原生 dialect 的 9 份完整请求与 headers，以及 prefix snapshot、还原结果和源数据不变性。`check-capabilities` 通过同一个公共 probe 比较手写报告 oracle、重复检查顺序、静态拒绝和 materialize 的 resolver/时钟边界。runner 不接受任意命令或脚本路径。

正式版使用 `vX.Y.Z`，候选版使用 `vX.Y.Z-rcN`（N 为从 1 开始、无前导零的整数）。CJPM 的包版本均为 `X.Y.Z`。候选版按完整标签验证安装，在 GitHub 标为预发布，不改变 Latest，也不作为后续 API 兼容性基线。

从受保护的 `main` 手动运行 `Release` workflow，填写指向本次 `main` 提交的现有 tag。工作流只检出该提交，运行门禁前核对 tag 指向，发布前再次确认远端 tag 未变化。`provider_smoke_run_id` 可选：

- 留空：无需 `PROVIDER_SMOKE_CONFIG`，不下载真实 API 证据。`release-manifest.json` 中 `providerSmoke.status` 为 `skipped`，产物数为 0，`gates` 不列入 `provider smoke`。
- 填写：先在受保护的 `main` 上运行 Provider Smoke。Release 验证 run 来自 `provider-smoke.yml`、事件为 `workflow_dispatch`、分支为 `main`、head SHA 与 tag 一致、状态为成功，并核对六份产物的来源、摘要和结果。验证失败阻止发布，不回退到跳过。成功时记录 `passed`、run ID、workflow ID、路径和产物摘要。

两种方式都运行候选检查、覆盖率和依赖校验，并分别从候选 commit 和远端 tag 安装稳定包、实验包及 transcript 消费程序。稳定 API 与最新发布 tag 比较，实验包不纳入稳定 API 兼容承诺。GitHub Release 上传 `api-compatibility.json`、`release-manifest.json` 与 `SHA256SUMS`。同名 Release 已存在时发布失败，不覆盖原有证据。

手动 Provider Smoke 会在受保护 main 上构建 `support/provider_probe`，通过公共 `encodeRequest` 生成 streaming body，再把真实 `text/event-stream` 的网络分片直接交给公共 byte stream decoder。secret 只提供 endpoint、model 与认证 header；预制 raw body 不再是被测试对象。`scripts/check_provider_smoke_security.py` 由普通 CI 执行，防止 workflow 重新 checkout `inputs.candidate_sha` 或移除 main/Environment 限制。

v0.3.0 的 transcript fixture 与性质用例覆盖时序工具视图、原生追加位置、snapshot/version、数组/schema 冻结、非法插入点、能力准入、native replay 顺序、unknown/zero usage 及失败前 usage。API baseline 和全部 consumer 必须使用新输入；读取规范 version 1 transcript 不恢复缺失语义，也不为旧请求重载提供兼容通道。

动态路径的缓存实验是独立证据。运行方法和当前 not-run 状态见[缓存实验](cache-experiments.md)。provider smoke 通过不等于缓存收益证明；仅有离线布局回归也不能把 W6 的 live 项标成通过。Axyndra 迁移、固定远端 commit/tag consumer 与发布仍需各自实跑，本仓库本地 external consumer 通过只能证明本地契约可集成。所有检查结果应绑定实际源码 commit，当前状态见[实施与证据](issue-27-implementation.md)。
