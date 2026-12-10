# Agent Session 空闲时的 Sandbox 挂起与回收调研

调研日期：2026-12-10。本文回答两个问题：

1. agent session 空闲时，对应的计算 sandbox 会不会被调度为挂起/睡眠？
2. 该行为是否随 `environment_runner.agent_mode`（`sandbox` vs `brain`）不同而不同？

结论先行：**空闲 sandbox 会被挂起（E2B `pause`，可恢复）；持续空闲超过 `sandbox_lifecycle.idle_timeout`（默认 24h）会被回收删除（默认 dry-run 只观察）。该行为对 `sandbox` 与 `brain` 两种 agent_mode 一致，"idle 心跳不续期 sandbox"的规则正是为防止常驻 worker 让空闲沙箱永生而设计。**

## 两层生命周期机制

### 第一层：E2B provider 层的超时挂起（短时，可恢复）

所有 sandbox 均通过同一条 `E2BProvider.Create` 路径创建，显式声明生命周期策略（`internal/runtime/e2bruntime/runtime.go:140-142`）：

- `Lifecycle: OnTimeout: "pause"` —— sandbox 自身 timeout 到期后由 provider **pause**（快照挂起），而不是销毁。
- 不启用请求或流量触发的 `autoResume`；恢复统一由显式 `Connect` 完成，Connect 时也显式携带 `e2b.sandbox_timeout`，避免 SDK 默认值覆盖配置。
- `Kill` 特意不 Connect（`internal/runtime/e2bruntime/runtime.go:151-152`），避免已挂起的 sandbox 仅因回收动作被唤醒。

sandbox timeout 默认仅 30 秒（`e2b.sandbox_timeout`，`internal/config/defaults.go:63`），依靠活动持续续期：

| 续期路径 | 位置 |
| --- | --- |
| worker 心跳（仅 `worker_status=running`）→ `SetTimeout` | `internal/codesessions/ingress.go:585` |
| 工具调用 provisioning 时的 stale 续期 `renewStaleSandboxTimeout` | `internal/codesessions/sandbox_provisioning.go:49` |
| 新输入到达时 `resumeSandboxForCodeSession` 恢复租约 + 续期 | `internal/codesessions/service.go:214` |

续期用 renewal window = timeout / 3 去重（`internal/codesessions/sandbox_renewals.go:37`），避免每次事件都打 E2B。

关键规则（`docs/design/be/ccrv2/worker-heartbeat-server-implementation.md:12-14`）：

> `idle` 和 `requires_action` heartbeat 仍续 worker lease，但**不续 E2B Sandbox**，避免常驻 CCRv2 heartbeat 让空闲 Sandbox 永不过期。

因此一旦会话空闲、没有 running 心跳或工具调用续期，E2B 很快（约一个 `sandbox_timeout` 窗口）就把 sandbox 挂起。idle sandbox 收到可转发用户事件后由 Provider 显式 `Connect` 恢复并重置 TTL。

另外，自 #700 起 sandbox 不再随会话建立就启动，而是延迟到第一次 tool call 才启动（`perf(environments): cut sandbox startup on the first tool call`）。

### 第二层：应用层 sandbox_lifecycle 回收（长期，不可恢复，默认 dry-run）

由 River cron 每分钟扫描（`internal/environments/lifecycle.go:19-28`，`sandbox_lifecycle_sweep`）：

- 空闲超过 `sandbox_lifecycle.idle_timeout`（**默认 24h**，`internal/config/defaults.go:58`）的 managed sandbox 会被事务性 claim 并 `provider.Kill` 删除（`internal/environments/lifecycle.go:133-161`）。
- 空闲判定见 `internal/db/sandbox_lifecycle_mapper.xml:31-50`（`ListCandidates` / `Claim`）：
  - session `status = 'idle'`、未删除未归档，且 env `config->>'type' = 'cloud'`；
  - code session `worker_status = 'idle'` 且 `idle_since` 超过 cutoff；
  - 无 `pending/dispatched/running/cancel_requested` 状态的工具调用；
  - 端口 `port_last_access_at` 超过 cutoff（隧道访问会阻止回收）；
  - work 处于 `active` 且未删除。
- 回收后若输入再到达，走 missing-sandbox recovery 重新 provision 新 sandbox（`internal/db/sandbox_lifecycle.go:148`）。
- **默认 `enabled: true, dry_run: true`**：只记录候选并打日志，不真正删除；实际回收需要 `dry_run: false`。
- session 归档/删除触发的回收（`session_archived` / `session_deleted` stop reason）不受 dry-run 控制，走 `EnqueueRemovedSession` 独立路径。

## agent_mode 差异：不改变挂起语义

### sandbox 模式（非 brain）

- Managed agent（environment-manager + Claude Code 进程）**跑在 E2B sandbox 内部**：Runner 走 `createEnvironmentSandbox` 创建 sandbox 并在其中启动（`internal/environments/runner.go:240-247`）。
- In-sandbox 的 environment-manager 持有 worker 凭据，本身就是 CCRv2 worker，持续向 `/worker/heartbeat` 发心跳（`docs/design/be/session-port-access.md:164`）；brain 分支才导出 `ENVRUNNER_SKIP_CLAUDE_CODE=true`（`internal/environments/environment_manager.go:259-260`）。
- 由于该模式下 worker 是沙箱内**常驻进程**，agent 空闲时心跳不会停止——`idle` 心跳不续期 sandbox 的规则正是为了防止这种常驻心跳让空闲沙箱永不过期。
- 该模式下 self-hosted 环境不可用（`internal/environments/runner.go:231-235`），所有会话都是 cloud sandbox，两层机制全覆盖。

### brain 模式

- Agent 跑在**沙箱外**的执行端（`oma-brain-dsh` / DSH），沙箱只承担工具执行；brain 分支复用同一 `E2BProvider.Create` 的 `OnTimeout: pause` 生命周期。
- claim transport 的会话收到新输入时不再通过 sandbox 续期路径延长 worker 租约（`internal/codesessions/service.go:233` 的 `usesBrainClaimTransport` 早退分支）；沙箱由工具调用提交入口按需准备（`docs/design/be/brain-runtime.md:102`）。
- 沙箱外 DSH worker 的 idle 心跳同样不续期 sandbox，因此空闲沙箱同样会被 E2B 挂起。

### 本地 e2b-local（docker）说明

本地开发栈使用 e2b-local，同样配置 `OnTimeout: "pause"`，即超时挂起而非删除（`docs/e2b-local-sandbox-architecture.md:33`）。挂起/回收是 provider 层操作，与 agent 跑在沙箱内还是沙箱外、后端是 e2b cloud 还是 e2b-local 无关。

## 生命周期全景

```mermaid
stateDiagram-v2
    [*] --> creating: 第一次 tool call 触发准备（#700）
    creating --> running: E2B Create（OnTimeout=pause）
    running --> running: running 心跳 / 工具调用续期 SetTimeout
    running --> paused: 空闲超过 e2b.sandbox_timeout<br/>E2B 自动 pause
    paused --> running: 新输入/工具调用 → 显式 Connect 恢复
    running --> stopping: 空闲超过 idle_timeout（默认 24h）<br/>被 sweep claim（默认 dry-run 只观察）
    stopping --> stopped: provider.Kill（不 Connect）
    stopped --> creating: 输入到达 → missing-sandbox recovery 重建
```

## 关键文件索引

| 职责 | 文件 |
| --- | --- |
| E2B 生命周期声明（OnTimeout=pause） | `internal/runtime/e2bruntime/runtime.go:140` |
| Kill 不唤醒已挂起 sandbox | `internal/runtime/e2bruntime/runtime.go:151` |
| 心跳续期 handler 与 running-only 规则 | `internal/codesessions/ingress.go:574-605` |
| 心跳去重窗口（timeout/3） | `internal/codesessions/sandbox_renewals.go:37` |
| 新输入恢复路径 | `internal/codesessions/service.go:214-282` |
| 24h 回收 sweep / claim / Kill | `internal/environments/lifecycle.go:133-201` |
| 回收候选与空闲判定 SQL | `internal/db/sandbox_lifecycle_mapper.xml:31-50` |
| 回收后 recovery 调度 | `internal/db/sandbox_lifecycle.go:106-156` |
| 配置默认值（30s timeout / 24h idle / dry-run） | `internal/config/defaults.go:58-63` |
| 心跳服务端设计（idle 不续沙箱的动机） | `docs/design/be/ccrv2/worker-heartbeat-server-implementation.md` |
| brain 模式沙箱按需准备 | `docs/design/be/brain-runtime.md` |
