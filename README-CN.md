<div align="center">

<img src="resources/icons/cloudex.png" alt="Cloudex 标志" width="84" />

# Cloudex

[English](README.md) | 中文

</div>

Cloudex 让你在 iPhone 和 iPad 上接着处理电脑里的编程任务。可以查看项目、核对即将执行的命令、跟进长任务，也可以从历史消息重新提问，保留原对话。

<p align="center">
  <img src="docs/design/screenshots/v13-home.png" width="30%" alt="最近对话和项目" />
  <img src="docs/design/screenshots/v13-agents.png" width="30%" alt="主会话里的子智能体状态" />
  <img src="docs/design/screenshots/v13-chat-dark.png" width="30%" alt="深色对话和输入栏" />
</p>

[界面实拍](docs/design/native-glass.md) · [iOS 构建与测试](apps/ios-native/README.md) · [服务与接口](apps/server/README.md) · [第 13 版验证记录](docs/bugfix/2026-12-31.md)

## 功能

- **找回正在做的事**。展开最近对话，可按待处理、运行中、未读或有草稿筛选。支持跨项目搜索，每台主机可分别置顶。可在支持的主机上重命名、归档和恢复主会话。iPad 支持分栏。
- **接着读回复**。Codex 支持已读同步时，点“查看全部 → 未读”可以从首条未读回复打开。长按会话手动标为已读或未读。打开会话保留原标记。
- **回到某一轮**。打开对话目录，按问题或回复查找，点结果跳到原文。书签保存在本机。点会话标题可看用量、目标和预算，主机支持时还能复制终端续聊命令。
- **查看子智能体**。点主会话顶部的子任务汇总，再点状态数字跨层级筛选。也可按名称、角色和摘要搜索。点结果可读具体过程，查看它属于哪个任务。子任务不会单独出现在首页。
- **处理多条提问**。主会话会标出每个问题来自哪个子任务。可稍后回答的问题不会打断输入。需要决定时，点选项就能看到选择结果，提交前仍可修改。
- **控制当前任务**。按主机返回的能力选择模型、推理强度、响应速度与工作模式。点“排队”等待下一轮，或从旁边的菜单立即补充当前任务。审批结果未确认时可以单独核对请求。
- **修改并重新发送**。在支持编辑的 Codex 用户消息上点铅笔，修改文字，选择保留或移除附件。发送会从这条消息之前建立分支，原会话和草稿保留。来源还在列表时，点“原对话”可直接返回。发送结果不明确时先核对历史，避免重复发送。
- **找回中断的修改**。主机重连导致编辑页关闭时，在本次启动期间重新打开原来的已发消息或排队消息，点“恢复未保存的修改”。如果其他设备也改了这条排队消息，新版主机会让你先核对两份内容，再决定是否替换。
- **检查工作成果**。浏览项目文件、预览内容和 Git 变更。审阅时可分段展开隐藏行，文件变化会提示刷新。支持照片、文件、语音输入和系统分享。
- **切换电脑**。日常对话只保持当前主机的订阅。打开主机列表或选择分享目的地时，其他电脑各自刷新，离线的电脑不会拖慢其余结果的显示。
- **跟踪进度**。小组件按主会话汇总子任务，优先显示待处理的对话。点小组件里的任务或结果通知可回到当前主机的主会话。在设置的“同步状态”中分别查看连接线路、主机检查、事件订阅、Codex 控制通道和历史来源。

## 启动电脑端

电脑端服务运行在保存会话的机器上。使用 Codex 前先安装 CLI 并完成登录。推荐 **Node.js 24 LTS**。最低版本为 Node 22，读取压缩的 `.jsonl.zst` 历史需要内置 Zstandard 解压能力，适用于 Node 22.15+、23.8+ 或 24+。可通过带认证的健康接口查看 `compressedHistory`。

### macOS 和 Linux 安装脚本

先检查[安装脚本](install-cloudex.sh)内容，建议用已配置 Git、npm 和 Node 的普通账户运行。

```bash
curl -fsSL https://raw.githubusercontent.com/Pans0020/Cloudex/main/install-cloudex.sh -o install-cloudex.sh
bash install-cloudex.sh --check
bash install-cloudex.sh
```

安装位置为 `~/.local/share/cloudex`。默认使用 Codex，后台启动并显示配对二维码。优先使用 Tailscale。若机器已部署匹配公网 IP 的证书和 Nginx，使用 root 时脚本可配置独立 HTTPS 端口、代理及防火墙规则。其他情况使用局域网地址。已有 HTTPS 代理时可指定 `CLOUDEX_PUBLIC_URL=https://你的主机`。

再次运行可显示配对信息。升级时先等任务结束，在安装目录运行 `node apps/server/bin/cloudex.js stop`，再用新下载的脚本执行 `bash install-cloudex.sh --update`。仅接受工作区干净且可快进到 `main` 的安装，兼容旧安装脚本使用的历史分支。重启时请保留原来设置的环境变量。

**同时更新手机端。** 新版主机需要通过 `requestKey` 确认这是当前的审批或提问。未回传这一标识的旧客户端会收到 409，不能提交决定。遇到这种情况，请升级客户端并重新打开待办，或在发起请求的电脑上处理。

### 已有源码

```bash
npm ci
./start-cloudex.sh                  # macOS 或 Linux
# Windows PowerShell 下运行 .\start-cloudex.ps1
```

需要后台运行时，在仓库根目录执行 `npm run cli -- serve`。使用 `npm run cli -- pair` 显示二维码，`npm run cli -- about` 查看状态，`npm run cli -- stop` 停止后台服务。请在同一目录执行这些命令。安装 npm 包后可使用相应的 `cloudex` 命令。

## 连接手机或平板

1. 在 Xcode 打开 [CloudexNative.xcodeproj](apps/ios-native/CloudexNative.xcodeproj)。可选择 iOS 17 及以上模拟器，或为主应用、分享扩展和小组件配置相同的 App Group 并签名。已配置好的 Mac 可以运行 `scripts/ios-device.sh --install` 给唯一配对的设备安装。
2. 扫描配对二维码，或填写主机地址和令牌。真机需使用电脑的局域网或 Tailscale 地址，例如 `http://电脑IP:8890`。手机的回环地址指向手机自身。
3. 选择主机并打开对话。手机先显示已缓存内容，再核对最新记录。

## 同步与隐私

- 默认 `cli-local` 模式读取 `$CODEX_HOME/sessions`，通常是 `~/.codex/sessions`。可用时借助只读 SQLite 索引。服务连接 Codex app-server 收取实时事件、控制任务。无需开启 ChatGPT 的 remote-control 云端配对。
- Cloudex 发起的任务通过 SSE 流式更新。桌面端或独立 CLI 产生的内容，需要等它发布事件或写入历史后才能同步。仅打开会话不会接管写入权，操作和审批取决于工具与当前回合的能力。
- 请保管好令牌与二维码。持有访问权限的人可以读取允许访问的文件并提交任务。优先使用 Tailscale 或 HTTPS。局域网 HTTP 明文传输。默认端口为 `8890`。直接运行 `npm run server` 且监听非回环地址时，需自行设置 `AUTH_TOKEN`。CLI 和启动脚本会管理持久令牌。
- `FILE_ROOTS` 指定项目目录和 Cloudex 托管附件之外的**额外浏览范围**。默认值为工作目录，安装脚本使用安装目录。它不能限制智能体执行的命令。建议避免指定整个文件系统。使用旧配置的服务在重启前可能仍有较宽的范围。
- 手机将连接凭据保存在设备钥匙串。草稿、附件引用和历史缓存存放在应用本地，上传图片保留在电脑上。应用切到后台后会断开前台订阅，本地通知与小组件不能保证持续实时更新。

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `PORT` | `8890` | 监听端口 |
| `HOST` | `0.0.0.0` | 监听地址 |
| `AUTH_TOKEN` | CLI 自动生成 | API 访问令牌。非回环监听时必须设置 |
| `CODEX_BIN` | 自动探测 | Codex CLI 可执行文件路径 |
| `CODEX_HOME` | `~/.codex` | Codex 配置与历史目录 |
| `CLOUDEX_HISTORY_SOURCE` | `cli-local` | 本地历史，可改为 `api-only` 通过 app-server 读取 |
| `CLOUDEX_AGENT_PROVIDER` | 自动检测，安装脚本默认 `codex` | `codex`、`qwen`、`claude`、`both`（Codex + Qwen）、`codex-claude`、`qwen-claude` 或 `all` |
| `QWEN_BIN` | PATH 中的 `qwen` | Qwen Code CLI 可执行文件路径 |
| `QWEN_MODELS` | 未设置 | 逗号分隔的 Qwen 模型 ID |
| `QWEN_DEFAULT_MODEL` | `QWEN_MODELS` 第一项 | Qwen 新会话使用的模型 |
| `QWEN_COMMAND_ARGS` | `--output-format stream-json --prompt` | Qwen headless 参数，可按版本覆盖 |
| `QWEN_RESUME_ARGS` | `-r {sessionId}` | 恢复参数，`{sessionId}` 替换为 Qwen session ID |
| `QWEN_APPROVAL_MODE` | 未设置 | 可选 Qwen 权限模式，传给 `--approval-mode` |
| `CLAUDE_BIN` | PATH 中的 `claude` | Claude Code CLI 可执行文件路径 |
| `CLAUDE_MODELS` | 未设置 | 逗号分隔的 Claude 模型 ID |
| `CLAUDE_DEFAULT_MODEL` | 未设置 | Claude 新会话默认模型 |
| `CLAUDE_COMMAND_ARGS` | `--print --output-format stream-json --verbose` | Claude headless 参数 |
| `CLAUDE_RESUME_ARGS` | `--resume {sessionId}` | 恢复参数，`{sessionId}` 替换为 Claude session ID |
| `FILE_ROOTS` | 工作目录 | 额外文件根目录，Unix 用 `:` 分隔，Windows 用 `;` |
| `CLOUDEX_PUBLIC_URL` | 自动推断 | 二维码中固定展示的服务器地址 |
| `CLOUDEX_STATE_DIR` | `.cloudex-state` | Token、审批历史等状态目录 |

## 开发

- [apps/server](apps/server) 包含 HTTP 与 SSE 服务、CLI、本地历史读取和各工具适配层。[接口与配对说明](apps/server/README.md)列出分页、增量同步、审批和实时事件的约定。
- [apps/ios-native](apps/ios-native) 使用 SwiftUI 和 UIKit，包含主应用、分享扩展、小组件和 UI 测试。运行前请查看[构建说明](apps/ios-native/README.md)。
- [packages/shared](packages/shared) 提供基础 URL 构造函数。[resources](resources) 保存图标和环境配置示例。

```bash
npm ci
npm test
npm run cli -- --help
npm run pack:server
```
