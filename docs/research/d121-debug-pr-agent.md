# D121：特权 Debug Agent —— 语音/按钮报障 → 黑匣子脱敏 → 隔离修复与测试门禁 → Draft PR / Issue / 离线社群包

状态：V4-x 核心管线已实现（`tools/debug_agent/`，纯 Python 标准库），离线全测 `tests/test_debug_agent.py`。
不改 `src/` 发行代码，不改既有 `tools/player/`，不碰 `Saved Games`，不占用 Trio 1。

## 1. 目标与边界

玩家游玩中发现异常时，直接说话（D114 语音文字流里的触发词）或点启动器的“报告问题”按钮，唤醒 **Debug Agent**：

| | 纯玩家 AgentPlayer（D094） | Debug Agent（D121） |
| --- | --- | --- |
| 进程 | 游戏内陪玩 | 独立维护进程（`H2T_AGENT_ROLE=debug`） |
| 能做的事 | 只用玩家等价的观察与输入 | 读一切诊断：快照、状态文件、Lua 日志、源码；在隔离 worktree 里改代码、跑测试 |
| 越界保护 | 只能发出“报障请求”（文本） | `H2T_AGENT_ROLE=player` 调用管线/CLI 一律拒绝（退出码 8） |

产品级要求（lead 2026-12-04 补充）：

1. **修复前先问（省 Token）**：采集与脱敏很便宜；定位 + 修复 + 跑测试很贵。玩家模式下 Debug Agent 只做便宜的部分，
   然后**必须**让玩家二选一：`issue-only`（只提 Issue，几乎不花 Token）或 `autofix-pr`（授权花 Token 自修复）。未授权绝不调用 Solver。
2. **上传前再问 + 彻底脱敏**：Issue 与 Draft PR 发出前，向玩家展示**与将要发送内容完全相同**的脱敏预览，询问是否上传。
3. **无 GitHub 账号 / 拒绝上传**：自动导出匿名社群求助包（`patch-bundle-*.zip` 或 `issue-bundle-*.zip`），可直接发到 QQ / Discord / KOOK。
4. **两种 profile**：`player`（默认，以上全部询问）与 `developer`（零询问，直接隔离修复并提交 Draft PR / Issue）。

## 2. 总体流程

```mermaid
flowchart TD
    V["D114 语音文字流 / 启动器按钮"] --> T["触发词识别<br/>detect_trigger / parse_voice_stream<br/>否定句过滤 + 每席冷却"]
    T --> FR["Flight Recorder<br/>view-status / status / LogOutput / 快照<br/>白名单采集 + 脱敏 + 残留复检"]
    FR --> D["查重：本地账本 + gh pr/issue list<br/>（gh 未安装/未登录 → 离线）"]
    D --> M{"修复授权<br/>--mode"}
    M -->|"ask 未回答"| AW["awaiting_mode（退出码 5）<br/>不调用 Solver"]
    M -->|"issue-only"| IS["结构化 Issue 文本"]
    M -->|"autofix-pr"| S["隔离 worktree autofix/&lt;bug_id&gt;<br/>Solver（mock / 外部 Agent CLI）"]
    S --> G{"测试门禁<br/>策略 + 秘密扫描 + 红/绿 + 离线全测"}
    G -->|"通过"| PR["Draft PR 文本"]
    G -->|"失败 / 无法修复"| IS
    PR --> U{"上传授权<br/>--upload"}
    IS --> U
    U -->|"yes"| GH["gh pr create --draft / gh issue create"]
    U -->|"ask 未回答"| AC["awaiting_confirmation（退出码 5）"]
    U -->|"no / 玩家拒绝 / 无 gh"| EX["匿名离线包<br/>patch-bundle / issue-bundle"]
```

## 3. Flight Recorder（`flight_recorder.py`）

**采集源**（`capture --root <trio 根>` 自动发现，或 `--file` / `--snapshot-dir` 指定）：

| 角色 | 文件 | 来源 |
| --- | --- | --- |
| `view-status` | 访客 `view-status.txt` | `config.diagnostics` 打开时访客每 0.25 s 写（docs/guest-view.md） |
| `authority-status` | 权威 `status.txt` / `authority-status.txt` | 权威端读回 |
| `lua-log` | `ReturnOfModding/LogOutput.log*` | Hell2Modding Lua 日志（含轮转） |
| `game-log` | `Hades II.log` | 引擎日志 |
| `snapshot` | `snap*/ev2*/trace*.json/jsonl/tsv`、`snapshots.tsv` | 最近 N 个（默认 5，按修改时间） |
| `run-log` | `run-output.txt`、`stages.txt`、`door.log` | 运行记录 |
| `report` | 玩家原话 | 语音文字流 / 按钮输入 |

**绝不读取**（`check_source`，在 `os.walk` 中直接剪枝）：`Saved Games`（按路径段与已知文件夹双重判断）、游戏 `Content` 目录、
一切非纯文本后缀（`.pkg/.sjson/.lua/.map_text/.png/.dds/.bik/.fsb/.bank/.exe/.dll/.pdb/.sav/...`）。只收白名单后缀
`.txt/.log/.json/.jsonl/.tsv/.csv/.md` 与轮转日志。每个文件只取尾部 256 KiB（`--max-bytes`）。

**脱敏器 `Scrubber`**（幂等；“再洗一次计数为 0”就是残留复检）：

| 规则 | 示例 → 占位 |
| --- | --- |
| Windows 用户目录（含 JSON 双反斜杠、`/` 写法、`Documents and Settings`） | `C:\Users\alice\` → `C:\Users\<user>\` |
| POSIX 用户目录 | `/home/dave/`、`/Users/erin/` → `/home/<user>/` |
| 身份字面量：`USERNAME/COMPUTERNAME/USERDOMAIN/LOGONSERVER/...`、`getpass`/主机名 | → `<env:USERNAME>`、`<host>`（常用词如 `guest/console/user` 不替换） |
| 敏感环境变量值（名字含 TOKEN/SECRET/PASSWORD/API_KEY/AUTH/SESSION/COOKIE…，值像秘密） | → `<env:NAME>` |
| `KEY=secret` / `"password": "..."` 赋值 | → `KEY=<redacted>` |
| GitHub `ghp_/gho_/ghu_/ghs_/ghr_`、`github_pat_` | → `<github-token>` |
| `Bearer` / `Basic`、JWT、`sk-`/AWS/Google/Slack key、私钥块、URL 内凭据 | → `<token>` / `<jwt>` / `<api-key>` / `<private-key>` / `<cred>@` |
| SteamID64 / `STEAM_x:y:z` / `[U:1:n]`、32 位大写十六进制 Web API key、≥100 位十六进制 blob | → `<steamid>` / `<steam-key>` / `<hex-blob>` |
| 邮箱、MAC | → `<email>` / `<mac>` |
| IPv4 / IPv6（`ipaddress` 校验，含 zone id 与 `[v6]:port`） | → `<ipv4>` / `<ipv6>`；回环与 `0.0.0.0`/`::` 保留（不识别任何人，诊断需要） |

时间戳 `03:11:36`、版本号 `1.0.125`、`Main.lua:169`、`viewGuard errors=0` 保持原样。

**产物**：`OUT/<bundle_id>/`（各脱敏文件 + `summary.json` + `summary.md`）与可选 `OUT/<bundle_id>.zip`，
目录与 zip 都先写临时名再 `os.replace`（原子）；`summary.json`（schema `h2t-debug-bundle-v1`）含版本（mod 版本、git head/branch/dirty、Python、OS，
不含主机名）、文件清单与 sha256、每文件脱敏计数、跳过清单与原因、Lua 错误（签名归一、计数、`file.lua:line`）、
**可疑位置**（把 `plugins/client/guest.lua:120` 映射回仓库 `src/client/guest.lua:120`，按命中排序）、状态文件摘录。
残留复检非 0 时拒绝写出（`UnsafeContentError`，退出码 6）。

## 4. 特权诊断工具表（注入 Solver 上下文）

| id | 模式 | 命令 | 用途 |
| --- | --- | --- | --- |
| bundle | read | 上下文 `bundle_summary` + 包内文件 | 脱敏黑匣子 |
| capture | read | `cli.py capture --root <trio 根> --json` | 重新采集（不读 Saved Games） |
| h2t-status | read | `.\tools\h2t.ps1 status` | 权威读回 |
| trio-status | read | `.\tools\trio\trio.ps1 status` | 三实例读回；**不得获取/抢占 Trio 1 锁** |
| view-check | diagnose | `.\tools\h2t.ps1 view check <trace> <view-status.txt>` | 访客呈现 vs 轨迹 |
| serialcheck | diagnose | `python tools/research/serialcheck.py ...` | 可串行化违例 |
| trace | diagnose | `python tools/trace/trace.py ...` | 离线轨迹 |
| source | read | `git grep/log/blame`（worktree 内） | 读源码、历史、文档 |
| edit | write | 只改 worktree | 最小补丁 + 新回归测试 |
| offline-tests | test | `python tests/all.py --tier offline` | 管线自己也会再跑 |

禁止：读写 Saved Games、抢 Trio 1、`git push` / `gh` / `format-patch`（由管线做）、改 worktree 以外（含主 checkout）、加游戏资产或二进制、删除或削弱已有测试。
规范见 `tools/debug_agent/SKILL.md`。

## 5. 状态机（`pipeline.py` `DebugTriagePipeline`）

```mermaid
stateDiagram-v2
    [*] --> received
    received --> refused: player 角色 / 包不干净
    received --> captured
    captured --> duplicate: 本地账本 / 已有 PR
    captured --> rate_limited
    captured --> deduped
    deduped --> awaiting_mode: mode=ask 且未授权
    deduped --> submitting_issue: issue_only
    deduped --> solving: autofix_pr
    solving --> unfixable
    solving --> patched
    patched --> gating
    gating --> gate_passed
    gating --> gate_failed
    gate_passed --> submitting_pr
    gate_failed --> submitting_issue
    unfixable --> submitting_issue
    submitting_pr --> pr_submitted
    submitting_pr --> exported: upload=no / 拒绝 / 无 gh
    submitting_pr --> awaiting_confirmation
    submitting_pr --> duplicate
    submitting_pr --> dry_run
    submitting_issue --> issue_submitted
    submitting_issue --> exported
    submitting_issue --> awaiting_confirmation
    submitting_issue --> duplicate
    submitting_issue --> dry_run
```

非法跳转抛 `TransitionError`；每次跳转记入 `history`（状态、说明、UTC 时间）。任何异常都落到 `error`，且 `finally` 一定移除 worktree。

### 5.1 修复授权门（`--mode ask|issue-only|autofix-pr`）

- `ask`（player 默认）：便宜的采集、脱敏、查重之后，调用 `Prompter.choose_mode(info)`，info 含脱敏原话、摘要 markdown、两种选项说明与改动上限。
  CLI 在 TTY 上交互询问（1 / 2）；`--json` 或非交互时没有回答 → `awaiting_mode`（退出码 5），把脱敏 bundle 存到
  `STATE/reports/<bug_id>.bundle.json`，提示用 `--mode issue-only|autofix-pr --bundle <路径>` 重跑。**Solver 一次都不调用，worktree 不创建。**
- `issue-only`：直接生成结构化 Issue（零 Solver 调用）。
- `autofix-pr`：进入隔离修复与门禁。

### 5.2 隔离修复与测试门禁

1. `git worktree add -b autofix/<bug_id> <临时目录> <base>`；主 checkout 在 Solver 前后 `git status` 必须逐字节相同，否则拒绝本次补丁。
2. Solver（可插拔）：`MockSolver`（确定性测试）、`NullSolver`、`CommandSolver`（真实外部 Agent CLI：命令中的 `{context}{result}{worktree}{skill}` 被替换，
   并导出 `H2T_DEBUG_CONTEXT/RESULT/WORKTREE/SKILL`、`H2T_AGENT_ROLE=debug`；Agent 在 worktree 内改文件，可写结果 JSON）。
3. 门禁（任何一项失败 → 降级 Issue，并附被拒补丁节选）：
   - 策略：非空；不碰 `.git/ .github/`、不越界；不含资产/二进制；**必须新增** `tests/` 下的回归测试文件；必须有非测试改动；不得删测试；
     改动 ≤ 8 文件 / 400 行（防过度修改，可配）。
   - `diff_secrets`：新增行跑脱敏器，命中即失败。
   - 提交（作者见 §6），然后 **红**：把非测试改动还原到 base，回归测试必须失败（证明能复现）；**绿**：恢复后回归测试必须通过；
     再跑离线门禁命令（默认 `python tests/all.py --tier offline`）全部 exit 0。
4. 门禁报告（schema `h2t-debug-gate-v1`）记录每项检查、改动清单、head sha、脱敏 diff 节选与 bundle 摘要。

### 5.3 查重与防刷屏

- 指纹：Lua 错误签名（数字/地址归一）+ 前三个可疑文件；无错误时用归一后的玩家原话。`h2tfp-<12 hex>`，写进正文可见行与 HTML 注释。
- 提交前：本地账本 `STATE/submissions.jsonl`（24 h 同指纹不再提交；每小时最多 3 次）→ `gh pr list --state all --search "<指纹>" in:body`
  （已有/被拒/已合入的 PR 都不再提）→ `gh issue list --state open ...`（已有 Issue：继续尝试修复，PR 正文写 `Refs #n`；修不好则不重复开 Issue）。
  创建前对对应类型再查一次。
- PR 一律 `gh pr create --draft`；支持 fork：`--fork-owner X` → `--head X:autofix/<id> --repo MuGdxy/Hades2Together`，分支推到 `--remote`。

### 5.4 上传授权门（`--upload ask|yes|no`）

- 所有发往 GitHub 的标题与正文都在 `GhClient` 内再次脱敏并做残留复检（调用方无法绕过）。
- `ask`（player 默认）：`Prompter.confirm_upload(kind, title, body, plan)` 展示的就是将要发送的脱敏文本与命令；
  回答“是”→ 上传；“否”→ 导出离线包；不回答 → `awaiting_confirmation`（PR：保留分支并保存门禁报告，之后 `submit-pr --gate-report ... --upload yes`
  或 `export-patch --gate-report ...`；Issue：保存草稿）。
- `yes`：直接上传（developer 默认，或 `--yes`）。`no`：只导出，从不调用 gh。
- `gh auth status` 失败（未安装 / 未登录 = 没有 GitHub 账号）→ 标记 `offline`，跳过远端查重，自动导出离线包。

## 6. 离线社群求助包

| 场景 | 产物 | 内容 | 退出码 |
| --- | --- | --- | --- |
| 修复已通过门禁，但无 gh / 拒绝上传 / `--upload no` / `export-patch` | `EXPORT/patch-bundle-<bug_id>.zip` | `<bug_id>.patch`、`report.md`（PR 正文）、`summary.json`、`README.txt` | 10 |
| `issue-only`、修不好，且无 gh / 拒绝上传 / `export-report` | `EXPORT/issue-bundle-<bug_id>.zip` | `report.md`、`summary.json`、`summary.md`、`README.txt` | 11 |

- `.patch` 由 `git format-patch --stdout --no-signature base..head` 生成，邮件头的 `From:` 一律改写为
  `H2T Community Contributor <anonymous@hades2together.local>`，`Date:` 改为 UTC；player profile 下 autofix 提交本身也用这个匿名身份与 UTC 时间
  （developer profile 用仓库身份）。整份补丁再过脱敏器与残留复检；本机 git 用户名/邮箱、路径不会出现。维护者 `git am <bug_id>.patch` 即可。
- 所有 zip 条目写入前逐个脱敏 + 复检，先写临时文件再 `os.replace`。默认目录 `STATE/exports`（`--export-dir` 可改）。
- `README.txt` 中英双语说明可以直接发到 QQ / Discord / KOOK。

## 7. Profile 与 CLI（`cli.py`）

| profile | mode | upload | 提交作者 | 适用 |
| --- | --- | --- | --- | --- |
| `player`（默认） | `ask` | `ask` | 匿名 | 普通玩家：两次询问 + 无账号匿名打包 |
| `developer` | `autofix-pr` | `yes` | 仓库身份 | 开发者手测抓虫：零询问 |

显式 `--mode` / `--upload` / `--yes` 覆盖 profile。

```text
python tools/debug_agent/cli.py capture   --root <trio 根> --out <目录> [--zip] [--report "..."] [--json]
python tools/debug_agent/cli.py scrub     [文件... | -] [--check] [--out 文件] [--json]
python tools/debug_agent/cli.py triage    (--text "..." | --voice-stream F | --button) [--root ... | --bundle B]
                                          [--profile player|developer] [--mode ask|issue-only|autofix-pr]
                                          [--upload ask|yes|no] [--solver none|mock|command] [--solver-cmd CMD]
                                          [--fork-owner X] [--dry-run] [--json]
python tools/debug_agent/cli.py submit-pr     --gate-report F [--upload yes]
python tools/debug_agent/cli.py submit-issue  (--bundle B | --body-file F) [--text "..."]
python tools/debug_agent/cli.py export-patch  --gate-report F [--export-dir D]
python tools/debug_agent/cli.py export-report (--bundle B | --body-file F) [--text "..."] [--export-dir D]
```

`--dry-run`：可以在临时 worktree 里验证补丁（门禁照跑），但不 push、不调用任何 gh 命令（连查重也不调用）、不写账本/报告/导出，
结束时删除 autofix 分支与 worktree；输出计划执行的命令。

退出码（确定性）：

| 码 | 含义 | 码 | 含义 |
| --- | --- | --- | --- |
| 0 | 成功 / Draft PR 已开或已计划 | 6 | 安全拒绝（脱敏残留、禁读来源、门禁报告不符） |
| 1 | 运行错误 | 7 | 文本中没有触发词 |
| 2 | 用法错误 | 8 | 调用方是纯玩家 AgentPlayer |
| 3 | 降级 Issue（已开或已计划） | 9 | 限流 |
| 4 | 查重命中，未提交 | 10 | 已导出匿名补丁包 |
| 5 | 需要玩家决定（修复授权 / 上传授权） | 11 | 已导出 Issue 求助包 |

## 8. 触发词

- 中文：`调试助手`、`排障助手`、`报障`、`报个bug/报错/报问题`、`提交bug/问题`、`上报/反馈 bug`、`这是个bug`、`又出bug了`、`有bug`……
- 英文：`debug agent`、`bug report`、`report/file a bug|issue|glitch`、`this is a bug`。
- 否定句不触发：`不是bug`、`没有bug`、`别报/不用报`、`not a bug`、`no bugs`、`don't report`。
- 语音流只认 `final` 片段（JSONL `{"seat","text","final"}` 或纯文本行）；`TriggerGate` 每席冷却（默认 120 s）。按钮来源总是触发。

## 9. 测试（`tests/test_debug_agent.py`，离线，随 `tests/all.py` 的 `python/unittest` 一起跑）

- 触发词：中英触发、否定与闲聊不触发、按钮、语音流 final 片段与冷却。
- 脱敏：路径/IP/IPv6/各类 Token/SteamID/邮箱/环境变量/私钥全部剥离，回环/时间/版本/行号保留，幂等与残留复检，常用词不被身份字面量误伤。
- Flight Recorder：模拟 trio 目录发现、Saved Games 与 Content 剪枝、资产拒绝、快照取最近 N、Lua 错误归并与可疑位置映射、尾部截断、
  原子写出与 zip 全部脱敏无 BOM、不干净的包拒绝写出。
- 管线（真实本地 bare Git 远端 + mock gh）：修复 → 红/绿/离线门禁 → push 到 fork → `gh pr create --draft --head fork:autofix/...`；
  远端已有 PR 时不调用 Solver；本地账本防重复；已有 Issue 时 PR 写 `Refs #`；限流；修复无效/无法修复 → Issue；已有 Issue 不刷屏；
  策略门禁（缺回归测试、超限、测试不能复现、diff 含秘密、资产、删测试）；Solver 越界写路径 / 改主 checkout 被拒；dry-run 零副作用；
  上传授权与 `submit-pr`；门禁报告与分支不符被拒；player 角色拒绝；不干净的 bundle 拒绝；gh 正文内部脱敏。
- 修复授权门：默认 `ask` 绝不调用 Solver（未回答也一样）；`issue-only` 零 Solver 调用直出 Issue；只有 `autofix-pr` 才修复；developer 全自动。
- 上传授权与离线包：玩家看到的预览已脱敏且与发送内容一致；拒绝上传 → 匿名 `.patch`（作者/邮箱/日期改写，无本机用户名/邮箱/路径，`git apply --check` 通过）；
  未登录 gh → `issue-bundle`；gh 未安装 → `patch-bundle`；从保存的门禁报告导出。
- CLI：各子命令 `--help`、用法错误码 2、`scrub --json/--check`、`capture --json`、触发词与角色退出码、
  通过假 gh 脚本跑完 player 默认 / dry-run / export-patch / issue 上传与查重 / 未登录导出 / export-report / developer 全自动 Draft PR。
- 所有新文件 UTF-8 无 BOM。

## 10. 已知限制与后续

- `CommandSolver` 只约定了接口；接入具体 Agent CLI（如 antigravity / Claude Code 的非交互模式）时，需要该 CLI 自己把编辑限制在 cwd，
  管线用“主 checkout 不变”与门禁兜底，但无法阻止外部 Agent 读取它有权读取的文件。
- `gh` 搜索依赖 GitHub 对正文的索引；本地账本与创建前二次查重兜底。
- Flight Recorder 只收集现有读回；`view-status.txt` 需要 `config.diagnostics`（发行默认关），玩家报障时由启动器临时打开是后续工作。
- 启动器按钮 / 语音触发到 `cli.py triage` 的进程拉起与对话框（两次询问的 UI）属于启动器工作，本分支只提供 `Prompter` 接口、交互式 CLI 与 `--json` 待决状态。
