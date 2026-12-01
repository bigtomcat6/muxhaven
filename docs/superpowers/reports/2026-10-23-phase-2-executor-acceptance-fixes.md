# Phase 2 执行方验收修复交接

日期：2026-10-23；分支：`feat/ui-shell`；当前 HEAD：`d5a088fcca488657796d3e2fb6e9f17c6a975706`。
本次仅按用户明确授权用中文整合实施文档，不新增设计、规格、计划或行为；没有重新运行测试或构建。
**RC1、RC4、RC3 的实现及 Hook 测量修复已交付；RC2 仅准备好用户采集说明。Phase 2 尚未通过验收。**
[run 1 验收记录](2026-10-22-phase-2-acceptance.md)及其 FAIL/BLOCKED 原样保留；本文不把失败用例改成 PASS。

## 已交付的本地提交

| 提交 | 内容 | 交付边界 |
| --- | --- | --- |
| `5b147a4` | RC1：交互登录 shell 查找及旧 Host fixture 迁移 | 不等于 L01/L06/L07 人工复验 |
| `d24887a` | RC4：保留原本未设置的 `ZDOTDIR` | 不等于 T05 人工复验 |
| `843b087` | RC3：首次 OpenCode 订阅的有界启动等待 | 执行用户明确批准的策略，不证明实际验收首错 |
| `7eb967a` | Hook 测试计时修复 | 无生产 Hook 改动、无预算豁免 |
| `d5a088f` | RC2：用户采集 checklist 与说明 | **不是 adapter 修复** |

## RC1、RC4、RC3 的实际行为与限制

- **RC1：**使用 `$SHELL -l -i -c`，仅固定 harness 名进入命令；从任意启动/退出噪声中只接受唯一、完整、LF 终止的 `__MUXHAVEN_PATH__` marker 行。重复、缺失、不完整或非法 payload 均 fail closed，仍验证普通绝对可执行路径。
- 原 **5 秒、16 KiB stdout（含噪声）、4096-byte 路径**上限不变；stdin 为 `/dev/null`，stderr 丢弃，取消/超时仍 kill/reap 自有 child。缓存、single-flight 和公共 API 不变。
- **RC4：**私有 missing-state 标记让原本 UNSET 的 `ZDOTDIR` 在父 shell、四个 startup 阶段、一次性 startup/typed harness 及其 child 中仍未设置；关闭 RCS 的提前退出也恢复该状态。
- 显式 HOME/custom 目录仍保留并导出；显式空值继续沿用旧的归一化为 HOME 政策，不借此重设计空值语义。Core 合同与 UI 未改。
- **RC3 证据：**既有私密采集的脱敏结构记录确认 `/event` 存在，含 **656 个 JSON frames**及 legacy permission ask/reply；不是因为缺少 `/api` 前缀而换 endpoint。
- 合成 Monitor → Router 回归证明“monitor 先启动、provider 尚未监听”可能先 lost，之后成功订阅也无法恢复；**实际 acceptance run 的第一个网络错误未被观测到**，因此不能认定这就是现场根因。
- **用户明确批准的新策略：**从首次 `signals()` 起计单调时钟 **5 秒总启动预算**，仅首次有效订阅前的 `cannotConnectToHost` 可在期限内退避等待；不是每次重试各给 5 秒，也不是复用 locator 预算。
- 有效订阅仍须同一 loopback `/event`、HTTP 200、`text/event-stream`；4999 ms 可接受，5000 ms 及之后 lost。独立 deadline 覆盖无 headers 挂起；其他初始错误立即 lost 并结束宽限。
- 已订阅后的 EOF/错误仍立即 lost，Router 的 lost latch 不变；后续成功 headers **不是权威恢复**。stop/旧 generation 隔离保留。
- 本轮不扩展公共 API、adapter binding、capabilities、questions 或 snapshot；不新增 health 探测或 config override，不暗改 Core/UI。

## TDD 与历史失败：保留，不豁免

本节引用各阶段原始报告/日志，不把后来的绿色覆盖先前失败。

| 阶段 | 当时真实结果 |
| --- | --- |
| RC1 RED | 20 tests / 1 suite，24 issues |
| RC1 原始全量 | 466 tests / 49 suites，4 个失败测试函数、7 issues：旧 LocalTerminalHost fixture 合同不兼容，加 Hook **262.458875 ms >250 ms** |
| RC1 fixture 跟进 | 仅迁移 fake shell 的新 argv/marker 合同，原断言与限制保留；迁移与 RC1 同在 `5b147a4`，随后该版本 466 tests 通过 |
| RC4 全量 | **469 tests / 49 suites**，109.400 s，通过 |
| RC3 最终全量 | **479 tests / 49 suites，FAIL**，113.742 s；唯一失败为 Hook **260.265875 ms >250 ms** |
| RC3 较早全量 | 自审修改生产代码之前的 479 tests 绿色，**不能替代最终失败**；最终聚焦 34 tests / 2 suites 通过 |

Hook 受控旧实现 RED：立即退出 child 的独立退出时间 **4.202417 ms**，旧 query elapsed 却为 **359.284042 ms**，证明旧测量混入父 async task 的延后观察。
修复仅在测试中用同一原生 Thread 执行 spawn → wait/reap，起点仍在 spawn 前；wait 返回立即冻结 elapsed，**先于 async caller 恢复及输出文件读取**，不扣估算值、不预热。
真实慢 child 的负对照仍以原 `<250 ms` 门槛失败：**412.8265 ms**，RED 日志保留；另有 **2 秒 owned-child kill/reap、ECHILD** 回归。未提高 250 ms 阈值，未修改生产 Hook。
历史 262/260 ms 两次失败缺少独立退出时间戳，不能追认是假阳性；测量仍受 OS 调度影响，不是硬实时或所有机器完全冷启动的证明。

## 独立审查与最终验证的来源

控制者已整合实际独立 reviewer 的纯文本返回：RC1/RC3/RC4 + kit 相对 `70636a7` 的差异未见实质问题；Hook diff 由另一 reviewer **Approve**，该 reviewer 未运行测试。
这些返回不是本文作者自审，也没有现成的单一最终 validation report；不虚构 reviewer/tester 文件或链接。下面是独立 tester 的实际日志及控制者返回，不是本次文档操作重跑。

独立 tester 在 HEAD `70636a7`、执行方当时未提交修复与 owner dirty 同时存在的 **current tree** 上验证。执行方修复现已提交，owner 改动仍未暂存；本次写文档前复算 **181 文件**指纹与其完全一致：
`d3f5b45ef7da962fd5e74e276c40521a6c4f53cd4e0dadcd268dfafee31ea82f`。
方法：按 path 排序，将 path、bytes、SHA-256、mode 记录编码为 canonical JSON 后 SHA-256；不能只用旧 HEAD 归属测试结果。tester 当时 **681/681 保护项不变，staged diff 为 0**。

| 独立检查 | 实际结果 | 本地日志名（共同前缀 `acceptance-final-validation-`） |
| --- | --- | --- |
| 裸 Swift 全量 | **482 tests / 49 suites，108.336 s，exit 0** | `swift-test.log` |
| 聚焦回归 | **168 tests / 7 suites，exit 0** | `focused.log` |
| `swift build` / 两个 debug products | 均 exit 0 | `build.log`、`mac-product.log`、`hook-product.log` |
| 隔离内存预算 | child delta **21,725,208 <67,108,864 bytes**，exit 0；不是整个 Host/峰值内存 | `budget.log` |
| 精确 Linux source-copy | compile/link **77.18 s，exit 0；零 runtime 测试** | `linux.log` |
| Native publication | **7 tests，exit 0** | `publication.log` |
| 严格 bundle | 原位及 relocation 签名/资源、owner `Strings` 英中两语言、Hook isolation 均通过，exit 0 | `bundle.log` |

Linux 所用命令（本次未执行）：
```sh
docker run --rm -v "$PWD":/src:ro swift:6.2 sh -c 'mkdir /work && tar -C /src --exclude=./.build --exclude=./.swiftpm -cf - . | tar -C /work -xf - && cd /work && swift build --build-tests -j 2'
```

独立 capture Python **首次失败**：63 tests，**68 error records / 55 个失败函数，exit 1**。tester 把 fixture TMPDIR 放进 Git 仓库的 ignored 目录，安全 guard 正确拒绝：38 条 repository/probe guard、30 条 any-Git guard；不是应放宽的产品限制。
原日志 `acceptance-final-validation-capture-python.log` 完整保留。经新授权的有界环境纠正，独立 tester 将 HOME/TMPDIR 改为批准的 workspace 外位置，**不改源码、不绕过 guard、不筛选测试**：**63/63，1.381 s，返回 exit 0**，新日志 `acceptance-final-python-external.log`。
这不是相同环境下重试至绿或 waiver；先前 Swift 482 已通过，纯 Python fixture 环境纠正后未再跑 Swift，也不需要声称有新一轮 Swift 结果。bundle 使用 fake HOME，**没有实际应用安装**。

本地证据位于 `.superpowers/sdd/2026-10-21-phase-2-v0-1-preview/`：上述实际日志、`acceptance-rc1-report.txt`、`acceptance-rc3-report.md`、`acceptance-hook-latency-report.md`；RC4 原报告在 `.build/acceptance-rc4-report.md`。
这些 ignored 本地证据并非其他 checkout 可访问的发布链接；`capture-evidence-report.md` 是较早的结构研究。本轮 RC3 由研究 agent 在只读授权范围内读取私密 OpenAPI/SSE，仅派生可公开的 schema；本文作者未读取 raw private captures。

## RC2：用户已同意亲自采集，但尚未提供

**UNKNOWN（待用户补充）**：目前没有新 Claude file-tool capture；严格 `PermissionRequest` shape 不变，不能推测 Write/Edit 或类似工具字段，不能宣布 Waiting/Needs you 已修好。
仅用户在仓库根目录运行（本执行方未运行）：
```sh
python3 scripts/harness-capture/claude.py
```
按 [RC2 checklist](../../../scripts/harness-capture/README.md#rc2-file-tool-permission-capture--claude-code-2130x)，仅用打印出的 throwaway `work/` 文件：Write/Create file、Edit 及每个可用类似文件工具，分别观察 pending → allow once、另一次 pending → deny；不可用、auto-allow 或无提示步骤记录 blocked，不用 Bash 代替。
**遇 login/upgrade/任何 trust/global-config gate 就停止**，包括此次 work 目录 trust，不使用一般 Claude trust 例外；不强制 permission、不改模式或全局配置获取证据。退出并等待最终报告。
只返回打印的目录路径与 blocked 步骤/门槛名称，**不要发送原始内容**；本文不收录私密 capture 路径、用户/账号/会话标识、提示词或配置值。

## 常设授权内的保守选择

| 问题 | 选择 | 风险/代价 | 重访条件 |
| --- | --- | --- | --- |
| 交互 shell 噪声/marker 碰撞 | 唯一完整 marker，保留原上限，歧义拒绝 | 合法工具可能显示 Not found，启动文件仍可超预算 | 新证据或 owner 批准协议变更 |
| missing ZDOTDIR 与显式值被混同 | 私有 missing-state 标记；显式空值仍沿用旧 HOME 政策 | 空值语义未重设计 | 单独批准 sourcing/空值政策 |
| Hook 父观察延迟污染计时 | 测试内 spawn-to-reap 冻结，保留慢 child RED 与原门槛 | OS 调度仍可能使值偏大，不能解释旧两次失败 | 新独立时间证据/真实冷启动超限 |

**RC3 的 5 秒是用户明确批准的新政策，不是常设授权下擅自作出的决定。**

## 仍需决定与复验

1. owner 同步受保护 Phase 2 spec **§9 的五秒启动政策**；执行方不代写 spec/plan，也不静默更改 Core/UI。
2. 用户提供 RC2 新采集后私下派生 schema，在已授权且证据支持的范围内继续 adapter 修复；仅涉及公共合同或受保护范围变更时才需新授权。在此之前 RC2 及依赖它的验收 gate 继续 UNKNOWN。
3. 人工重跑 L 系列相关启动用例、T03/S04、T05 及验收列出的其他现场用例；这些本轮未重跑，没有新增 OS notification 展示/点击证明。最终用户签收与一周日用 gate 仍未完成。
4. `5983e89` review 的 **replay 产生新 completion/unread**与 **combined notification click 可选到无关 session** 仍 **OPEN**（`review-5983e89-summary.md`）；RC3 启动修复/普通全量绿色未解决它们，须另行授权，不能归并为已修复。

## 本次文档范围与保全

仅新增本文并在旧 executor-status 尾部追加中文链接/摘要；旧页原 **264 行 / 23,804 bytes** 保留，未覆盖历史报告、写新 ignored 文件或修改验收结果。
本次只执行文档/Git/哈希核验；未 stage/commit/push，未跑 tests/build、provider/help/version、capture 入口、安装/启动应用、真实配置/startup 写入或 probe worktree/subagent 操作，未读取或复制 raw private captures。
核验范围为 `git diff --check`、非报告 source 内容/mode、保护项 SHA-256、旧页前缀、HEAD/index/status；原有 **8 份 owner tracked 改动及 untracked acceptance** 保持字节不变且未暂存，索引没有 staged changes。**不是整个工作树 clean**。
