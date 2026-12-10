# LangRouter 共享数据库与身份集成

状态：P0/P1/P2/P3/P4 已实现并完成共享库加固；完整集成验收待完成
范围：LangRouter ←→ Open Managed Agents

## 1. 架构

OMA 与 LangRouter 共用同一个 PostgreSQL。LangRouter 的共享表保留在 `public`，OMA 表放在 `oma` schema，连接默认 `search_path=oma,public`，通过只读兼容视图复用租户数据。

```mermaid
flowchart LR
    subgraph PG[PostgreSQL]
        LR[LangRouter 表<br/>organization / project / user / user_organization / api_key]
        OMA[oma schema<br/>agents / sessions / files / memory / ...]
        VIEW[兼容视图<br/>organizations / workspaces / users / api_keys / workspace_members]
        COST[oma_session_costs]
        LR --> VIEW
        OMA --> VIEW
    end
    API[LangRouter API] --> PG
    OMAAPI[OMA API] --> PG
```

- LangRouter 的 `organization`、`project`、`user`、`user_organization`、`api_key` 各有一个 `uuid` 列，由 Drizzle migration 增加。
- OMA 继续使用 UUID：`organization_uuid` → `organization.uuid`，`workspace_uuid` → `project.uuid`，`user_uuid` → `user_organization.uuid`，`api_key_uuid` → `api_key.uuid`。
- LangRouter 的 text ID 是对外标识；兼容视图把 text ID 暴露为 `external_id`。
- `workspace_settings` 保存 OMA 自己的 workspace 设置（显示色、归档、compartment 等）；项目名称和归属来自 `project`。
- `organization_settings` 保存 OMA 的组织 settings/profile。

## 2. API key 鉴权

OMA `/v1/*` 生产鉴权按原始 bearer token 查询 `public.api_key.token`（LangRouter 已在该列建立唯一索引），再关联 `project`、`organization` 与 `user_organization`，避免对 `api_keys` 视图逐行计算 SHA-256。`api_keys` 视图仍保留 hash 列与只读语义，供后台/管理路径使用。

```mermaid
sequenceDiagram
    participant C as 调用方
    participant OMA as OMA /v1/*
    participant DB as PostgreSQL
    C->>OMA: Authorization: Bearer <LangRouter key>
    OMA->>DB: public.api_key.token = bearer
    DB-->>OMA: organization_uuid / workspace_uuid / external ids
    OMA-->>C: 200
```

- 不需要 `external_api_keys` 映射表，也不需要 `/internal/keys/me`。
- 视图只暴露 `status='active'` 的 key；OMA 侧还要求组织、项目处于 active 状态，避免已停用项目继续访问资源。
- API key 的创建、禁用和轮换由 LangRouter dashboard 管理；OMA 控制台 API key 路由保持未挂载。
- OMA 控制台 session 不能直接运行 agent；运行 agent 必须使用 LangRouter API key。

## 3. 控制台 SSO

```mermaid
sequenceDiagram
    participant B as 浏览器
    participant OMA as agents.langrouter.ai
    participant LR as api.langrouter.ai
    participant DB as PostgreSQL
    B->>OMA: GET /api/bootstrap (LangRouter cookie)
    OMA->>LR: GET /auth/get-session
    LR-->>OMA: user id / email
    OMA->>DB: users + organizations 视图按 external_id/email 查找 membership
    DB-->>OMA: user_uuid / organization_uuid
    OMA->>OMA: 生成 OMA sessionKey
    OMA-->>B: Set-Cookie sessionKey
```

- LangRouter session cookie 由 better-auth 跨子域共享；OMA 只调用 `/auth/get-session` 验证，不复制用户。
- 共享成员关系来自 `user_organization`；OMA 不再 JIT 创建组织、成员、工作区或 API key。
- 组织选择按 `is_personal` 优先、其次创建时间；workspace 列表来自 `project`。
- OMA session 只保存 UUID 与展开后的 external ID，TTL 由 `external_integration.session_ttl` 控制；`sessionKey`/`lastActiveOrg` cookie 的 MaxAge 与 session TTL 对齐。
- 已有 OMA session 的浏览器在每次 `/api/bootstrap` 仍会用 LangRouter cookie 复核：LangRouter session 失效或用户切换时删除 OMA session 并重新桥接；上游暂时不可用时保留现有 session，避免登录风暴。
- 登出时同时过期 LangRouter 共享域 cookie 与 OMA session cookie。

## 4. 配置

```yaml
external_integration:
  enabled: true
  admin_emails: [] # 为空时回退环境变量 ADMIN_EMAILS，与 LangRouter 共用
  issuer: langrouter
  api_base_url: https://api.langrouter.ai
  gateway_base_url: https://api.langrouter.ai
  login_url: https://langrouter.ai/login
  session_cookie_names:
    - better-auth.session_token
    - __Secure-better-auth.session_token
  session_cookie_domain: .langrouter.ai
  request_timeout: 5s
  session_ttl: 24h
```

- `api_base_url` 和 `gateway_base_url` 必须是 origin，不能带路径。
- `admin_emails` 是 OMA 平台超管 allowlist，镜像 LangRouter `ADMIN_EMAILS`；列表为空时读取同名环境变量（逗号分隔）。平台后台仍要求邮箱验证码会话（`VerifiedLogin()`），LangRouter SSO 会话暂不直接放行。`platform_admins` 表已由 `00168_drop_platform_admins.sql` 删除。
- OMA `Migrate` 先创建 `oma` schema；连接默认使用 `search_path=oma,public`，因此兼容视图、OMA 表和共享表可以在同一数据库中并存。部署顺序：先运行 LangRouter Drizzle migrations（包含 `add_oma_uuids`），再运行 OMA goose baseline。
- 共享表由 LangRouter 管理；OMA 不执行全局外键清理。

## 5. 租户与权限

- 所有 OMA 租户列使用共享表 UUID。
- `workspace_members` 视图把组织成员映射到该组织的全部 project：owner/admin → `workspace_admin`，developer → `workspace_user`；`user_uuid` 使用 `user_organization.uuid`（membership uuid），与 `users` 视图的 uuid 语义一致，供 workspace 角色查询关联。
- 成员、邀请、组织资料、workspace 创建/归档、API key 管理都不再由 OMA 用户控制台提供。
- 平台管理员对组织、成员和工作区的写入通过兼容视图的 `INSTEAD OF` trigger 直接落到 `public.organization`、`public.project`、`public.user`、`public.user_organization`；`workspace_members` 保持只读派生视图，不再提供独立写入路径，workspace 成员由组织成员关系决定。API key 写入口保持未挂载。
- 共享库启动时跳过 OMA `Seed`，避免在 LangRouter 数据库中创建 `seed_org`、默认 project 或默认 API key；开发/单测在 external integration 关闭时仍可使用 Seed 初始化隔离数据库。
- OMA 通过原始 token 查询 `public.api_key` 鉴权；模型调用需要原始 key 时由 `GetLangRouterAPIKey`/`EnsureLangRouterAPIKey` 从共享表读取或创建 OMA 专用 key，禁止写入日志。自动 key 使用确定性 id `oma_default_<project_id>` 并以 `ON CONFLICT DO NOTHING` 创建，并发触发时回落到既有 key，保证每个目标 project 至多一条 OMA key；目标 project 变为 `api-keys` 模式后会在下一个可用 project 重新创建。

## 6. 后续阶段

- P2（已实现运行链路）：模型目录由 `internal/langrouter` 读取 LangRouter `GET /v1/models`（含 aliases/context window）；`llmproviders.Resolve` 生成 LangRouter gateway upstream，模型调用改写为 LangRouter model id；没有可用 key 时 `EnsureLangRouterAPIKey` 在共享 `public.api_key` 中创建 OMA 专用 key。`llm_providers` 表已从 baseline 移除，dev-init 不再创建 provider；模型调用不再依赖 OMA provider 配置。Quickstart 也不再请求 OMA provider 目录，统一按 LangRouter gateway 能力选择 `chat_completions`。
- P3（已实现基础链路）：`RefreshSessionCost` 汇总会话 usage 与文件/transcript 存储，写入 `oma_session_costs`（LLM token、sandbox 时长、sandbox 存储；时长沿用 $0.08/小时，存储按 $0.20/GiB-month）。时长与存储都按 session 生命周期（`created_at` 到 `archived_at`/`NOW()`）计算；同一文件被多个挂载引用时按 file UUID 去重，避免重复计费；会话归档后立即刷新成本行。
- 模型价格只由一个 calculator 提供：网关价格同步成功时使用 `GET /v1/models` 的 per-token 价格，否则回落到 `model_price_catalog`；会话预算、metering 与控制台路由共用同一个实例。
- LangRouter dashboard 新增 `/dashboard/{orgId}/{projectId}/agent-usage` 页面和 `GET /agent-usage` API，读取 `oma.oma_session_costs`。
- P4（已完成）：删除 OMA 的组织管理、API key、Profile、Usage/Cost、邀请与 magic-link 登录页面；`/settings/llm`、`/settings/profile`、组织成员/工作区/资料、Workspace API keys、邀请入口及其路由均不再注册。`quickstart` 的 API key 指引改为指向 LangRouter dashboard，不再跳转 OMA 页面。`/api/auth/send_magic_link`、`/verify_magic_link` 及对应 `/auth/*` 别名已移除；`/api/auth/login_methods` 只返回 `langrouter`。`/settings/appearance` 与 `/settings/telemetry` 保留；`/settings/workspaces/{id}/webhooks` 仍作为工作区资源页面保留。

## 7. 验证

- 单元测试：`internal/config` 的 external integration 配置校验、`internal/api` 的 external session cookie 过滤/超限/过期清理、`internal/platformapi` 的 bootstrap 与 logout、`internal/llmproviders` 的网关目录与价格换算、`internal/db` 的共享 key 选择与幂等创建 SQL 约束。
- 前端单测：quickstart catalog 不再请求 OMA provider；构建与格式门禁覆盖 SSO 登录页、侧栏与 Workbench 计费链接。
- 集成测试：`TestSharedTenancyAuthPostgres` 验证 LangRouter key → OMA principal，以及共享 session membership。
- 迁移测试使用隔离 schema（`search_path=<isolated>,public`），并在 public 创建共享表 fixture；基线函数使用 goose `StatementBegin` 包裹。删除历史 goose 版本升级测试，因为它们依赖已移除的 OMA 独立租户表；只保留基于新 baseline 的共享租户与资源一致性测试。
- `internal/devinit` 通过 `SharedSeedMapper` 直接写入 LangRouter 共享表（organization/project/user/user_organization/api_key）及 `organization_settings`/`workspace_settings`，不再向只读兼容视图写入；工作区默认标记写 `workspace_settings.is_default`。
