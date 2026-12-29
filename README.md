# TencentDB Agent Memory × DeepSeek Harness 本地实践

> 个人技术研究 / 开源项目实践 · 2026-12  
> 已脱敏：不包含密钥、账号、本机路径或私人数据。非官方项目，非生产部署。

参考版本：TencentDB Agent Memory 2.0.4（2026-11 快照）、DSH Desktop `0.2.2-rc.5`。  
项目归属：[TencentDB Agent Memory](https://github.com/TencentCloud/TencentDB-Agent-Memory)；客户端：[DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)。

---

## TL;DR

我把腾讯云开源的团队级 Agent 记忆系统 **TencentDB Agent Memory** 部署到本地，并把它接入了 **DeepSeek Harness**，完整验证了：

- **部署**：MemoryCore、MemoryProxy、MemoryHub（Panel + Knowledge）三件套 + 本地 Docker 环境；
- **接入**：DSH 通过本地 Proxy 发起会话，完成 `ask_user_question` 会话初始化、上下文注入、L0→L1→L2→L3 记忆抽取与跨会话召回；
- **源码**：沿写链路（`handleConversationAdd` → 异步流水线 → `extractL1Memories`）和读链路（L3/L2 自动注入 + L0/L1 工具召回 + FTS/BM25 + RRF）阅读了 Core/Proxy 的关键代码；
- **评测**：在单次真实会话中观察到 L0 重复写入、L1 JSON 截断导致 `parse_fail` 但 checkpoint 继续前进等问题，并设计了 A/B 评测与安全治理清单。

最终一次本地验证的数据为：**L0=19、L1=2、L2=1、L3=1**。这是一次工程验收，不是规模化效果实验；我**没有**把官方 benchmark 数字当成自己的结果。

---

## 1. 背景与目标

TencentDB Agent Memory 不是“聊天记录向量库”，而是把 Agent 工作沉淀为四类可复用资产：

- **Chat Memory**：L0 原始对话 → L1 原子记忆 → L2 场景摘要 → L3 团队画像；
- **Skill**：版本化、可执行的流程经验；
- **Wiki**：带链接关系的结构化知识页；
- **CodeGraph**：代码符号、调用与影响面图谱。

它想解决的不只是“检索到相关内容”，还包括：**这条记忆归谁、是否最新、应该装配给哪个 Agent、谁有权限使用**。

我的目标是跑通一条真实链路，而不是停留在读文档：

1. 从零把系统跑起来；
2. 让 DSH 真实请求经过 MemoryProxy；
3. 看到 L0–L3 数据生成，并验证召回；
4. 读源码解释“为什么这么设计”，找出真实问题。

---

## 2. 我做了什么

### 2.1 本地部署与自动化

- 在 Windows + Docker Desktop/WSL2 环境部署 MemoryCore、MemoryProxy、MemoryHub（Panel + Knowledge）服务，打通端口、健康检查、管理员初始化与数据卷。
- 用 **PowerShell** 实现了官方 Bash 启动脚本的 Windows 版本：参数化 `.env`、自动生成 Core/Proxy 配置、等待服务健康、初始化管理员并验证 key。
- 处理了本机 Docker 镜像拉取网络、容器代理、命名管道权限等问题；排查过程覆盖端口、容器状态、日志与 API 探活。
- 为 Proxy 增加了 **DSH 专用 Anthropic 上游**（`upstream.agents.dsh`），并验证了服务启动后的端到端转发。
- 为三件套增加了 `unless-stopped` 自动重启策略，并同步到部署脚本；实验完成后关闭了登录自启，保留数据与可恢复脚本。

### 2.2 接入 DeepSeek Harness

- 在 DSH 中配置 **DeepSeek (deepseek-official)** 的 API-key provider，指向本地 Proxy 的 `/dsh/<space>` 路径（不添加 `/v1`），API Key 使用 Memory 业务用户的 `sk-mem-*`，而不是上游 DeepSeek API Key。
- 在 Proxy 中配置 DSH 专属上游，由 Proxy 负责鉴权、会话初始化、记忆注入和上游 DeepSeek API Key 的注入。
- 验证了：
  - 首次请求弹出 `ask_user_question` 表单（Team / Agent / Task）；
  - 会话初始化后，Proxy 注入 L3 画像、L2 场景索引和 Memory 工具指南；
  - L1/L0 通过只读 memory-bridge 按需召回，而不是每轮自动注入；
  - DSH 新会话与普通 DeepSeek 账号会话可切换；已发送过请求的会话保留自身模型；
  - 实验结束后恢复 DSH 到普通账号模式，不残留 Proxy 配置。

### 2.3 源码阅读

**写链路：**

- `MemoryCore/src/gateway/v2-router.ts`：`/v3/conversation/add` 入口、`handleConversationAdd`、L0 写入与 `notifyPipeline`；
- `MemoryCore/src/gateway/server.ts`：流水线管理器、TimerScanner、PipelineWorker 的启动与接线；
- `MemoryCore/src/utils/stateful-pipeline-manager.ts`：阈值/空闲触发；
- `MemoryCore/src/core/record/l1-extractor.ts`：L1 抽取、LLM JSON 解析与失败原因分类；
- 观察到 L1 的 `promptMode=code`、抽取输入分组、checkpoint 推进等行为。

**读链路：**

- `MemoryProxy/src/injection/`：`TdaiProfileMemoryInjector`（L3 全文 + L2 索引 + 工具指南）、`TdaiToolsInjector`（静态 `<tdai_memory_tools>`）；
- 发现旧的 `TdaiL1RecallInjector` 已下线，`recallL1` 配置不再注册——L1 改为按需工具召回；
- `MemoryProxy/src/memory/memory-bridge.ts`：只读白名单与身份/鉴权注入；
- `MemoryCore/src/gateway/v2-router.ts`：`handleAtomicSearch`，L1 召回按 agent 维度、跨 session；
- `MemoryCore/src/core/tools/l1-candidate-recall.ts`：native BM25 / native hybrid / FTS ∥ vector + RRF（`k=60`）；
- 当前本地部署未启用 embedding，实际走 FTS5/BM25 单路；现场查询验证了候选排序。

### 2.4 评测与问题定位

单次真实会话的全链路观测与问题分析见下文。详细实验记录、部署脚本与原始日志为内部版本，不在本仓库公开。

---

## 3. 架构与数据流

```mermaid
flowchart LR
    DSH[DeepSeek Harness Desktop] -->|Anthropic /dsh/&lt;space&gt;| Proxy[MemoryProxy :8096]
    Proxy -->|Bearer + service-id| Core[MemoryCore :8420]
    Proxy -->|注入后的请求| DeepSeek[DeepSeek API]
    Core --> DB[(SQLite: L0-L3 / 元数据)]
    Hub[MemoryHub: Panel 8125 + Knowledge 8424] --> Core
    Core --> Worker[Pipeline Worker]
    Worker -->|L1 → L2 → L3| DB
    Proxy -->|只读 memory-bridge| Core
```

一次对话的写入路径：

```text
DSH → Proxy 回写 L0 → /v3/conversation/add
    → Core 追加 L0 → notifyPipeline → 阈值/定时触发
    → PipelineWorker → extractL1Memories → 解析 + 去重 → L1
    → L2 场景 → L3 团队画像
```

读路径：

```text
自动注入：L3 全文 + L2 场景索引 + Memory 工具说明（system，缓存友好）
按需召回：Agent → curl memory-bridge/atomic/search
          → Core handleAtomicSearch → FTS/BM25（本地）/ hybrid+RRF（设计上）
          → 结果作为工具输出进入对话
```

---

## 4. 本地验证结果

> 单用户、单 Agent、单 Task 的一次本地实验；不能代表生产负载或统计显著性。

| 观测项 | 结果 |
|---|---|
| 服务健康 | Core / Proxy / Panel / Knowledge 全部 HTTP 200 |
| DSH 会话初始化 | 出现 `ask_user_question` 表单，选择 Team/Agent/Task 后完成初始化 |
| 上游转发 | DSH 专用 Anthropic 上游返回 HTTP 200；流式转发成功 |
| 注入 | 运行了 Memory 工具指南、profile memory 等 hook；注入块 4 个 |
| L0 | 19 条 |
| L1 | 2 条（部署事实与部署产物） |
| L2 | 1 个场景（部署与接入验证） |
| L3 | 1 份团队画像（可验证性、备份优先、变更收敛等原则） |
| L1 抽取 | 观察到 2 次：1 次成功（2 条）、1 次 `parse_fail`（0 条） |
| 流水线健康 | 检查时 `tasksCompleted=6`、`tasksFailed=0`；但 `parse_fail` 未被算作失败 |

一些工程观测：

- 上游转发样本：forward 约 1.4–1.9s，单请求总耗时约 2.4–3.4s；
- 一次请求的 usage 中 `cache_read_input_tokens` 约 1.88 万，说明 system prompt 被缓存复用；
- L1 抽取耗时约 6.8–7.5s（含 LLM 调用与解析）；
- DSH 工具循环会造成一次用户输入触发多轮模型请求。

---

## 5. 两个真实问题

### 5.1 工具循环导致 L0 重复

**现象：** 一次 “hi” 会话的首轮 L0 中，14 条记录里有 13 条是重复的 user 消息。

**根因：**

- DSH 在一轮内进行了多轮工具调用，产生多次 HTTP 请求；
- Proxy 的 archive 阶段每次请求都回写 L0；
- Core 的 `handleConversationAdd` 逐条追加且没有幂等保护，新消息用随机 UUID 作为 id。

**影响：** 污染 L0、增加抽取 token、影响 `notifyPipeline` 基于 user 消息数的触发计数。

**建议修复：**

- 在 Proxy/协议层增加 turn/request 级幂等键，回写前校验；
- 或让 Core 的 L0 写入支持幂等键（不能只用“内容相同”去重，否则会误删用户真实的重复输入）；
- 补充 L0 重复率指标与端到端测试。

### 5.2 L1 抽取 JSON 截断导致记忆丢失

**现象：** 第二次 L1 抽取时，LLM 返回的 JSON 少了结尾的 `]`，`parse_fail`，`extracted=0`，但 checkpoint 仍前进。

**源码位置：**

- `l1-extractor.ts` 的 `parseExtractionResult` 用贪心数组匹配后 `JSON.parse`；
- `repairExtractionJson` 只处理非法 `priority` 和尾随逗号，不处理截断/缺括号；
- 抽取失败被记作“成功完成但抽取 0 条”，流水线 metrics 中 `tasksFailed=0`。

**影响：** 记忆内容可能**静默丢失**，且常规健康指标看不出。

**建议修复：**

- 对 LLM 输出做严格 schema 校验和截断恢复（或标记截断并重试）；
- `parse_fail` 时不推进 checkpoint，或进入死信/重试队列；
- 增加 `l1_parse_fail` 等可观测指标与告警；
- 提示词中要求模型输出严格 JSON，并控制输出 token 上限。

---

## 6. 评测设计

**工程验收 ≠ 效果评测。** 本次完成的是前者；要证明“记忆让 Agent 更好”，需要成对 A/B：

- **实验组**：同一 DSH、同一模型路径，带 L1/L2/L3 与工具召回；
- **对照组**：同一环境，关闭记忆注入或使用无历史的新 Agent；
- **任务**：跨会话事实召回、SOP 复用、约束遵守、冲突更新、无关任务干扰；
- **指标**：任务成功率、轮数、token、用户纠正次数、召回率/精确率、过期/冲突率、parse_fail 率、工具失败率；
- **控制**：≥20 对任务、随机顺序、独立数据、盲评；不要拿“账号路径 vs API-key 路径”做对照。

官方在 2026-05 曾自报 WideSearch、SWE-bench、AA-LCR、PersonaMem 的增益（同一 Agent 接入前后），但那是旧版本、特定客户端形态；**我未独立复现，不将其作为自己的实验结果**。

---

## 7. 技术栈

- Docker Desktop / WSL2 / 容器网络与健康检查
- PowerShell 自动化：配置生成、初始化、探活、上游路由
- DeepSeek Harness：API-key provider、`ask_user_question`、会话/模型切换
- DeepSeek API：OpenAI / Anthropic 兼容端点
- TypeScript 源码阅读与调用链分析
- SQLite / FTS5 / BM25 / RRF
- Prompt cache、上下文注入、多租户隔离与 ACL
- 测试与可观测性：健康接口、结构化日志、临时脚本与 API 探活

---

## 8. 局限

- 单次本地实验；没有生产流量、多用户、多 Agent 的规模验证；
- 未启用 embedding，检索为 FTS/BM25 单路；hybrid + RRF 仅由源码与设计验证；
- Wiki / CodeGraph / Skill 流程未完整实操；
- 未提交上游 PR，两个问题以分析、复现与修复建议的形式记录；
- 自动生成的 L2/L3 没有经过人工审核，存在过度泛化与来源追踪不足的风险。

---

## 9. 复现线索

1. 按 [TencentDB Agent Memory 官方 README](https://github.com/TencentCloud/TencentDB-Agent-Memory) 用 Docker 启动三件套与 MemoryHub；
2. 在 Panel 中创建 Team / 业务用户 / Agent / Task，保存业务用户的 `sk-mem-*`；
3. 在 L1 抽取配置中选择适合任务的 prompt 模式（工程/团队协作用 `code`）；
4. 在 DSH 中使用 **DeepSeek (deepseek-official)** 卡：
   - `baseURL = http://<proxy-host>:8096/dsh/<space>`（**不要带 `/v1`**）；
   - API Key 填业务用户的 `sk-mem-*`；
   - 在 DSH 的 `upstream.agents.dsh` 中配置 Anthropic 上游，由 Proxy 注入真正的 DeepSeek API Key；
5. 在新会话发第一条消息，按表单选择 Team / Agent / Task，观察 L0 与后续 L1/L2/L3；
6. 实验结束后可停止三件套、恢复客户端配置默认模型，保留数据卷用于复盘。

> 具体部署脚本、`.env` 示例与完整日志包含环境特定信息，未放入本 README。请勿把任何 API Key 或用户 key 提交到公开仓库。

---

## 10. 简历写法参考

**中文：**

> **TencentDB Agent Memory 开源项目实践**
> - 使用 Docker 部署 MemoryCore / MemoryProxy / MemoryHub 三件套，接入 DeepSeek Harness，完成会话初始化、上下文注入、L0–L3 记忆抽取与跨会话召回的全链路验证。
> - 阅读 MemoryCore / MemoryProxy 源码，梳理 L0 写入、异步流水线、L1 抽取与 Memory 工具召回机制；定位 L0 重复写入、L1 JSON 截断导致记忆丢失等可靠性问题，提出幂等去重与解析重试方案。
> - 设计记忆系统的 A/B 评测与安全治理清单，输出实测报告；理解 BM25/向量/RRF 混合召回、Prompt Cache 友好注入与多租户隔离设计。

**English:**

> **TencentDB Agent Memory — Open-source Project Practice**
> - Self-hosted the open-source team memory hub with Docker and integrated it with DeepSeek Harness via a local proxy; validated session initialization, context injection, L0–L3 extraction, and cross-session retrieval.
> - Traced MemoryCore/MemoryProxy TypeScript source to understand L0 writes, async pipelines, and tool-based memory recall; identified L0 duplication and malformed-JSON memory loss, and proposed idempotency and extraction-retry improvements.
> - Authored a hands-on evaluation report covering A/B experiment design, prompt-cache-aware injection, hybrid BM25/vector/RRF recall, and security/ACL risks.

面试前建议能回答：为什么不能用全历史/普通 RAG、L3/L2/L1/L0 各自的注入策略、DSH 会话初始化流程、两个问题的根因与修法、A/B 怎么设计、记忆投毒/ACL 怎么防。

---

## 11. English Summary

**What this project is:** TencentDB Agent Memory is an open-source, team-level memory hub for AI agents: L0–L3 chat memory plus Skill / Wiki / CodeGraph assets, with permissions, versioning, and client integration.

**What I did:** Deployed the three-service stack locally with Docker, integrated it with DeepSeek Harness through a local proxy, verified the L0→L3 memory lifecycle and tool-based recall, read Core/Proxy TypeScript source, and documented two concrete reliability issues (duplicate L0 writes under tool loops; L1 extraction losing memories on malformed JSON while advancing the checkpoint).

**Evidence:** In one local session, L0=19, L1=2, L2=1, L3=1; DSH requests succeeded through the DSH-specific upstream; an L1 extraction run stored 2 memories and a later run failed with `parse_fail`. This was a single-session engineering validation, not a statistical A/B evaluation.

**Status:** Personal technical research / open-source practice. Sanitized; no credentials, accounts, local paths, or private data are included. Not affiliated with or endorsed by Tencent Cloud.

---

## 12. 声明

- TencentDB Agent Memory 及相关名称、代码版权归其开源作者/腾讯云所有；该项目以 **MIT** 许可证开源（见其仓库 LICENSE）；
- 本文档不包含该项目源代码副本，仅记录个人学习、部署、源码分析与评测实践，**不代表官方**，也不构成生产使用建议；
- 文中不包含第三方密钥和私人数据，请勿把真实凭据提交到任何公开仓库。
