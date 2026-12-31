# Cloudex 原生 iOS 客户端

第 13 版使用 SwiftUI 和 UIKit，支持 iOS 与 iPadOS 17 及以上系统。Xcode 通过 Swift Package Manager 解析 `gitdiff`。首次构建需要能访问该依赖或已有本地缓存。

[界面实拍](../../docs/design/native-glass.md) · [电脑端配置](../server/README.md) · [验证记录](../../docs/bugfix/2026-12-31.md)

## 首次连接

在仓库根目录启动服务。使用 Codex 前先在电脑端安装并登录 CLI。

```bash
npm ci
npm run cli -- serve
npm run cli -- pair
```

1. 用 Xcode 打开 [CloudexNative.xcodeproj](CloudexNative.xcodeproj)，选择 `CloudexNative` 和目标设备后运行。
2. 在首页选择“扫描服务器二维码”。使用全局安装的命令时，`cloudex pair` 会显示配对码。使用源码时请在启动服务的同一目录执行上面的 `npm run cli -- pair`。
3. 也可手动填写地址与令牌。真机使用电脑的局域网或 Tailscale 地址，例如 `http://电脑IP:8890`。模拟器可以用 `http://127.0.0.1:8890`。允许系统的本地网络权限。

二维码含访问凭据。优先使用 Tailscale 或 HTTPS，局域网 HTTP 会明文传输。自动模式可在同一台电脑的局域网与 Tailscale 地址间切换。请将不同的电脑添加为不同主机，两个备用地址会使用同一令牌。

## 日常操作

- 首页优先列出待处理和运行中的对话。搜索框可查消息。展开项目可新建对话。iPad 支持分栏和收起侧栏。
- 主会话顶部汇总全部子智能体的状态。目录只列直属任务，选择一项就能看到公开进展和工具活动，还能继续进入下一层。子任务为只读，退出后回到主会话。
- 主对话默认只显示主要回复。点“查看过程”可回看进展和工具记录，带箭头的读取或搜索步骤可展开查看完整命令。思考摘要和用量仍按设置显示。关闭“历史过程入口”后，子任务沿用主对话的显示选项。确认请求、失败记录和附件仍可查看。
- 点审批通知会核对请求，再打开对应的主会话。子任务的审批卡标出来源。检查文件路径、网络和命令后再决定，向终端输入会单独标明。逐次人工确认、额外权限等请求须在应用内查看，无法识别的权限不提供允许选项。通知由手机本地产生，应用挂起后不能保证收到新请求。
- 点已发送消息的铅笔可修改文字，保留或移除附件。重新发送会在该轮之前建立分支，原会话及草稿保留。同一轮有多条用户输入、缺少原始消息标识或含有无法完整重发的内容时隐藏铅笔。已创建分支但未确认发送时，可到分支内核对或恢复修改内容。若连分支标识也未收到，则在原会话保留待核对记录。
- 任务进行中可以继续写下一条。点发送加入队列，长按选择“立即补充当前任务”。立即补充与停止均核对当前回合。消息显示“发送结果待确认”时，先刷新核对历史。需要修改时可将内容恢复到输入框，应用不会自动重发。
- 文件、图片、系统分享与语音输入都可以先在输入框核对。分享收件箱里的内容需选定主机和会话后再发送。照片上传后会保存在电脑端 `.cloudex-state/uploads`。
- 主机连接凭据保存在设备钥匙串，仅在本机解锁后读取。升级时先验证钥匙串写入再清除旧配置。草稿和附件引用按主机与会话分别保存在本机，新对话按工具与项目分别保存。
- 打开会话先显示缓存，再核对最新 12 轮，向上浏览时补读旧消息。切到后台时停止前台订阅，回到前台会重新核对历史。小组件显示上次同步的快照。

## 安装到真机

在 Xcode 的 Settings → Accounts 登录开发者账户。主 App、CloudexShare、CloudexWidget 要使用可签名的同一团队和 App Group。项目默认使用 `group.com.cloudex.native`。换用自己的标识时，同步修改三个目标的 Bundle ID、签名配置、entitlements 和共享容器常量。新标识会使用独立的应用数据。

连接、解锁并信任设备，按系统要求启用开发者模式。以下命令均在仓库根目录执行。

```bash
scripts/ios-device.sh --check
scripts/ios-device.sh --build
scripts/ios-device.sh --install
```

- `--check` 显示 Xcode 可见设备与签名身份数量。实际签名由构建验证。
- `--build` 执行 Release 开发签名构建，允许 Xcode 更新描述文件。主 App 和两个扩展都通过校验后，开发包保存在 `.cloudex-state/releases`。安装范围由开发描述文件决定。
- `--install` 会先构建。有多台设备时执行 `xcrun devicectl list devices`，再用 `scripts/ios-device.sh --install <设备标识>` 指定目标。

## 模拟器测试

在仓库根目录的一个终端启动隔离文件和队列服务。测试用例使用回环端口 18089、临时文件、模拟对话和独立请求，不需要个人访问令牌。

```bash
node apps/server/test/preview-fixture.js
```

在另一个终端进入客户端目录。把设备名称替换成本机可用的模拟器。建议使用专用测试模拟器，测试会写入本地偏好、草稿和缓存。保留 Xcode 默认的模拟器签名，以便覆盖钥匙串迁移。

```bash
cd apps/ios-native
xcrun simctl list devices available
xcodebuild -project CloudexNative.xcodeproj -scheme CloudexUITests \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -parallel-testing-enabled NO test
```

测试后用 Ctrl+C 停止测试服务。仅需检查网络恢复或 Markdown 时，可按 [网络探针](../../docs/bugfix/probes/ios-network-recovery.swift) 和 [渲染探针](../../docs/bugfix/probes/markdown-rendering.swift) 文件开头的命令编译，再运行生成的可执行文件。
