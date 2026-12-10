# Langcli 直连 LangRouter 方案核对清单

> 前提：Langcli 的 `ANTHROPIC_BASE_URL=https://api.langrouter.ai`，模型请求与 WebSearch/WebFetch 都直接走 LangRouter，使用用户独享的 API key，不经过 OMA `/v1/messages`。
>
> 这份清单用于逐项核对。勾选前需要确认对应代码路径、配置和验证场景。

---

## 1. `ANTHROPIC_BASE_URL` 仍被 OMA 自己的端点复用

Langcli 里这个变量不只给模型用：

- upstream proxy：`{ANTHROPIC_BASE_URL}/v1/code/upstreamproxy/ca-cert` 和 `/ws`
- OMA Files 下载：`src/services/api/filesApi.ts:30`

如果它指向 LangRouter：

- OMA 的 upstream proxy 会去请求 LangRouter 不存在的路径，relay fail-open 关闭；
- Bash/MCP/hook 子进程失去 OMA 的 `HTTPS_PROXY`、MITM、Vault 凭据注入和出站策略；
- 依赖 OMA Files API 的下载/文件路径会指向 LangRouter。

如果你们不使用 OMA upstream proxy/Vault/Tunnel MCP/Files 下载，可以接受；否则需要在 Langcli 里拆一个 `OMA_BASE_URL`，让 upstream proxy 和 Files 继续指向 OMA，而模型/Web 指向 LangRouter。这是很小的补丁，但必须做。

另外 OMA 当前会设置 `CCR_UPSTREAM_PROXY_ENABLED=1`。直连模式下应显式关闭，否则每次启动都会尝试 LangRouter 的 CA/WS 并打警告。

- [ ] 已确认是否使用 OMA upstream proxy / Vault / Tunnel MCP / Files 下载
- [ ] 若使用：Langcli 已拆分 `OMA_BASE_URL` 与 `ANTHROPIC_BASE_URL`
- [ ] 若不使用：已显式关闭 `CCR_UPSTREAM_PROXY_ENABLED`
- [ ] 已复核 `GIT_SSL_CAINFO=/root/.ccr/ca-bundle.crt` 在直连模式下的行为
- [ ] 已验证 Bash/MCP/hook 子进程的出站行为

---

## 2. 用户 key 必须注入为 `ANTHROPIC_AUTH_TOKEN`，不是 `ANTHROPIC_API_KEY`

Langcli 的 WebSearch/WebFetch 只读：

```text
ANTHROPIC_AUTH_TOKEN || apiKeyHelper
```

（`src/tools/WebSearchTool/adapters/apiAdapter.ts`、`src/tools/WebFetchTool/WebFetchTool.ts`）

如果只注入 `ANTHROPIC_API_KEY`，模型可能能用，但 WebSearch 仍然报 `No API token available`。直连模式下应：

- 注入 `ANTHROPIC_AUTH_TOKEN=<用户 LangRouter key>`；
- 移除或旁路 OMA 的 `anthropic_oauth` FD，避免 Langcli 把它当成 Claude.ai 订阅认证而覆盖 API key；
- 实测 `isClaudeAISubscriber` / `getAuthTokenSource` 的实际优先级。

- [ ] 已注入 `ANTHROPIC_AUTH_TOKEN`
- [ ] 已移除/旁路 `anthropic_oauth` FD
- [ ] 已验证模型请求使用用户 key
- [ ] 已验证 WebSearch/WebFetch 使用用户 key
- [ ] 已验证 OAuth FD 不会覆盖用户 key

---

## 3. 附件/文件引用仍然会断

OMA 投递 worker 时会把用户图片/文档改写成：

```json
{"type":"file","file_id":"file_..."}
```

正常路径是 OMA `/v1/messages` 在转发前把 `source.type=file` 展开为 base64/text。Langcli 直连 LangRouter 后，LangRouter 不认识 OMA 的 `file_...`，图片/PDF/文档输入会失败。

需要二选一：

- OMA 在投递 worker 前预展开成 base64/text；
- 或 Langcli 在发模型请求前用 `OMA_BASE_URL` 调 OMA Files API 解析 `file_id`；
- 或保留一个很薄的 OMA 模型代理专门做附件解析。

- [ ] 已确认用户消息中的图片/PDF/文档来源
- [ ] 已选定附件解析方案
- [ ] 已验证 `source.type=file` 在模型请求前被正确展开
- [ ] 已验证图片和 PDF 输入
- [ ] 已验证超过大小限制/不可用附件降级行为

---

## 4. 模型协议和模型名

Langcli 与 LangRouter 同属一个项目体系，模型协议、工具调用、流式 usage、thinking 已由半年实践验证，**不再作为待确认风险**。OMA 侧仍需保证的是模型表对齐和版本固定：

- OMA 的模型名必须是 LangRouter 接受的模型名；
- Langcli 的 canonical 名路由（非 Claude → OpenAI `/v1/chat/completions`，Claude → Anthropic `/v1/messages`）与 LangRouter 的端点匹配；
- 固定 Langcli 与 LangRouter 的版本，并同步模型表；
- `langrouter/auto` 建议不要用于 OMA Agent 的固定模型，避免 per-agent 约束和复现性变差。

- [x] Langcli ↔ LangRouter 的协议、工具调用、流式 usage、thinking 一致性（已有半年实践验证）
- [ ] OMA 模型名与 LangRouter 模型名一致
- [ ] 已固定 Langcli 与 LangRouter 版本
- [ ] 已同步并记录模型表
- [ ] 已决定是否允许 `langrouter/auto`

---

## 5. 模型计费/预算/观测：已决策迁移到 LangRouter

已确认的产品方向：OMA web 界面中的模型计费、预算、观测相关功能整合到 LangRouter 项目。直连后：

- `/v1/messages` 的 usage、session budget、计费、模型请求 span 不再由 OMA 产生；
- 公开 `model_request_start/end` 事件消失；
- per-agent 模型约束变成建议值，用户可用 `/model` 改；
- 模型费用由 LangRouter 直接向用户收，OMA 无法可信计量。

这解决了“OMA UI 是否要展示模型用量”的问题，但 OMA 后端仍有需要处理的合同：

- OMA 的 Session usage / budget API 和数据库字段是否保留、返回什么；
- `agent_mode=brain`、Batch、Workbench 等非直连 sandbox 路径是否仍使用 OMA 模型代理；
- 如果用户仍能通过 OMA API 设置 session budget，直连模式下由谁执行；
- OMA 公开事件/历史中缺失 `model_request_*` 是否破坏 SDK/API 兼容性；
- LangRouter UI 如何把模型用量归属到 OMA 的 organization/workspace/session/agent。

- [x] 已决策模型计费/预算/观测 UI 迁移到 LangRouter
- [ ] 已定义 OMA Session usage/budget API 在直连 sandbox 下的返回值或弃用语义
- [ ] 已确认非直连路径（brain/Batch/Workbench）是否继续使用 OMA 模型代理
- [ ] 已确认 session budget 的执行方（LangRouter 或 OMA）
- [ ] 已处理 `model_request_*` 公开事件/历史缺失的兼容性
- [ ] 已定义 LangRouter 侧 usage 到 OMA org/workspace/session/agent 的归属方式
- [ ] 已确认 per-agent 模型约束是否仍可接受为建议值

---

## 6. Web 策略/SSRF/审计

即使用户 key 是自己的，WebSearch/WebFetch 仍绕过 OMA 的：

- 环境/工具域名策略；
- 内容预算；
- SSRF/重定向校验；
- 搜索计量和审计；
- 租户数据边界。

WebFetch 还有本地直连 fallback，在放开出站后可以访问内网地址。如果接受 BYO 模式，需要在产品上明确这些限制由 LangRouter/用户自行承担。

- [ ] 已确认是否接受 OMA 域名策略旁路
- [ ] 已确认是否接受 OMA 内容预算/SSRF 校验旁路
- [ ] 已确认 WebFetch 本地直连 fallback 的 SSRF 风险
- [ ] 已确认 Web 工具用量如何计量/审计
- [ ] 已确认租户数据边界说明

---

## 7. 模型改名

如果所有 OMA 模型名都改成 LangRouter 名：

- 注意 Langcli 的 canonical 名会触发 OpenAI 协议，确认 LangRouter 的 OpenAI 端点支持工具调用和流式；
- OMA 公共 API/DB 里的模型 ID 变更是一次破坏性迁移（agents、sessions、snapshots、batches、deployments、usage）；
- Langcli 的别名会随版本变化，建议 pin Langcli 版本并维护显式模型表；
- `langrouter/auto` 会让 per-agent 模型约束和复现性变差，建议不要用于 OMA Agent 的固定模型。

- [ ] 已列出需要迁移的 DB/API 字段
- [ ] 已决定是否保留 OMA 公共 ID + LangRouter 映射
- [ ] 已处理 agents / sessions / snapshots / batches / deployments
- [ ] 已处理 usage/billing 历史
- [ ] 已更新 SDK 示例、文档和测试
- [ ] 已决定 `langrouter/auto` 是否允许

## 8. OMA ↔ LangRouter 产品整合边界

如果模型计费/预算/观测 UI 迁到 LangRouter，需要明确两个系统之间的数据归属和关联方式：

- **身份映射**：OMA 的 organization/workspace/user/session/agent 如何对应 LangRouter 的 account/usage 维度；
- **请求关联**：Langcli 的模型请求需要携带足够稳定的关联 ID（或通过 per-user key 归属），否则 LangRouter 只能按用户汇总，不能按 OMA session/agent 归因；
- **计费拆分**：OMA 平台/工具费用与 LangRouter 模型费用如何分别展示、开票和对账；
- **模型目录归属**：LangRouter 模型表成为 source of truth 后，OMA Agent/Session API 如何校验模型名、何时同步；
- **数据保留/合规**：LangRouter 的 prompt/response/usage 保留策略与 OMA 的租户隔离、审计要求如何对齐；
- **UI/API 所有权**：OMA web UI 迁移后，OMA 后端哪些 usage/budget API 保留、哪些标记为不适用于直连 sandbox。

- [ ] 已定义 OMA → LangRouter 的身份映射
- [ ] 已定义模型请求的 session/agent 关联 ID
- [ ] 已定义平台费用与模型费用的拆分/对账
- [ ] 已定义模型目录的 source of truth 和同步方式
- [ ] 已对齐数据保留与合规要求
- [ ] 已列出 OMA 保留/弃用的 usage/budget API

---

## 最小落地清单

- [ ] Langcli 拆 `OMA_BASE_URL` 与 `ANTHROPIC_BASE_URL`，保证 upstream proxy/Files 仍指向 OMA；或明确关闭这些 OMA 功能
- [ ] 注入 `ANTHROPIC_AUTH_TOKEN=<用户 LangRouter key>`，移除 `anthropic_oauth` FD，实测模型和 Web 工具都使用该 key
- [ ] 显式关闭 `CCR_UPSTREAM_PROXY_ENABLED`，并验证 `GIT_SSL_CAINFO`、Bash/MCP 出站行为
- [ ] 解决 `source.type=file` 附件解析
- [ ] 同步 LangRouter 模型表并校验 OMA 模型名/协议路由
- [ ] 明确模型 usage/budget/billing/observability 由 LangRouter 承担，OMA 只保留 session/工具计量
- [ ] 处理 OMA Session usage/budget API 与 `model_request_*` 事件的兼容性/弃用
- [ ] 明确 Web 工具策略/SSRF/审计由谁承担
- [ ] E2E 覆盖：图片/PDF、工具调用、流式、resume、subagents、WebSearch/WebFetch、key 轮换

---

一句话：WebSearch/WebFetch 走 LangRouter 在这个架构里可以成立；真正剩下的是 base URL 双用、key 注入方式、附件解析、模型协议和 OMA 计费/观测合同的重新定义。
