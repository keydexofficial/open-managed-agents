# OMA 与 LangRouter 的鉴权与出站 Key 梳理

> 记录时间：2026-12-10
> 基线提交：`059a292d`（"ci"，2026-11-27）
> 范围：最后一次提交内容概览、创建 agent session 的入站鉴权、agent 出站调用 LLM 时的 gateway key 选择。仅做代码事实梳理，不含改动。

## 1. 最后一次提交改了什么

`059a292d` 共 420 个文件，`+7920 / -32996`，主题是"瘦身 + 接入外部网关"，可分五块：

1. **LangRouter 外部集成（核心新功能）**
   - 新增 `external_integration` 配置（`gateway_base_url`、Issuer、Login URL、会话 cookie、超时/TTL）。
   - 新增 `internal/externalauth`（外部会话解析/成员同步）、`internal/langrouter`（模型目录）、`internal/llmproviders` 的 gateway/pricing、`internal/api/external_session.go`。
   - 模型目录与调用改由 LangRouter gateway 提供；启用外部集成时跳过本地数据库 `Seed`。
2. **数据库迁移合并**
   - 删除 00002–00166 全部历史 goose migration 和 `schema.go`，折叠进单个 `internal/db/migrations/00001_init.sql`；同步删除大量按迁移拆分的 Postgres 测试。
3. **控制台/前端精简**
   - 下线组织成员、邀请、工作区成员/设置、Workspace API Keys、LLM Models 等页面及其测试。
   - 登录页、路由、导航、AuthProvider 改为外部身份 + 会话模式。
4. **dev-init / channels 清理**
   - `dev-init` 不再创建 OMA provider，删除 provider/spec 相关代码。
   - 飞书渠道若干未用 adapter/inbox 逻辑清理。
5. **部署与文档**
   - 新增 OrbStack 网络方案（compose、Caddyfile、`Dockerfile.oma-local`）。
   - 新增 `docs/local-oma-server-build.md`、`docs/llm-protocol-support.md`、`docs/design/external-identity-integration.md`、`docs/OrbStack-network.md`。

## 2. 创建 agent session 时的入站鉴权

`POST /v1/sessions` 挂在 `/v1` 路由组，走 `v1AuthMiddleware`。

| 步骤 | 位置 |
| --- | --- |
| 路由挂载 | `internal/api/server.go:352`、`:495` |
| 鉴权选择（有 API key 走 service，否则 platform session） | `internal/api/server.go:547-561` |
| service 鉴权入口 | `internal/api/service_auth.go:15` |
| API key 查询 | `internal/db/db.go:405` → `AdminAPIKeyMapper.FindActiveByToken` |
| SQL | `internal/db/admin_api_keys_mapper.xml:151` |

```sql
FROM public."api_key" a
JOIN public."project" p ON p.id = a.project_id
JOIN public."organization" o ON o.id = p.organization_id
WHERE a.token = #{token}
  AND a.status = 'active'
  AND COALESCE(p.status,'active')='active'
  AND COALESCE(o.status,'active')='active'
```

结论：

- 验证身份的 key 就是 **LangRouter 数据库 `public.api_key` 里的记录**，校验 token、key 状态、project 与 organization 状态；之后还会校验 workspace 未归档（`service_auth.go:30`）。
- OMA 已没有独立的 `api_keys` 表；`api_keys` 是基于 LangRouter `api_key` 的**只读视图**（`00001_init.sql:3885`）。`console_api_keys` 是 OMA 自己的另一张表，与 `/v1` 鉴权无关。
- 不带 API key 时同一路由回退到 platform session（cookie）；`externalauth` 的外部登录态用于控制台，不是 `/v1/sessions` 创建路径。

## 3. agent 出站调用 LLM 用的 gateway key

### 3.1 事实

- `llmproviders.Resolve` 只接收 `organizationUUID`，没有 workspace/project 参数（`internal/llmproviders/providers.go:133-141`）。
- 调用方普遍只传组织：
  - `internal/messages/handler.go:113`
  - `internal/sessions/title_jobs.go:91`
  - `internal/batches/upstream.go:56`
  - `internal/evaluations/model.go:84`
- `resolveGateway` → `db.GetLangRouterAPIKey(ctx, organizationUUID)`（`internal/llmproviders/gateway_resolve.go:22`）。
- 查询只按组织过滤，取该组织下最早创建的 OMA 专用 key（`internal/db/langrouter_key_mapper.xml:3-16`）：

```sql
WHERE o.uuid = #{OrganizationUUID}
  AND a.status = 'active'
  AND a.description = 'Open Managed Agents'
  AND COALESCE(p.status, 'active') = 'active'
  AND p.mode <> 'api-keys'
ORDER BY a.created_at, a.id
LIMIT 1
```

- 组织没有可用 key 时，`EnsureLangRouterAPIKey` 创建一把：在组织内按"默认 workspace → credits/hybrid 模式 → 最早创建"选一个**目标 project**，插入 `id = oma_default_<project_id>`、`description='Open Managed Agents'` 的 key（`langrouter_key_mapper.xml:17-43`）。

### 3.2 关键结论

- **LangRouter `api_key` 行是 project 级的**：`api_key.project_id` 必填，OMA 通过它 join `project` 得到 `workspace_uuid`。
- **但 OMA 的选择范围是组织级的**：同一组织内所有 workspace/project 的 agent 共用同一把出站 key，这把 key 属于组织选定的目标 project，**不保证是 agent 所在的 project A**。
- `Get` 按 `created_at` 取最早的一把，因此组织内若已存在多把 OMA key，实际返回值可能不是 `Ensure` 当次选定的 project。
- 设计文档也明确该边界："保证每个目标 project 至多一条 OMA key；目标 project 变为 `api-keys` 模式后会在下一个可用 project 重新创建"（`docs/design/external-identity-integration.md:102`）。

### 3.3 项目维度归属如何保留

出站 key 只能落在一个 project，LangRouter 侧无法自动按真实 project 归属。OMA 用 `oma_session_costs` 补偿：

- `oma_session_costs.project_id/project_uuid` 来自 `session.workspace_uuid`（`internal/db/session_cost_mapper.xml:33-39`）。
- 会话成本由 `RefreshSessionCost` 汇总 LLM token、sandbox 时长与存储后写入（`internal/db/session_cost.go`）。
- LangRouter dashboard 的 `/dashboard/{orgId}/{projectId}/agent-usage` 读取 `oma.oma_session_costs`（`docs/design/external-identity-integration.md:109`）。

## 4. 流程示意

```mermaid
flowchart TD
    A[创建 agent session<br/>POST /v1/sessions] --> B{带 API key?}
    B -- 是 --> C[v1AuthMiddleware → authenticateService]
    C --> D[查 public.api_key<br/>token + status + project/org 状态]
    D --> E[得到 organization_uuid / workspace_uuid]
    B -- 否 --> F[platform session cookie]
    E --> G[agent 出站调用 LLM]
    G --> H[llmproviders.Resolve<br/>仅传 organizationUUID]
    H --> I[GetLangRouterAPIKey<br/>按组织取一把 OMA 专用 key]
    I --> J{存在?}
    J -- 否 --> K[EnsureLangRouterAPIKey<br/>选组织目标 project 创建 key]
    J -- 是 --> L[调用 LangRouter gateway]
    K --> L
    L --> M[oma_session_costs<br/>记录真实 project 成本]
```

## 5. 待确认 / 后续可能改动

- 如果产品预期是"project A 的 agent 必须用 project A 的 key 出站"，当前实现不满足。
- 需要把 workspace/project 传入 `Resolve` 与 `GetLangRouterAPIKey`，并让 `EnsureActiveToken` 支持按指定 project 创建；现有 `SharedAPIKeyMapper.Insert` 已能按 workspace 绑定 project，但那是控制台入站 key / seed 通道，不能直接复用于出站解析。
