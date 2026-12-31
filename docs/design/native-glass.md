# Cloudex 第 13 版界面

打开 Cloudex，先看哪条对话在等你。进入对话，先读回复，需要追查时再打开执行过程。

![首页、子智能体目录和深色对话的 iPhone 模拟器实拍](screenshots/v13-overview.png)

本版按 Oil UI 流程重新整理原生界面。画面来自 iOS 27 模拟器上的 SwiftUI 和 UIKit 应用，使用隔离测试数据。上图将三个页面并排展示，下表保留各自的完整截图。

## 首页和会话

| 页面 | 交互 |
| --- | --- |
| [首次配对](screenshots/v13-connect.png) | 未连接时提供电脑端配对命令、复制按钮、扫码和手动连接入口。 |
| [浅色首页](screenshots/v13-home.png) · [深色首页](screenshots/v13-home-dark.png) | 最近对话最多显示三条，待处理和运行中的对话优先。项目行显示名称、会话数和必要的状态。搜索与新建放在底部。 |
| [深色会话](screenshots/v13-chat-dark.png) | 用户消息靠右，回复使用整行正文。过程按实际顺序展开，工具和模型选择留在输入区。 |
| [待审批](screenshots/v13-approval.png) | 同一处显示原因、命令、工作目录及本次允许的选项。 |
| [修改并重新发送](screenshots/v13-editor.png) | 铅笔打开独立编辑页，预填文字和可重发的附件。键盘弹起时仍能核对分支说明和顶部操作。 |
| [发送结果待确认](screenshots/v13-unconfirmed.png) | 网络中断时保留请求，核对后可以恢复到输入框。原有草稿与新输入的文字都保留。 |

## 从主会话查看子智能体

1. [主会话入口](screenshots/v13-agent-summary.png) 汇总整棵子树，显示运行中、已完成、失败、中断等状态。
2. [状态目录](screenshots/v13-agents.png) 只列直属子任务。有下一层的条目单独标明数量。数字和文字与颜色、图标配合，未知状态单独显示。
3. [只读详情](screenshots/v13-agent-history.png) 展示子任务的输入、公开摘要、工具活动和回复。可继续打开下一级。关闭详情后回到原会话，保留未发文字、附件和阅读位置。
4. [同一任务完成后](screenshots/v13-agent-complete.png)，标题状态与正文同步更新。点“查看过程”可读此前的命令和过程消息。以上四张截图来自同一次端到端测试，状态由电脑端追加测试记录触发。

## 不同设备与辅助功能

- [iPad 分栏](screenshots/v13-ipad.png) 和手机共用项目列表。选中行与右侧标题对应，收起侧栏后可切回双栏。
- [小屏英文大字号](screenshots/v13-accessible.png) 使用换行显示长项目名。连接按钮和状态说明可移至下一行，搜索栏有独立背景。
- [CloudexTheme.swift](../../apps/ios-native/CloudexNative/CloudexTheme.swift) 统一浅色暖白、深色炭灰、青绿主操作与琥珀色待处理状态。优先保证主要操作有 44 pt 触控区域。重复滚动的行使用轻量填充，系统材质用于少量固定控件。支持系统的降低透明度、提高对比度和减少动态效果设置。
- [NativeChatList.swift](../../apps/ios-native/CloudexNative/NativeChatList.swift) 保持滚动位置。流式输出只更新变化的行，阅读前文时提供返回最新消息的入口。

## 复现和历史资料

[构建与运行测试](../../apps/ios-native/README.md) 后，在 Xcode 测试报告的 Attachments 中查看截图。[验证记录](../bugfix/2026-12-31.md) 说明测试范围和性能口径。

早期视觉参考保留在 [玻璃方案](cloudex-glass-concept.png)、[首页探索](cloudex-home-concept-v2-edited.png) 和对应的[玻璃提示词](glass-ui-prompt.md)、[首页提示词](cloudex-home-v2-prompt.md)、[首页修改提示词](cloudex-home-v3-prompt.md) 中。第 9 版移除了“轻点展开对话”，第 11 版增加了子任务目录，第 12 版加入了编辑重发。第 13 版沿用这些交互决定，当前运行效果以本页实拍为准。
