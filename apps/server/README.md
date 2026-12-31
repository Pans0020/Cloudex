# Cloudex 本地服务

电脑上的 Node 服务通过 HTTP 和 SSE 向 iOS 客户端提供会话、文件预览、审批和任务控制。Codex 使用 app-server。Qwen Code 和 Claude Code 使用各自的命令行适配器。

## 运行

推荐 Node.js 24 LTS。先安装需要的 CLI 并按该工具支持的方式登录。Codex 可运行 `codex login status` 检查现有账户。无需为了 Cloudex 更换登录方式。以下命令从源码仓库根目录运行。

```bash
npm ci
npm run cli -- about
npm run cli -- serve
npm run cli -- pair
npm run cli -- stop
```

安装 npm 包后可直接使用 `cloudex serve`、`cloudex pair` 等命令。`serve --foreground` 在前台运行，直接使用 `./start-cloudex.sh` 也可。启动时先尝试复用 Codex 的控制通道，需要时再尝试启动受管服务。Windows 还支持通过 Codex CLI 子进程运行任务。

默认监听 `0.0.0.0:8890`。CLI 在未提供 `AUTH_TOKEN` 时复用或创建 `.cloudex-state/auth-token`。后台服务的 PID、日志及队列文件也默认存放在 `.cloudex-state`。使用同一工作目录和 `CLOUDEX_STATE_DIR` 管理同一实例。直接运行 `npm run server` 时，非回环地址必须显式设置令牌。配对码包含令牌，切勿放进日志、工单或截图。

### 工具选择

设置 `CLOUDEX_AGENT_PROVIDER` 可指定加载范围。源码启动和 CLI 默认根据可执行文件检测，安装脚本默认使用 `codex`。每个工具沿用自己的账户和权限，未启用的工具不能接收新任务。

| 值 | 启用的工具 |
| --- | --- |
| `codex`、`qwen`、`claude` | 指定的一种 |
| `both` | Codex、Qwen Code |
| `codex-claude` | Codex、Claude Code |
| `qwen-claude` | Qwen Code、Claude Code |
| `all` | 全部三种 |

- 使用 `CODEX_BIN`、`QWEN_BIN`、`CLAUDE_BIN` 可覆盖自动检测的命令。Codex 优先使用独立 CLI，再考虑桌面程序导出的路径。
- Qwen Code 导入 `~/.qwen/projects`，默认使用 `--output-format stream-json --prompt` 和 `-r {sessionId}`。可用 `QWEN_MODELS`、`QWEN_DEFAULT_MODEL`、`QWEN_COMMAND_ARGS`、`QWEN_RESUME_ARGS` 和 `QWEN_APPROVAL_MODE` 覆盖。
- Claude Code 导入 `~/.claude/projects`，默认使用 `--print --output-format stream-json --verbose` 和 `--resume {sessionId}`。可用 `CLAUDE_MODELS`、`CLAUDE_DEFAULT_MODEL`、`CLAUDE_COMMAND_ARGS` 和 `CLAUDE_RESUME_ARGS` 覆盖。各工具支持的分支、审批、计划与引导功能有差异。

## Codex 同步

默认 `CLOUDEX_HISTORY_SOURCE=cli-local`。历史目录取自 `CODEX_SESSIONS_DIR`，默认 `$CODEX_HOME/sessions`，其中 `CODEX_HOME` 默认 `~/.codex`。支持普通 JSONL、Zstandard 压缩记录和分段历史。Node 22.15+、23.8+ 或 24+ 内置 Zstandard 解压。缺少解压能力时普通 JSONL 仍可用，服务启动时会提示升级。可用时读取本地 SQLite 索引，索引失效时回退到文件。Cloudex 不改写 Codex 的历史或索引。

在 macOS 和 Linux 上，本地模式启动时可先读项目、对话和 SSE。Codex 控制通道在后台连接，完成初始化后 `codexConnected` 才为真。模型和写入请求会等待同一次初始化。握手失败、请求尚未发出时可以重试，已发出但未收到回执时仍需核对。Windows 会先确定是否使用 CLI 回退。

`CLOUDEX_HISTORY_SOURCE=api-only` 改为通过 app-server 获取历史，控制通道建立后才对外服务。控制套接字默认 `~/.codex/app-server-control/app-server-control.sock`，可用 `CODEX_CONTROL_SOCKET` 覆盖。

订阅只读历史不会接管已有会话。服务直接控制的回合可接收流式事件。其他进程独立持有的会话，在它们发布事件或写入文件后通过增量读取更新。桌面客户端未写出的内容、其他进程持有的审批以及对话写入权无法通过文件同步转移。

macOS 可选桥接使用本机回环地址，默认端口 8891。先从仓库根目录运行 `node apps/server/bin/connect-desktop.js --check`。退出码 0 表示初始化成功并检测到桌面连接，2 表示仅桥接初始化成功，1 表示检查失败。只有确定桌面任务已结束后才使用 `--restart` 或 `--rollback`，这两项会请求退出并重新打开桌面 App。保持桥接令牌私密。

## HTTP 与 SSE

以下端点统一以 `/api` 开头。启用令牌时，所有请求含健康检查和 SSE 都应发送 `Authorization: Bearer <token>`。URL 查询中的令牌可能被代理记录。可用以下只读请求确认部署，路径以实际工作目录和配置为准。

```bash
token="$(cat .cloudex-state/auth-token)"
curl -fsS -H "Authorization: Bearer $token" http://127.0.0.1:8890/api/health
unset token
```

| 请求 | 约定 |
| --- | --- |
| `GET /health` | `ok` 是控制器状态，`codexConnected` 是 Codex 通道状态。另含 `agentProvider`、`historySource`、`compressedHistory`、`messageQueue`、`streamLeaseIds` 以及运行任务、审批和输入计数 |
| `GET /models`、`GET /collaboration-modes` | 按返回能力显示模型、推理强度、速度及工作模式。切换到可能额外收费的速度前应让用户明确选择 |
| `GET /projects`、`GET /threads?archived=false` | 首页按主会话组织。递归读取 `subagents`，点开时用子会话的 ID 读取详情。仅主会话可直接输入 |
| `GET /threads/:id` | 最新 12 轮，`limit` 为 1 到 20。用 `before=nextBefore` 向前翻页，按 `hasMoreBefore` 停止。可用 `around=turnId` 定位 |
| `GET /threads/:id/turns/:turnId` | 需要时读取单轮执行详情，包括命令、工具结果和文件变更 |
| `GET /threads/:id/message-index`、`GET /search/messages?q=...` | 会话目录与消息搜索 |
| `GET /events`、`GET /threads/:id/stream` | 全局和单会话 SSE。单会话使用 `view=mobile` 减少重复事件和内联媒体 |
| `POST /threads` | 新建会话。传入 `prompt`、`cwd` 或 `noProject`，可选 `provider`、`model`、`effort`、`files`、`clientUserMessageId` |
| `POST /threads/:id/message`、`steer`、`stop` | 继续对话、引导或停止。引导和停止应传 `expectedTurnId` 防止操作落到下一轮 |
| `POST /threads/:id/fork`、`archive` | 按回合创建分支或归档。编辑重发使用 `position=before` 保留源会话 |
| `GET` 或 `POST /threads/:id/queue` | 读取、追加、编辑和控制排队消息。按客户端生成的稳定 ID 核对是否入队 |
| `GET /approvals`、`GET /inputs` | 读取挂起请求。在对应的 `/:id/respond` 请求中回传匹配的 `requestKey`。审批仅使用服务允许的选项 |
| `GET /files`、`GET /file`、`GET /review`、`POST /uploads/image` | 目录、预览、Git 变更与图片上传。浏览范围包含项目目录、已配置的额外文件根和托管附件 |

### 审批

控制通道在初始化时声明支持 `requiredHumanApproval`。旧版对端明确返回参数不兼容时，使用原能力列表重试初始化。只有收到本人明确操作后才发送审批决定。`kind=humanCommand` 要求匹配本次 `requestKey`，仅可选择对端提供的单次允许、禁止或取消，不能整场会话放行。`kind=writeStdin` 表示向已有终端输入。

命令附加权限与独立权限请求都通过 `permissionDetails` 展示网络、路径、匹配规则、排除项和扫描深度。遇到无法解释的权限时不提供允许选项。审批卡保留请求中的原始命令，核对时注意隐私。回执按独立 `receiptId` 合并，常见凭据赋值和授权头会被遮盖，不能保证识别任意命令中的全部敏感内容。回执存储失败会记录警告，已经提交的决定不会因此重发。

### 增量历史

请求最新页时使用 `?view=compact&sync=1`，保留返回页和 `syncToken`。下次带上 `&base=<syncToken>`。若返回 `retained`，先确认 `baseToken` 与本机保留的同一会话原始页匹配。对每个回合按 ID 取原始页中前 `retained[turnId]` 项，再拼接当前响应中的 `items`。没有计数的回合使用当前响应。顺序、元数据及已删除回合以新页为准。缺少原始页或计数无效时去掉 `base` 重新取完整页。不要拿已合并实时事件的界面内容做基准。

服务只在内存中保留最近 128 页指纹。进程重启、账户更新、跨会话或过期令牌会返回完整页。支持 gzip 的客户端可协商压缩，SSE 保持无缓冲。

### 断线恢复和写入

单会话重连使用 `Last-Event-ID`。按 `replay-start` 和 `replay-complete` 确认重放边界。收到 `history/changed` 或 `resetRequired` 时重读历史。重放在内存中按会话保留，单会话最多 250 条或 2 MiB。代理应关闭 SSE 缓冲并保持长连接。

工具生成的图片使用独立的 `imageArtifact` 记录，ID 通常为原工具 ID 加 `-images`。历史页与事件流使用同一标识。收到 `item/removed` 时同步清除对应记录和本地缓存。若原记录和图片分别收到移除事件，等带事件 ID 的通知到达后再推进重放游标。服务端保留的移除信息受内存窗口限制，重启后以源历史的展示状态为准。移除展示记录不会删除原文件。

支持 `streamLeaseIds` 时，每条手机订阅生成独立 UUID，在流地址添加 `lease=1&leaseId=<uuid>`，20 秒内周期性请求 `POST /threads/:id/lease?leaseId=<uuid>` 续租。旧客户端省略 ID 时仅共用旧式租期。普通无租期订阅无需续租。

每次新提交使用独立 `clientUserMessageId`。成功创建会话或分支后，首条消息仍可能返回 `sendError` 和 `sendUnconfirmed`。保留返回的会话 ID，确认结果后再决定是否重试。内存中的最近 4096 个写入标识会随进程重启丢失，不能当成持久送达保证。队列另有磁盘记录。

## 测试和打包

```bash
npm test
npm pack --workspace apps/server --dry-run
npm run pack:server
```

这些测试通过隔离目录、模拟协议和本地 HTTP 验证读写逻辑。它们不会用登录账户发送真实模型消息。
