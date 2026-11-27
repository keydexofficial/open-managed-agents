# OrbStack 的 host 与 bridge 网络

## OrbStack 的网络模型

OrbStack 本质上是一个 Linux 虚拟机，Docker 容器都跑在这个 Linux VM 里。`host` 和 `bridge` 的区别，主要是容器是否共享 **OrbStack Linux VM 的网络命名空间**，而不是直接共享 macOS 主机网络。

## bridge 网络

bridge 是 Docker 默认模式。

每个容器：

- 有自己的虚拟网卡和容器 IP
- 通过 Docker bridge 连接同一个网络
- 可以使用 compose 服务名互相访问，例如：

```text
postgres:5432
redis:6379
minio:9000
```

- 容器之间需要显式暴露端口
- 从 macOS 访问时，通过端口映射：

```yaml
ports:
  - "127.0.0.1:55433:5432"
```

当前 OMA 里使用 bridge 的容器：

```text
caddy
postgres
redis
nats
nats-2
nats-3
minio
```

它们都在：

```text
open-managed-agents_default
```

这个网络里。

典型访问方式：

```text
caddy -> postgres:5432
caddy -> redis:6379
```

但在 bridge 容器里访问宿主机的 `127.0.0.1` 是**容器自己的 loopback**，不是 OMA server 或 macOS。

所以 Caddy 不能直接写：

```text
127.0.0.1:38080
```

而要写：

```text
host.docker.internal:38080
```

## host 网络

`network_mode: host` 表示容器直接使用 OrbStack Linux VM 的主机网络命名空间。

特点：

- 没有独立的容器 IP
- 容器直接监听 VM 的网络接口
- 不能使用 `ports:` 做端口映射
- 容器端口直接占用 VM 端口
- 同一台 OrbStack VM 上不能有两个 host 容器监听同一个端口
- 容器内的 `127.0.0.1` 就是 OrbStack Linux VM 的 loopback

OrbStack 会把这些 host 网络端口继续暴露到 macOS 的 `localhost`，所以在 Mac 上可以访问：

```text
http://127.0.0.1:38080
http://127.0.0.1:3099
```

当前 OMA 里使用 host 的只有：

```text
oma-server    -> 38080
e2b-local     -> 3099
```

原因是它们需要访问 sandbox 的 `127.0.0.1:<动态 envd 端口>`。

如果 `oma-server` 放在 bridge 里，它访问到的是自己的 `127.0.0.1`，而不是 OrbStack VM 的 loopback，因此会报：

```text
connection refused
```

## 当前 OMA 的实际结构

```text
macOS 127.0.0.1:38080
        │
        │ OrbStack 端口转发
        ▼
OrbStack Linux VM host network
        │
        ├── oma-server :38080
        └── e2b-local  :3099
                │
                │ 创建 sandbox 容器
                ▼
        sandbox envd: 127.0.0.1:<动态端口>

OrbStack bridge network: open-managed-agents_default
        ├── caddy :80
        ├── postgres :5432  -> 宿主 55433
        ├── redis :6379     -> 宿主 56379
        ├── nats :4222      -> 宿主 4222
        └── minio :9000     -> 宿主 9000
```

桥接关系：

```text
caddy (bridge)
   └── host.docker.internal:38080
          └── oma-server (host)

oma-server (host)
   ├── 127.0.0.1:55433 -> postgres (bridge, published)
   ├── 127.0.0.1:56379 -> redis (bridge, published)
   ├── 127.0.0.1:4222  -> nats (bridge, published)
   └── 127.0.0.1:9000  -> minio (bridge, published)
```

## 两种模式怎么选

| 场景 | 推荐 |
|---|---|
| 普通数据库、缓存、对象存储 | bridge |
| 需要端口隔离和 compose DNS | bridge |
| 需要访问宿主机 `127.0.0.1` | host |
| 需要访问 sandbox 动态 loopback 端口 | host |
| 前端反向代理 | bridge + `host.docker.internal` |
| 多容器共享同一个端口 | 只能 host，但需要避免冲突 |

所以当前 OMA 不是全 host，而是：

```text
只有真正需要 loopback 的 oma-server 和 e2b-local 使用 host；
数据库、缓存、NATS、MinIO 和 Caddy 保持 bridge。
```

这样既解决了 e2b sandbox 的 `127.0.0.1` 问题，也保留了基础设施和 Caddy 的网络隔离。
