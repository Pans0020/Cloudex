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

- 多种工具的历史同时可见时，子任务只挂在同一工具的父会话下。手机请求使用会话 ID。如果两个工具导入了相同 ID，服务在本次目录范围内隐藏冲突项，关闭该 ID 的订阅，并对相关会话的详情和消息请求返回 409。只有冲突 ID 的单会话订阅会关闭。手机上的相关审批和提问入口也会撤下，电脑端请求保留。若正在压缩 GET 响应时发现新冲突，该次读取可能返回 409，请重新读取。若请求已派发，先核对实际执行结果，避免重复发送。需要访问冲突记录时，可以在只启用相应工具的主机上查看。
- 使用 `CODEX_BIN`、`QWEN_BIN`、`CLAUDE_BIN` 可覆盖自动检测的命令。Codex 优先使用独立 CLI，再考虑桌面程序导出的路径。
- Qwen Code 导入 `~/.qwen/projects`，默认使用 `--output-format stream-json --prompt` 和 `-r {sessionId}`。可用 `QWEN_MODELS`、`QWEN_DEFAULT_MODEL`、`QWEN_COMMAND_ARGS`、`QWEN_RESUME_ARGS` 和 `QWEN_APPROVAL_MODE` 覆盖。
- Claude Code 导入 `~/.claude/projects`，默认使用 `--print --output-format stream-json --verbose` 和 `--resume {sessionId}`。可用 `CLAUDE_MODELS`、`CLAUDE_DEFAULT_MODEL`、`CLAUDE_COMMAND_ARGS` 和 `CLAUDE_RESUME_ARGS` 覆盖。各工具支持的分支、审批、计划与引导功能有差异。

## Codex 同步

默认 `CLOUDEX_HISTORY_SOURCE=cli-local`。历史目录取自 `CODEX_SESSIONS_DIR`，默认 `$CODEX_HOME/sessions`，其中 `CODEX_HOME` 默认 `~/.codex`。支持普通 JSONL、Zstandard 压缩记录和分段历史。Node 22.15+、23.8+ 或 24+ 内置 Zstandard 解压。缺少解压能力时普通 JSONL 仍可用，服务启动时会提示升级。可用时读取本地 SQLite 索引，索引失效时回退到文件。Cloudex 不改写 Codex 的历史或索引。

在 macOS 和 Linux 上，本地模式启动时可先读项目、对话和 SSE。Codex 控制通道在后台连接，完成初始化后 `codexConnected` 才为真。模型和写入请求会等待同一次初始化。握手失败、请求尚未发出时可以重试，已发出但未收到回执时仍需核对。Windows 会先确定是否使用 CLI 回退。

`CLOUDEX_HISTORY_SOURCE=api-only` 改为通过 app-server 获取历史，控制通道建立后才对外服务。控制套接字默认 `~/.codex/app-server-control/app-server-control.sock`，可用 `CODEX_CONTROL_SOCKET` 覆盖。

当 Codex 使用 `api-only` 时，`/projects`、全局 SSE 的 `ready` 和 `threads/changed` 会带上同一个随机值 `directoryScope`。这个值在控制器重新启动、上游控制连接中断或账号更新时改变，不包含账号或会话信息。客户端应丢弃旧范围的在途响应，只恢复范围匹配的目录和正文缓存。从小组件或通知打开时，同样要核对返回的标识。账号更新时会清除原账号的待审批和待输入请求，发布 `account-reset` 空目录，再重新获取可见会话。上游断线时，已有的目录或会话订阅会收到全局 `control-disconnected` 空目录通知。两种情形都会关闭原来的单会话流并撤销租期，全局流仍可发现新目录。过期的提交和账号切换时仍在压缩的旧响应会返回 409。默认的 `cli-local` 目录以电脑上的历史文件为准，不按 Codex 登录账号隔离。请将服务访问令牌交给有权读取这些文件的人。

已取得标识的客户端向同一主机发送请求时可带上 `X-Cloudex-Directory-Scope`，值为小写 UUID。它用于核对请求提交时看到的目录，仍需提供访问令牌。首次连接和重连通过不带此头的 `GET /api/health` 探测可达性，通过 `GET /api/projects` 和 `GET /api/events` 发现新范围。单会话流、续租、审批、提问和写入都应使用已核对的标识。旧客户端可以不传此头。目录不匹配会返回 409。控制器还会在等待上游连接、恢复会话、创建分支后核对范围，避免切换账号后继续发送旧消息。已发出而无法确认的写入须先检查结果。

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
| `GET /health` | `ok` 是控制器状态，`codexConnected` 是 Codex 通道状态。另含 `agentProvider`、`historySource`、`compressedHistory`、`messageQueue`、`streamLeaseIds`、`threadRename`、`threadUnarchive`、`threadGoal`、`threadReadState` 以及运行任务、审批和输入计数 |
| `GET /models`、`GET /collaboration-modes` | 按返回能力显示模型、推理强度、速度及工作模式。切换到可能额外收费的速度前应让用户明确选择 |
| `GET /projects`、`GET /threads?archived=false` | 首页按主会话组织。递归读取 `subagents`，点开时用子会话的 ID 读取详情。仅主会话可直接输入 |
| `GET /threads?archived=true` | 仅可恢复的 Codex 主会话带有 `archiveScope`。恢复时原样回传此值 |
| `GET /threads/:id` | 最新 12 轮，`limit` 为 1 到 20。用 `before=nextBefore` 向前翻页，按 `hasMoreBefore` 停止。可用 `around=turnId` 定位 |
| `GET /read-states` | 只返回当前账号可见且能持久化标记的 Codex 主会话。按 `data[threadId]` 取值 |
| `POST /threads/:id/read-state` | 提交 `{"operation":"read","expectedRevision":"…"}` 或 `operation=unread`，成功返回 `threadId`、`readState` |
| `GET /threads/:id/goal` | `threadGoal` 为真时可读取当前账户的 Codex 主会话目标。返回 `{"goal":null}` 表示未设置 |
| `GET /threads/:id/turns/:turnId` | 需要时读取单轮执行详情，包括命令、工具结果和文件变更 |
| `GET /threads/:id/message-index?q=...` | 会话目录。省略 `q` 时按轮返回问题和回复摘要，传入时搜索完整正文，匹配的问答按轮返回 |
| `GET /search/messages?q=...` | 跨项目逐条查找主会话中的问题与回复，最多返回 500 条 |
| `GET /events`、`GET /threads/:id/stream` | 全局和单会话 SSE。单会话使用 `view=mobile` 减少重复事件和内联媒体 |
| `POST /threads` | 新建会话。传入 `prompt`、`cwd` 或 `noProject`，可选 `provider`、`model`、`effort`、`files`、`clientUserMessageId` |
| `POST /threads/:id/message`、`steer`、`stop` | 继续对话、引导或停止。引导和停止应传 `expectedTurnId` 防止操作落到下一轮 |
| `POST /threads/:id/fork` | 按回合创建分支。编辑重发使用 `position=before` 保留源会话 |
| `POST /threads/:id/rename` | 提交 `{"name":"新标题"}`，去掉两端空白后限单行、1 至 200 个 Unicode 标量。成功返回 `threadId` 和 `name` |
| `POST /threads/:id/archive`、`unarchive` | Codex 归档时可传 `archiveScope` 核对范围，恢复时必传。恢复成功返回 `threadId` 和 `archived: false` |
| `GET` 或 `POST /threads/:id/queue` | 读取、追加、编辑和控制排队消息。按客户端生成的稳定 ID 核对是否入队。编辑可带原文摘要，防止覆盖另一设备的修改 |
| `GET /approvals`、`GET /inputs` | 读取挂起请求。在对应的 `/:id/respond` 请求中回传匹配的 `requestKey`。审批仅使用服务允许的选项 |
| `GET /files`、`GET /file`、`GET /review`、`POST /uploads/image` | 目录、预览、Git 变更与图片上传。浏览范围包含项目目录、已配置的额外文件根和托管附件 |

### 审阅文件

`GET /review` 为允许读取且不超过预览上限的普通文本工作文件返回 `newLineCount` 和可选的 `newContentSHA256`。后者是读取工作文件时原始字节的 SHA-256 小写十六进制值。客户端展开省略行时先核对下载的原始数据，再检查行数和差异中的新版行，避免将两次读取之间发生变化的内容拼在一起。旧版主机可能只提供行数。Git 差异和工作文件分开读取，不能保证两者在文件持续写入时来自同一时刻。

### 会话目录、分支和翻页

目录保留同一轮内的多条用户输入。任一问题或最终回复匹配时，返回整组摘要、命中片段和各自的消息 ID。响应中的 `query` 表示服务端已搜索全文。较旧的主机只返回摘要。中断或失败回合中的进展说明保留在执行过程内。读取旧记录可用 `around=turnId` 定位。跳转和撤回须同时核对会话、回合和原始消息 ID。同一条目 ID 可以跨回合复用。若 `before` 指定的回合已不存在，服务返回 409，请重新读取最新页。

远程分页会话先读取回合摘要并通过 `thread/searchOccurrences` 筛选候选。计划、引导和缺少明确最终回复的回合需要补查。结果使用原始可见消息核对空白、大小写和撤回状态。过密的命中、旧版协议或游标异常会改用常规历史读取。断线、拒绝访问、切换账号或手机取消搜索时，控制器停止为该次搜索发起后续读取。全局搜索只查可见的主会话，分支也可命中从原会话继承的内容。

`cli-local` 根据 Codex 的 `forked_from_id` 和 `history_base` 还原编辑点之前的历史。重新编辑继承的早期回合时，分界点可以落在更早的祖先。读取时沿直接来源校验分段、累计记录序号和段内字节边界。索引不齐或包含分支建立后的修订时，从普通或压缩记录里读取截至分界点的内容。原对话后续新增的回合不会并入分支。

`thread.inheritedRevision` 反映主会话及其继承内容的可见性。旧轮被隐藏或撤回时，即便最新 12 轮没有变化，客户端也能发现旧页失效。来源会话被撤回的条目从相关分支、搜索和回放中移除，打开的分支收到 `history/changed`。版本变化或不再可用时，应重新核对旧页，保留未落盘的实时输出、草稿和待确认请求。控制器把撤回标识与有容量限制的回放分开保存，版本不含正文。

### 子任务和状态更新

`GET /api/projects` 和 `threads/changed` 只把主会话列在项目下。子任务按 `subagents` 逐层挂到父级，`parentThreadId` 指向直接父级。子任务的 `canAcceptDirectInput` 为假。点开后通过 `GET /api/threads/<id>?view=compact` 读取详情。不要把没有可验证父级的子任务改为主会话，独立的编辑分支仍是主会话。

- `cli-local` 从会话记录读取父子关系，并监听正在查看的主会话和子任务。子任务结束后补写的命令也会触发刷新。
- `api-only` 只用当前账号的 app-server 列表和详情，按来源类型查找已归档及未归档的子任务。分页会话还会按祖先查询未命名任务。旧版本拒绝此筛选时保留普通列表里有明确父级的任务。相同 ID 的本机记录不能给远端会话补标题、父级或状态。
- `agentStatus` 可能为 `pending`、`active`、`waiting`、`completed`、`failed`、`interrupted`、`closed` 或 `unknown`。空闲本身不等于完成。控制器核对最近一轮，避免把同一秒内的启动回执当成完成之后的新状态。打开旧页时，顶部状态仍取自最新回合。

### 已读状态

`threadReadState` 为真时可以按需查询。`firstUnread: null` 表示已读，`{"type":"turn","turnId":"…"}` 指向最早的未读回合，`{"type":"threadStart"}` 表示用户手动标记整条会话。缺少对应条目表示该会话没有可用状态。每批最多 100 个 ID。查询使用 `currentAccountOnly` 和 `useStateDbOnly` 核实索引。主目录和正文的首次读取独立于此接口。

写入只使用用户实际看到的 `revision`，将其原样作为 `expectedRevision` 提交。即使起点相同，新回复也可能改变版本。收到 409 或提交结果不明时，先读取最新状态，后续写入须由用户重新发起。控制通道未连接时返回 503。全局 SSE 的 `readStates/changed` 只提示刷新，不传会话 ID 或内容。收到 `reset: true` 时丢弃原有标记。同一个 Codex 服务能推送变更，独立进程之间还需在目录可见时定期核对。

### 会话管理

目标查询只读取 Codex 索引和目标，既不接管会话也不启动回合。`goal` 包含 `threadId`、`objective`、`status`、`tokensUsed`、`timeUsedSeconds`、`tokenBudget`、`createdAt` 和 `updatedAt`。预算可为 `null`。状态有 `active`、`paused`、`blocked`、`usageLimited`、`budgetLimited` 和 `complete`。单会话事件流会转发 Codex 发出的 `thread/goal/updated` 与 `thread/goal/cleared`。清除事件只含会话 ID。重连或重新打开状态页时可重新查询。

Codex 主会话的重命名和恢复分别由 `threadRename` 和 `threadUnarchive` 标记支持。重命名和恢复原生归档前会核对 Codex 当前账户的会话索引和实时身份。Windows 使用 CLI 回退时只能恢复 Cloudex 本地归档。

`cliThreadUnarchive` 为真时，可通过同一归档列表和恢复接口管理已启用的 Claude 或 Qwen 主会话。客户端只显示当前 `provider` 的归档。归档及恢复传 `archiveScope=cloudex` 与对应的 `provider`，只改 Cloudex 的本地标记。旧客户端仍可用空请求体归档。

`cli-local` 模式下，手机归档使用 `archiveScope=cloudex`，只在本机隐藏会话。`api-only` 模式下，手机归档使用 `archiveScope=codex`。两种模式都可能列出 Codex 原生归档，恢复这类会话会同步更改 Codex 的归档状态。归档前服务会检查可见的主会话和子任务。若任务仍在运行或等待启动、存在待审批或待输入请求、队列正在发送消息或送达尚未确认，服务会返回 409。归档会暂停队列，恢复后需手动继续。服务在收到外部归档通知时也会暂停对应队列，在继续和实际发送前重新核对目标会话，避免旧页面继续发送。

排队消息的 `action=edit` 支持 `expectedMessageSHA256`，值为打开编辑器时原文字节的 SHA-256 摘要。使用 UTF-8 和 64 位小写十六进制，保留首尾空白及原有换行。服务写入前只比较该条消息。移动其他消息不影响编辑。若当前原文已变，服务返回 412，客户端应重新读取，保留本机草稿，待用户核对后再决定是否替换。队列已是期望值时可以确认已保存。旧客户端不带摘要时仍能写入，旧主机不会核对摘要。

参数无效时返回 422。范围或会话状态已变化时返回 409，请刷新列表后再次确认。对端明确不支持操作时返回 501。若写入后未收到回执，请先刷新并核对结果，避免重复提交。归档错误中若有 `queuePaused: true`，说明服务已暂停队列，即使归档失败也需手动继续。

### 审批

控制通道在初始化时声明支持 `requiredHumanApproval`。旧版对端明确返回参数不兼容时，使用原能力列表重试初始化。只有收到本人明确操作后才发送审批决定。`kind=humanCommand` 仅可选择对端提供的单次允许、拒绝本次或取消任务，不能整场会话放行。`kind=writeStdin` 表示向已有终端输入。

提交审批或回答问题时，`POST /approvals/:id/respond` 和 `POST /inputs/:id/respond` 都必须回传本次 `requestKey`。缺失或不匹配时返回 409，防止请求编号复用后误批其他操作或把旧答案交给新问题。未发送 `requestKey` 的旧客户端需升级后才能提交。

命令附加权限与独立权限请求都通过 `permissionDetails` 展示网络、路径、匹配规则、排除项和扫描深度。遇到无法解释的权限时不提供允许选项。审批卡保留请求中的原始命令，核对时注意隐私。回执按独立 `receiptId` 合并，常见凭据赋值和授权头会被遮盖，不能保证识别任意命令中的全部敏感内容。回执存储失败会记录警告，已经提交的决定不会因此重发。

### 增量历史

请求最新页时使用 `?view=compact&sync=1`，保留返回页和 `syncToken`。下次带上 `&base=<syncToken>`。若返回 `retained`，先确认 `baseToken` 与本机保留的同一会话原始页匹配。对每个回合按 ID 取原始页中前 `retained[turnId]` 项，再拼接当前响应中的 `items`。没有计数的回合使用当前响应。顺序、元数据及已删除回合以新页为准。缺少原始页或计数无效时去掉 `base` 重新取完整页。不要拿已合并实时事件的界面内容做基准。

已完成回合通常只返回主要消息。若主机能读取本次省略的所有过程项，回合会带有可选的 `processRevision`。这个标识只用于比较同一回合、同一种展示方式下的隐藏内容。即使 `processItemCount` 和命令 ID 没变，标识变化也应重新读取已展开的过程。主机重启会重新生成标识。旧主机或上游索引只提供部分内容时没有该字段，客户端按历史修订或更新时间核对。仍在执行的回合直接返回当前可见的完整过程。

服务只在内存中保留最近 128 页指纹。进程重启、账户更新、跨会话或过期令牌会返回完整页。支持 gzip 的客户端可协商压缩，SSE 保持无缓冲。

### 断线恢复和写入

单会话重连使用 `Last-Event-ID`。按 `replay-start` 和 `replay-complete` 确认重放边界。收到 `history/changed` 或 `resetRequired` 时重读历史。重放在内存中按会话保留，单会话最多 250 条或 2 MiB。代理应关闭 SSE 缓冲并保持长连接。

工具生成的图片使用独立的 `imageArtifact` 记录，ID 通常为原工具 ID 加 `-images`。历史页与事件流使用同一标识。收到 `item/removed` 时同步清除对应记录和本地缓存。若原记录和图片分别收到移除事件，等带事件 ID 的通知到达后再推进重放游标。服务端保留的移除信息受内存窗口限制，重启后以源历史的展示状态为准。移除展示记录不会删除原文件。

分支可能继承未打开过的父会话。远端按当前账号逐层核对来源，包括已归档的中间会话。来源暂时无法确认时，先屏蔽与撤回记录相符的回合和消息，包括独立的图片记录。来源确认后，下次读取可以显示误碰同一组标识的无关记录。

支持 `streamLeaseIds` 时，每条手机订阅生成独立 UUID，在流地址添加 `lease=1&leaseId=<uuid>`，20 秒内周期性请求 `POST /threads/:id/lease?leaseId=<uuid>` 续租。旧客户端省略 ID 时仅共用旧式租期。普通无租期订阅无需续租。

每次新提交使用独立 `clientUserMessageId`。成功创建会话或分支后，首条消息仍可能返回 `sendError` 和 `sendUnconfirmed`。保留返回的会话 ID，确认结果后再决定是否重试。内存中的最近 4096 个写入标识会随进程重启丢失，不能当成持久送达保证。队列另有磁盘记录。

在包含 Codex 的 `api-only` 主机上，控制器将队列绑定到服务端生成的目录标识。范围改变后，旧队列及未记录范围的旧版队列会暂停。服务器会先核对主会话是否仍在当前账号的未归档目录中，再允许读取旧队列或手动恢复。只有用户明确提交 `resume` 才会重新启用待发送消息。新消息不会带动旧消息自动发送。已在发送或运行中的记录按 `unconfirmed` 保留，须核对并移除后才能恢复。切换目录后才收到的回合编号仅保留在原队列文件内，对外的队列快照和事件不会包含该编号。移除跟踪记录不会停止已经开始的任务。默认 `cli-local` 继续按电脑的本地历史范围管理队列。

## 测试和打包

```bash
npm test
npm pack --workspace apps/server --dry-run
npm run pack:server
```

这些测试通过隔离目录、模拟协议和本地 HTTP 验证读写逻辑。它们不会用登录账户发送真实模型消息。
