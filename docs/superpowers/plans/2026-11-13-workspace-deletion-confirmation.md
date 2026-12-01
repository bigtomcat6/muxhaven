# Workspace 删除确认实施计划

> 执行方式：implementer 按 checkbox 实施，完成后一次 reviewer 审阅；实质问题集中做一次 fix。不逐任务审阅，不自动 commit/push/publish/install。

**Goal:** 非空 workspace 用专用 sheet 选择迁移目的地并确认删除，避免把不定数量的目标转换成 native alert actions。
**Architecture:** 空 workspace 保留 Delete/Cancel 两按钮确认。非空 workspace 在 SwiftUI sheet 内容区使用 Picker，底部固定 Cancel/Delete workspace；直接复用现有删除接口。
**Tech Stack:** Swift 6 / SwiftPM 6.2、SwiftUI、macOS 26+ Apple Silicon、Swift Testing。
**Spec:** 本次对话已确认方案；不新增 spec，也不再请求设计批准。

## 已核对依据与假设

- 2026-11-13 核对：`main@e2c154b`，工作树干净；目标计划文件此前不存在；仅根 `AGENTS.md` 适用。
- 按全局先落地规则压缩技能模板，省去逐任务审阅和频繁提交；本文依用户要求使用中文，代码标识符保持英文。
- `Apps/MuxHavenMac/ContentView.swift:173–188`：空 workspace 为 Delete+Cancel；非空为返回各自分组、N−1 个迁移目标、Cancel，共 N+1 个 actions，N 为全部 workspace 数。
- N≥3 时超过三个 actions；`AppModel+Organization.swift:266–268` 的 `newestDirectory(in:)` 不排除已结束但保留的会话。
- 对话提供的本机日志：2026-11-13 19:19:36，app v0.1.15 build48，先报告 `more than three actions`，随后 AppKit NSAlert 布局 KVO `removeObserver` 抛 `NSRangeException`；Host 未崩。
- 上述日志不是最新 checkout 的真实删除复现；不要称作“已外部证实的系统已知 bug”。本次准备计划不执行复现、测试或构建。
- [Apple HIG alerts](https://developer.apple.com/design/human-interface-guidelines/alerts) 建议最多三个按钮。
- cmux 的[删除确认固定两按钮](https://github.com/manaflow-ai/cmux/blob/cf479288d1f0011a0a6720f35a22f9a65b3e7525/Sources/SidebarWorkspaceGroupDialogs.swift#L3-L56)，[迁移目标使用独立 Menu](https://github.com/manaflow-ai/cmux/blob/cf479288d1f0011a0a6720f35a22f9a65b3e7525/Sources/WorkspaceMergeIntoMenu.swift#L10-L20)；仅借鉴目标选择与确认分离，不等同于 MuxHaven 的删除语义。
- openai/codex 主库的 `desktop_app/mac.rs` 只是安装/启动器，不作 GUI 证据。

## 完成标准与不许碰的范围

- 保留返回各自分组及迁移到任一其他 workspace 的能力；不能截断目标，也不采用三按钮后再串第二层 sheet。
- sheet 临时选择类型为 `UUID?`，每次打开默认 `nil`；选择、取消、Escape 和关闭 sheet 均不写 metadata/preferences。
- Picker 列出 `nil`（`Strings.backToOwnGroups`）和全部其他 workspace，排除源 workspace，身份使用 UUID。
- Cancel/Delete workspace 始终是固定底部操作；Picker 的选项不成为 `confirmationDialog`/`alert` actions。
- 确认时核对源仍存在，目的地为 `nil` 或仍存在且不同于源的 workspace；失效目的地不得静默退回 `nil`，需重新明确选择后才能提交。
- 若源消失则结束本次呈现，不执行删除；取消、确认及系统 dismissal 清理现有 `deleteWorkspaceTarget`，不误清后来打开的新目标。
- 一次确认仅调用一次 `deleteWorkspace(_:sendingSessionsTo:) -> Task<Void, Never>`；关闭呈现不取消已明确提交的删除任务。
- 保留该接口现有历史分页、错误反馈及 preferences 清理行为；它仅迁移 metadata.group 和修改 preferences，不终止 PTY。
- 不改 Host/Core 分组语义、route 恢复、数据库、终端生命周期、依赖、配置或 Package.swift；不新增 XCUITest target、通用确认框架或数按钮用的纯函数。
- 不覆盖当前 app bundle，不运行 `scripts/build-app.sh`、包装测试或安装；不删除真实用户数据，不杀 app/Host/终端进程。

## 任务 1：补齐固定确认按钮文案

**文件（3 个生产文件）：**
- 修改 `Apps/MuxHavenMac/Strings.swift`。
- 修改 `Apps/MuxHavenMac/Resources/en.lproj/Localizable.strings`。
- 修改 `Apps/MuxHavenMac/Resources/zh-Hans.lproj/Localizable.strings`。

- [ ] 新增 `Strings.deleteWorkspace`，英文 key/value `Delete workspace`，简中 `删除工作区`；与已有带省略号的 `deleteWorkspaceMenu` 区分。
- [ ] 复用已有 `deleteTitle(_:)`、`deleteMessage`、`deleteEmptyMessage`、`backToOwnGroups`、`moveTo`、`cancel` 和空确认的 `delete`，不改现有菜单/其他场景文案。
- [ ] 核对两语言新 key 一致且无重复；实际 Swift 编译在任务 3 接线后验证。

## 任务 2：在现有测试补齐成功删除路径

**文件：** 修改 `Tests/MuxHavenMacTests/RetainedWorkbenchTests.swift`。
**测试接口：** 直接调用现有 `deleteWorkspace(_:sendingSessionsTo:)`，`await task.value`；不为 UI 再造 AppModel API。

- [ ] 复用并小幅扩展文件内 `NoProgressHistoryHost`：保留默认无进展行为，增加成功模式的合成 records、metadata mutation 应用/记录、terminate/forget 调用记录；必要时仅在本文件改为更贴切的私有名称。
- [ ] 使用 `AppModel(host:…, isDemo: false, preferencesStore: nil)` 和合成记录，避免 DemoHost 的 metadata 默认行为掩盖真实提交路径；需要磁盘断言时仅用临时 `PreferencesStore` 并清理。
- [ ] 添加参数化 `deletingWorkspacePreservesSessionsAndRoute`：其他 workspace 数为 0、1、2、4（总数 1、2、3、5），目的地覆盖 `nil` 及存在的指定目标；0 个其他目标只用 `nil`。
- [ ] 合并运行中及 `.exited(code: 0)` / `.naturalExit` 保留记录；断言后者令 `newestDirectory(in: .workspace(id)) != nil`，因此不是空 workspace。
- [ ] `nil` 断言返回各自 repository/directory home 分组；指定目的地断言全部源成员迁移，其他成员不变，源 workspace 及其 collapsed/muted 配置移除，其他 workspace 保留。
- [ ] 断言 session ID、recordID、process 及当前 `.session(id)` route 保持，metadata 每个源成员只迁移一次，terminate/forget 为零；成功路径包含历史页中的源成员。
- [ ] 添加 `deletingEmptyWorkspacePreservesSessionsAndRoute`：无源成员时仅清理源 workspace 配置，不影响其他会话或当前 route。
- [ ] 保留 `deletingWorkspaceStopsWhenHistoryCannotBeLoaded`；先运行定向测试记录基线。成功路径可能在旧代码已通过，不能伪称其捕获了 UI 崩溃或强造 red。

## 任务 3：UI 接线与专用小型 sheet

**文件（2 个生产文件）：**
- 修改 `Apps/MuxHavenMac/ContentView.swift`。
- 新建 `Apps/MuxHavenMac/Views/WorkspaceDeletionSheet.swift`。
**接口：** `WorkspaceDeletionSheet(model: AppModel, workspace: Workspace)`；`Workspace` 已是 `Identifiable`，不新增 presentation model。

- [ ] 保留 `SessionVisuals.swift` 菜单设置 `model.deleteWorkspaceTarget` 的入口及其现有模态互斥用途；不新增 AppModel 存储状态。
- [ ] 在 ContentView 以现有 pending UUID 解析源 workspace，并按 `newestDirectory(in:) == nil` 分流为简单确认或 `.sheet(item:)`；同一 pending 不能同时驱动两种呈现。
- [ ] 空确认只保留 Delete/Cancel，复用 `Strings.deleteEmptyMessage`；使用呈现时捕获的源 ID，避免 dismissal 清空 pending 后动作读不到目标。
- [ ] 非空 sheet 用 `@Bindable var model: AppModel`、`let workspace: Workspace`、本地 `@State private var destination: UUID? = nil`；每次呈现重置，包括取消后重开同一 workspace。
- [ ] 标题复用 `Strings.deleteTitle(_:)`，内容使用 `Strings.deleteMessage` 和带 `Strings.moveTo` 标签的 Picker；nil tag 与其他 workspace tag 都明确为 `UUID?`，目标按现有 workspace 顺序完整展示。
- [ ] 按附近 `RecoveryForm` 的内容区/底部布局组织小型 sheet，底部固定 Cancel 和 destructive `Strings.deleteWorkspace`；Cancel 支持 `.cancelAction`。
- [ ] 源不存在时结束呈现；目标失效时禁用确认直到选回 nil 或有效目标，确认动作再检查一次。不要改写现有删除接口的分组规则。
- [ ] 提交前同步锁住/消费本次确认并清理对应 pending，再调用一次既有删除接口并关闭 sheet；不 await 后才防重，也不在 `onDisappear` 取消返回的 Task。
- [ ] 所有取消和系统 dismissal 路径只清理本次 pending；onDismiss 不得无条件清掉后来设置的新目标。此清理留在 View 层，不扩大 model 职责。
- [ ] 选择状态/呈现生命周期由下节原生交互验收；模型测试只覆盖已存在的真实删除接口，不加无实际复用的测试专用抽象。

## 任务 4：针对性检查、原生隔离验收与一次审阅

- [ ] 执行时先读取 `tart-macos-ci` 并运行 `python3 ~/.agents/skills/tart-macos-ci/scripts/tart_ci.py doctor`；优先用兼容的 disposable VM。忙碌排队不是回退理由；不可用时报告具体原因，沿用获授权的隔离环境，不接管用户桌面。
- [ ] 从仓库根目录先跑 `swift test --no-parallel --filter RetainedWorkbenchTests`，再跑 `swift test --no-parallel --filter WorkspaceLaunchDirectoryTests`；确认新断言确实执行。
- [ ] 最终跑 AGENTS 要求的 `swift test`（按 README 串行策略使用 `swift test --no-parallel`）、`swift build`、`swift build --product MuxHavenMac`，以及 `git diff --check`；VM 用 `tart_ci.py run --source "$repo" -- …` 保留这些实际命令及源码身份。
- [ ] 在隔离原生 macOS 窗口用合成数据/独立 app-host 环境验收；不复用个人 preferences/数据库/socket。先记录候选 app/Host 身份，未建立隔离则报告 blocked，不在真实工作区试删。
- [ ] 原生矩阵覆盖其他 workspace 数 0、1、2、4：每次默认 nil、全部目标可选、底部始终固定两个操作；至少总数 3 和 5 时完成实际呈现与确认，检查无相同 AppKit actions 警告/崩溃。
- [ ] 原生覆盖空 workspace 的两按钮确认、只有已结束保留记录的非空 sheet、nil 返回 home 分组及指定目标迁移；选择后 Cancel/Escape/关闭再重开均不留选择且不写数据。
- [ ] 原生覆盖源/目的地失效的上述边界及 pending 清理，确认不可重复提交；保留当前会话 ID/route，检查当前终端焦点和输入仍可用，不引入终端销毁重建。
- [ ] 英文及简中文案均检查；将模拟数据证据标成 simulated。模型测试、源码 action 计数或编译通过均不能当作原生无崩溃证明；本次/历史已通过的测试也不能代替修复后验收。
- [ ] implementer 完成后统一交 reviewer 审阅行为、类型、pending 清理及范围；实质问题集中一次 fix，并重跑受影响检查。交接仅报修改、命令结果、原生证据及 blocked/notRun，不自动提交或发布。

## 顺序、并行与待决事项

- 任务 1 和任务 2 修改文件互不重叠，可并行；任务 3 在二者完成后串行接线，不为并行拆出额外任务。
- 任务 4 使用集成后的同一源码版本；仅不修改源码的检查可以并行，失败若需改动则回到所属任务集中修复。
- 不以调研、复现或长验证作为落地前置；若执行时某项预计超过 15 分钟，届时一次询问“落地和验证同时进行”或“先验证再落地”，说明验证内容和预计时长。
- 若选同时进行，将长验证作为独立并行轨道，落地标“试用”，问题以修复任务返回；若选先验证，则只验证并报告后等安排。此处不预设用户选择。
- 当前无必须另行决定的 consequential decision；原生环境可用性、SwiftUI 在目标系统的实际呈现及修复后无崩溃尚未验证。
