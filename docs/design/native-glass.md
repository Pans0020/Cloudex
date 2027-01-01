# Cloudex 第 13 版界面

打开 Cloudex，先看哪条对话在等你。进入对话，先读回复，需要追查时再打开执行过程。

![首页、子智能体目录和深色对话的 iPhone 模拟器实拍](screenshots/v13-overview.png)

本版按 Oil UI 流程重新整理原生界面。手机画面来自 iOS 27 的 iPhone 18 Pro 模拟器，使用隔离测试数据。手机实拍来自 `a550c59` 的完整界面测试。此后手机端改动集中于会话同步与状态判断，页面布局未变。上图将三个页面并排展示，下表保留各自的完整截图。

## 手机界面设计

- **使用场景**　用户单手拿着 iPhone 18 Pro，在 402 × 874 点的屏幕上接续电脑里的工作。
- **操作顺序**　首页优先露出待办和最近会话，点一行进对话。正文让出足够宽度给回复，发送靠近右手，过程与分支操作降低视觉权重。
- **结构**　沿用 iOS 导航、列表和抽屉。主会话里保留可见的子任务入口，按状态追查时不用退出对话。
- **布局**　首页和目录以 16 点为两侧基准，组内图标、标题与右侧状态各自排成一列。聊天区围绕正文和输入框两端对齐，固定工具不遮盖历史。
- **视觉**　采用系统苹方和 SF Pro，标题半粗，数字等宽，命令用等宽字体。雾灰与炭灰承托列表，沿用 Cloudex 图标和青绿操作色，选中时同色浅填充，琥珀色标出待确认事项。
- **反馈**　首次进入沿用系统导航转场，按下控件即时反馈，展开时箭头改变方向。空列表、载入、失败、重试和完成分别显示对应文字或符号。减少动态效果时保留颜色和文字变化。

## 首页和会话

| 页面 | 交互 |
| --- | --- |
| [首次配对](screenshots/v13-connect.png) | 未连接时提供电脑端配对命令、复制按钮、扫码和手动连接入口。 |
| [浅色首页](screenshots/v13-home.png) · [深色首页](screenshots/v13-home-dark.png) | 最近对话最多显示三条，待处理和运行中的对话优先。项目行显示名称、会话数和必要的状态。搜索与新建放在底部。 |
| [按标题搜索](screenshots/v13-search.png) | 项目内没有副标题的结果将图标、名称和时间居中对齐。放大字号后，时间可换到下一行。修改查询词时，旧的消息片段立即退出列表。 |
| [深色会话](screenshots/v13-chat-dark.png) | 用户消息靠右，回复使用整行正文。过程按实际顺序展开，工具和模型选择留在输入区。 |
| [回复中的表格](screenshots/v13-table.png) · [横滑到末列](screenshots/v13-table-scrolled.png) · [深色大字号](screenshots/v13-table-large.png) | 普通字号的两列和三列表格在正文宽度内等分。长内容换行，同一行以最长的单元格为准。列数较多时，底部短线提示当前可见范围。左右滑动后停在完整列上。 |
| [列对齐与命令](screenshots/v13-table-aligned.png) | 作者指定的标题和单元格可以左对齐、居中或右对齐。图中任务名称靠左，状态居中，数量靠右。日志前缀末尾的竖线、代码里的管道符和换行都留在单元格中。 |
| [待审批](screenshots/v13-approval.png) | 同一处显示原因、命令、工作目录及本次允许的选项。 |
| [逐次确认](screenshots/v13-human-review.png) | 网络、写入路径和禁止访问的文件分行显示。卡片内的“仅允许本次”“拒绝本次”“取消任务”各占一列。下方的模式菜单控制后续任务，停止按钮标明影响本轮。大字号下审批按钮纵向排列。 |
| [核对审批结果](screenshots/v13-approval-recovery.png) | 提交后没收到明确回执，可直接打开连接设置，或让主机重新列出待处理请求。核对时只读取状态。待审批项仍存在时，再由用户做决定。 |
| [审批记录](screenshots/v13-approval-receipt.png) · [重开后复核](screenshots/v13-approval-reopened.png) · [核对后已不再待批](screenshots/v13-approval-checked.png) | 有明确回执时，点记录可以查看权限、目录与经过主机处理的命令。第二次请求即使沿用同一编号，仍会保留独立记录。没有回执时不会猜测执行结果。若电脑仍标为等待，手机会提示核对任务状态。 |
| [子任务提问](screenshots/v13-questions.png) · [回答选项](screenshots/v13-question-choice.png) | 主会话中每个问题标出来源。选项与说明放在同一行，整行可点，选中后出现对勾。允许自填时，可以输入其他答案。 |
| [输入期间收到问题](screenshots/v13-question-quiet.png) | 主机允许稍后处理的问题以青绿色显示，键盘和输入框仍然可用。必须回答的问题使用琥珀色。 |
| [跨项目搜索](screenshots/v13-search-jump.png) | 更换关键词会撤下上一次命中的消息。点正文片段跳到包含该消息的回合。 |
| [修改并重新发送](screenshots/v13-editor.png) | 铅笔打开独立编辑页，预填文字和可重发的附件。键盘弹起时仍能核对分支说明和顶部操作。[修改后的分支](screenshots/v13-branch.png)保留独立历史，可返回原对话。 |
| [恢复已发消息的修改](screenshots/v13-edit-recovery.png) · [恢复排队消息的修改](screenshots/v13-queue-recovery.png) | 主机重连导致编辑页关闭后，再次打开原消息会先显示原文。点击“恢复未保存的修改”取回文字和保留的附件，核对后再发送或保存。 |
| [发送结果待确认](screenshots/v13-unconfirmed.png) | 网络中断时保留请求，核对后可以恢复到输入框。原有草稿与新输入的文字都保留。 |

## 处理任务与查找记录

| 入口 | 操作与结果 |
| --- | --- |
| [最近对话 → 查看全部](screenshots/v13-filters.png) | 按待处理、运行中、未读或有草稿筛选。一个主会话只占一行，深层子任务的请求优先于运行状态。 |
| [未读](screenshots/v13-unread.png) · [长按菜单](screenshots/v13-unread-menu.png) | 收到具体回合时，从那一轮的回复开始读。打开对话不改变标记。可长按或向右滑手动更改。另一设备已修改时，先核对最新状态。 |
| [对话标题](screenshots/v13-goal.png) · [用量明细](screenshots/v13-usage.png) | 查看工作目录、模型、用量和上下文空间。若 Codex 提供目标与预算，页面还会显示当前进度和已用时间。 |
| [对话目录](screenshots/v13-directory.png) · [书签](screenshots/v13-bookmark.png) | 搜索问题或回复，点命中片段跳到那一轮。点书签留在本机，点“回到最新”返回最新页。读前文时，新回复不会替换眼前的内容。 |
| [目录搜索](screenshots/v13-directory-search.png) · [文件](screenshots/v13-files.png) · [电脑附件](screenshots/v13-file-picker.png) | 带着搜索词切到文件页，键盘收起。回到目录继续查找。文件页与附件选择器共用路径栏，点上级目录可直接返回。 |
| [无项目时选择附件来源](screenshots/v13-attachment-source.png) | 按项目名和目录选取电脑附件，保留草稿与原工作目录。没有可选项目时显示空状态。 |
| [审阅](screenshots/v13-review.png) · [文件已变化](screenshots/v13-review-changed.png) | 隐藏的上下文每次最多展开 48 行。首次读取时用新版主机提供的文件摘要核对内容。旧版主机回退到已知的行数和差异内容。核对失败时提供刷新入口。 |
| [会话菜单](screenshots/v13-rename.png) · [已归档](screenshots/v13-archive.png) | 在兼容的主机上重命名或归档。恢复时会显示本机归档或 Codex 归档的范围。队列需要手动继续。 |
| [运行中发送](screenshots/v13-queue-options.png) · [修改排队消息](screenshots/v13-queue.png) | 点“排队”等待下一轮。要立即补充当前任务，可点旁边的下拉箭头或长按“排队”。修改后的文字在断线时保留，误下滑不会关闭编辑页。 |
| [排队消息对照](screenshots/v13-queue-comparison.png) · [长消息](screenshots/v13-queue-comparison-long.png) · [查看全文](screenshots/v13-queue-comparison-detail.png) | 如果另一台设备先改了同一条消息，页面在上方显示队列里的新内容，下方保留正在编辑的文字。点“查看全文”再返回可接着改。替换前要确认，期间再次改动会重新显示对照。需配合新版主机。 |
| [原排队消息已移除](screenshots/v13-queue-retired.png) | 另一台设备在回执到达之前取消了排队。原位置改为复制入口，编辑内容仍可取用，不会新建排队项。 |
| [主机概览](screenshots/v13-hosts.png) · [系统分享](screenshots/v13-share.png) | 其他主机分别返回结果。按电脑、项目或对话名筛选。可切换本地预览，图片须确认主机与会话后才会上传。导入成功后保留为草稿。 |
| [设置 → 同步状态](screenshots/v13-diagnostics.png) | 区分主机是否可达、事件流是否订阅、Codex 控制通道能否响应、历史从哪里读取。 |

## 从主会话查看子智能体

1. [主会话入口](screenshots/v13-agent-summary.png) 汇总整棵子树，显示运行中、已完成、失败、中断等状态。
2. [状态目录](screenshots/v13-agents.png) 默认只列直属子任务。有下一层的条目单独标明数量。数字和文字与颜色、图标配合，未知状态单独显示。[五种状态](screenshots/v13-agents-five.png)时，首行三项，次行两项，两排左右边缘对齐。筛选[等待中的子任务](screenshots/v13-agents-waiting.png)后，入口仍停留在原位。没有摘要的行将图标、名称和状态垂直居中。
3. [点顶部的状态数字](screenshots/v13-agents-dark.png)可跨层级筛选，再点一次取消状态筛选。也可按名称、角色或摘要搜索，或从右侧菜单选择状态。[筛选已完成](screenshots/v13-agents-completed.png)后，嵌套任务会标明上级路径。打开“运行中”的一项，即使它已完成也能继续阅读。回到[当前没有运行中任务的列表](screenshots/v13-agents-no-match.png)，同一任务重新启动时会再次出现。
4. [只读详情](screenshots/v13-agent-history.png) 默认显示子任务的输入、工具活动、公开进展和回复。标题与目录使用相同的状态图标。关闭详情后回到原会话，保留未发文字、附件和阅读位置。
5. [同一任务完成后](screenshots/v13-agent-complete.png)，标题状态与正文同步更新。[查看过程](screenshots/v13-agent-expanded.png)收起时使用次要文字，保留 44 点高的触控区域。点开后在原处显示此前的命令和进展。思考摘要和统计数据仍按个人偏好显示。
6. [补到的工具记录](screenshots/v13-agent-command.png) 会出现在已展开的过程中。读取和搜索步骤先显示文件名或目标，展开后可选取并复制服务端提供的命令。上面三步的截图来自同一次端到端测试。电脑端向隔离历史文件追加测试记录，触发界面更新。

## 手机输入与辅助功能

- [输入长草稿](screenshots/v13-keyboard.png)时，键盘上方保留可读的对话区域。[向下滑动收起键盘](screenshots/v13-keyboard-dismissed.png)后，输入框保留草稿，可以继续阅读前文。
- [显示用量](screenshots/v13-toolbar.png)时，工具栏为上下文按钮保留完整宽度。选择[名称较长的模型与速度](screenshots/v13-model-speed.png)时，放不下的工具改为两行，附件、语音与审批模式仍在第一行。
- [iPhone 英文大字号](screenshots/v13-accessible.png) 使用换行显示长项目名。连接按钮和状态说明可移至下一行，搜索栏有独立背景。[大字号对话](screenshots/v13-accessible-chat.png)将执行模式和模型选择分行放置。[会话筛选](screenshots/v13-accessible-filters.png)按屏幕宽度排列按钮，优先保持标签完整。
- 主会话底部同时出现两个提问时，两个按钮的触控区域相互独立。点“稍后”会在当前运行的应用内暂存普通答案。请求结束、更换标识或切换主机时清除。密码类回答不暂存。
- [小组件](screenshots/v13-widget.png)与[英文大字号布局](screenshots/v13-widget-large-en.png)显示主机、最后同步时间和主会话计数。点任务链接时核对主机和会话。这里使用 SwiftUI 的 ImageRenderer 在模拟数据上预览组件排版。WidgetKit 的真机刷新和锁屏呈现仍取决于系统。
- [CloudexTheme.swift](../../apps/ios-native/CloudexNative/CloudexTheme.swift) 统一浅色暖白、深色炭灰、青绿主操作与琥珀色待处理状态。优先保证主要操作有 44 pt 触控区域。重复滚动的行使用轻量填充，系统材质用于少量固定控件。支持系统的降低透明度、提高对比度和减少动态效果设置。
- [NativeChatList.swift](../../apps/ios-native/CloudexNative/NativeChatList.swift) 保持滚动位置。流式输出只更新变化的行，阅读前文时提供返回最新消息的入口。

## 界面走查

独立视觉评审 `oil_visual_blind` 只看首版实拍，给出 8/10。评审后调整了单行时间的对齐、审批与停止的主次，以及对子任务描述反复抄写标题的演示数据。实际会话保留主机给出的角色和任务说明。

第二位独立视觉评审者 `oil_visual_second` 看了上一轮调整后的 20 张画面，给出 8/10。保留首页与项目一致的琥珀色待处理状态、16、32 和 80 点的起始位置，以及报错时保留命令与权限的设计。随后将“查看过程”改为行内入口，区分拒绝本次和取消任务，并让审批核对结果与背景提示指向一致。两次评分均针对当时的静态画面。

第三次独立盲评 `oil_visual_final` 检查了 23 张亮色、深色和操作中画面，给出 8/10。评审建议保留首页待办和项目的颜色呼应，以及完成后以回复为主的阅读顺序。实拍复核后，将成组问题的间距改为 8 点，保留最小 44 点的按钮高度。键盘弹出并收到第二条提问时，示例中的两行短回复仍能完整读到。“查看过程”展开和收起时，图标、标题和箭头保留位置，详情显示在下方。静态图无法评估滚动手感，长回复或多条长问题在小范围内仍需要滚动阅读。

独立交互走查 `oil_ux_blind` 在隔离的原生界面中自行选择了审批流程。走查者从首页找到待办、核对权限、尝试允许，遇到服务器地址无效后进入设置和同步状态，再回到原对话。第一轮未接入审批服务，只完成到故障定位。本机走查记录保存在 `.cloudex-state/releases/Cloudex-13-review/oil_ux_blind/` 的 `steps.jsonl` 与 `view-00.png` 至 `view-10.png`。后续用回环服务独立复测请求未受理和请求已受理但回执丢失两种情况。评审反映这一次操作，不代表所有用户体验。

第二次交互走查 `oil_ux_second` 使用与真实主机隔离的演示版。走查者找到“更新离线地图资源”，核对权限、点“仅允许本次”，再回首页确认对话和项目的待处理标记都已消失。走查者想复核权限时，在演示里找不到回执，“审阅”还提示无效服务器。演示数据已补上可展开的审批记录，以及可在“审阅”和“文件”页查看的离线示例。实际审批记录与 Git 文件差异分别保留在原对话和审阅页。本机过程记录在 `.cloudex-state/releases/Cloudex-13-review/oil_ux_second/`。

## 复现和历史资料

[构建与运行测试](../../apps/ios-native/README.md) 后，在 Xcode 测试报告的 Attachments 中查看截图。[验证记录](../bugfix/2026-12-31.md) 说明测试范围和性能口径。

早期视觉参考保留在 [玻璃方案](cloudex-glass-concept.png)、[首页探索](cloudex-home-concept-v2-edited.png) 和对应的[玻璃提示词](glass-ui-prompt.md)、[首页提示词](cloudex-home-v2-prompt.md)、[首页修改提示词](cloudex-home-v3-prompt.md) 中。第 9 版移除了“轻点展开对话”，第 11 版增加了子任务目录，第 12 版加入了编辑重发。第 13 版沿用这些交互决定，当前运行效果以本页实拍为准。
