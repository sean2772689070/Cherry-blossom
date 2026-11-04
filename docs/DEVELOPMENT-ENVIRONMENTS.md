# 开发环境管理

“开发环境”页面统一展示当前用户的机器级语言环境。Python 使用 uv；Node.js、Bun、Go、Java、Rust、.NET、Ruby 和 Kotlin 使用 mise。Swift、C/C++/Objective-C 跟随 Xcode，Perl 保留系统管理。Android SDK 单独展示。

每个受支持工具设置一个精确的全局默认版本。多个安装版本本身不会造成冲突：项目隔离环境、Homebrew 依赖和系统工具链可以保留。Node.js 与 Bun 是两个独立工具，各自维护默认版本。

## 检测

- 打开页面或手动刷新时检测；菜单栏另调度独立的 `DevelopmentUpdateCheck` 子进程执行每日版本检查，完成即退出。监控进程不链接开发环境解析或网络检测模块，不做周期性目录扫描。
- 以清理过旧激活变量和 PATH 的环境启动新的登录交互式 zsh，读取用户实际启动配置，并获取命令路径和版本。会执行用户自己的 shell 启动文件，因此与使用其他 shell 的终端不等价。
- 通过 `mise ls --json` 与 `mise ls --global --json` 区分安装清单和全局默认，不把当前项目的版本当作全局默认。
- 通过 `uv python list --only-installed --output-format json --offline`、`uv python dir` 和全局 pin 获取 Python 清单。只有 uv 安装目录内的常规 CPython 可作为已有 uv 环境选择；当前 CPython 的精确版本也可以移交 uv 安装。
- 通过 rustup 工具链清单读取独立默认版本，通过 Homebrew 的本地清单识别依赖副本。安装路径解析符号链接后去重。
- 多个全局版本、未固定的 mise 版本请求、实际入口覆盖、未安装的默认环境、Rust 两层默认不一致以及 Python 仍由 mise 声明，分别显示为待处理项。其他版本不会自动标为冲突或垃圾。
- 子进程使用独立 stdout/stderr、关闭标准输入，限制输出和执行时间。诊断导出不包含继承的环境变量。

## 操作

操作从当前可管理清单选择版本，在页面内显示任务清单与影响范围，勾选后加入独立后台队列；不会用模态弹窗占用整个应用。执行前重新检测并核对默认版本和管理来源，变化后要求重新检测。

mise 使用 `mise use --global --pin <tool>@<version>`，确保只有一个精确的全局版本声明。Rust 随后执行 `rustup default <version>`，让未激活 mise 的新终端也使用相同默认工具链。

Python 按以下顺序迁移：

1. `uv python install --default --force <version>`：准备解释器，并更新 uv 默认 python/python3 入口。可能联网下载，也可能覆盖 uv bin 目录中的同名入口。
2. `uv python pin --global --managed-python <version>`：写入 uv 全局精确版本。
3. 如果 mise 全局仍声明 Python，执行 `mise unuse --global --no-prune python`：只撤销全局声明，保留安装与项目引用。

任何步骤失败即停止后续步骤，并报告已经完成的步骤数，不声称自动回滚。成功执行命令后再次完整检测；仍有 PATH 覆盖或检测失败时，显示待处理，不报告环境统一成功。

页面提供可复制的 zsh 配置，以及需要预览确认的“修复终端入口”。统一版本或更新前若已经检测到实际入口被覆盖，执行计划会同时包含终端入口修复，预览中明确显示目标文件。修复写入当前用户实际 `ZDOTDIR/.zshrc`，未设置 ZDOTDIR 时使用用户主目录的 `.zshrc`。

修复保留原配置，仅在末尾维护 Cherry blossom 专属区块；激活 mise 后显式刷新环境，处理旧终端继承的 mise 状态，并重建命令缓存。uv bin 路径会在激活后重新加入，随后由 mise 恢复各自受管工具的优先级。重复执行不会追加重复区块；后续 PATH 配置插到区块之后时，再次修复会把专属区块移回末尾。

写入前核对原内容与权限，拒绝链接文件及非当前用户文件；在私有暂存文件中进行 `zsh -n` 语法检查，再保存权限为 0600 的同目录 `.cherry-backup-*` 备份，最后替换。发现用户同时编辑时停止，保留其修改。语法错误不会覆盖原配置。

写入后启动新的登录 zsh 复检实际路径和版本；仍被 `.zlogin` 或其他启动逻辑覆盖时继续显示待处理，不宣称成功。已有终端、IDE、构建服务需要重新打开或重新加载环境。其他 shell 不在自动修复范围内。

## 版本更新

- 自动检测默认开启，可在页面关闭或手动立即检测。菜单栏启动后延迟 15 秒检查到期状态，每小时复核；完整成功的结果缓存 24 小时，单项失败结果 1 小时后重试。机器休眠和离线可能推迟检测。
- mise 管理的环境使用 `mise ls-remote <tool> --json --prerelease` 查询可安装版本，关闭此次远程清单缓存；Python 使用 `uv python list --all-versions --output-format json`，只选择本机架构、uv 提供下载或已由 uv 安装的常规 CPython。仅在其他管理器发现而 uv 无法安装的版本不作为更新目标。
- Node 读取官方发布索引中的 `lts` 标记，并与 mise 可安装清单及 macOS arm64 产物求交集。跨主版本选择最新 LTS，不按偶数主版本推断 LTS。稳定版与预览版分别展示。
- .NET 使用 Microsoft 官方 releases-index 的 `release-type` 和非 EOL 支持周期识别 LTS。Zulu Java 使用 Azul 官方 `support_term=lts` 查询结果与 mise 版本求交集，保留当前 Java 发行商。其他未确认 LTS 的工具只标记稳定或预览，不臆造 LTS 分类。
- 推荐目标优先取 LTS，没有 LTS 时取稳定版；低于当前版本的 LTS 不推荐降级。预览版仅提供显式操作入口，不计入推荐更新数量；已落后于正式版的历史预览不展示，beta/nightly 等不能精确固定的别名不作更新目标。
- 更新计划绑定检测报告和当前默认版本，报告最长有效 24 小时；执行前再次核对。安装目标无需已经安装，但必须来自匹配当前环境的成功检测报告。Node 等仍执行 `mise use --global --pin`；Python 仍走 uv 安装/pin 流程，Rust 仍同步 rustup。更新后重新核对实际环境，并更新待更新数量。
- 菜单栏右键显示更新数量并直达页面。系统通知允许时，对新出现的工具/当前版本/推荐目标组合通知一次；拒绝或无法发送时保留菜单入口，不反复弹出授权。预览版不触发通知。
- 同一时刻的前台/后台检测由文件锁串行化；每批最多 3 个管理工具查询。网络元数据请求和命令均有超时，后台 worker 超过 240 秒会被停止。检测不安装或更新语言。
- 缓存位于应用支持目录的 `development-updates.json`，自动检测、摘要与去重状态使用共享偏好域 `local.sean.MiniCare.development`。不保存 shell 环境变量或凭据。

## 批量任务与管理工具更新

- “批量更新”汇总推荐的 LTS/稳定版和 mise/uv 自身更新；在页内勾选确认后排队，预览版不自动勾入。管理工具排在语言任务前。
- `DevelopmentUpdateCheck --run-queue` 是独立、短时工作进程，界面退出后继续处理。前台每秒读取活动任务的状态，空闲时降为每 5 秒检查且只在文件变化时解码；应用侧栏显示活动数量。
- 队列文件位于应用支持目录 `DevelopmentJobs/queue.json`，文件权限 0600；入队去重按工具/任务种类，跨进程锁保证同一时刻只有一个执行者。队列顺序不依赖相同时间戳的排序结果。
- 每个任务执行前复检，任务失败只标记当前项，其他任务继续；等待中的任务可以取消。中断任务不自动重放，显示为中断并提供单独重试。已完成历史最多 100 项，输出只保留最近 6,000 字符。
- 安装子进程持续输出进度，以节流方式落盘；流式输出采用有界尾部缓冲，不因正常安装输出过多而误停。常规结构化检测仍严格限制输出长度。单条安装命令最长 15 分钟。
- mise/uv 每日检测自身版本。Homebrew 安装的工具读取 Homebrew 稳定版本，使用 `brew update` 和定向的 `brew upgrade --formula mise/uv`；独立安装使用精确版本的 self update。不用 self update 覆盖 Homebrew 管理的二进制。
- 管理工具更新完成后标记语言目录需刷新；队列完成后自动重新检测，避免 uv 内置 Python 目录过期。新增受管语言、管理器版本改变会使检测缓存失效；检测期间队列变化时丢弃过时结果。

## 旧独立安装迁移

- 仅在唯一默认版本、实际路径和版本复检通过后启用迁移清理。Homebrew 已安装依赖图同时参考当前声明、已安装包的实际运行依赖和 cask 依赖，避免把旧依赖错误当作可删除独立包。
- 旧 `~/.bun/bin/bun` 和 `bunx` 单独移到废纸篓，保留全局包、其他命令、补全及配置。无其他包依赖的独立 Homebrew Kotlin 可以使用 `brew uninstall --formula kotlin` 移除，不运行 autoremove、不回收它的 JDK。
- 旧 Python 先核对配置的项目根目录与常用项目目录中的 `pyvenv.cfg` 引用，未完成或仍有引用时保留。扫描不跟随目录链接、跳过依赖缓存；使用已验证的 uv Python 的隔离标准库进程进行有界扫描，避免对每个文件读取完整 URL 元数据。
- 旧全局 Python 包保存精确清单，在 uv 创建的独立兼容虚拟环境中迁移并执行 `uv pip check`；不绕过 uv 基础解释器的 externally-managed 保护。迁移成功后核对包版本，保留已识别的 `idna`/`python-zig` 命令入口，再使用 `mise uninstall python@版本` 卸载旧解释器。
- 管理员拥有的固定 Node 符号链接显示为受保护入口，不作为独立运行时删除。可写的用户旧链接可迁移到 mise shim；写入后核对，失败时恢复原链接。
- 页面迁移不自动改写项目 `.venv`。本次本机迁移单独备份并将已识别的 mca 项目虚拟环境重指向同一 Python 小版本的 uv 解释器，保留全部包版本并核对导入和依赖。

## 范围

- 不自动删除 mise/rustup/uv 中未选中的其他版本；项目可以保留明确需要的工具链。不修改依赖锁文件或系统 Python。
- Homebrew 依赖副本、Xcode 和系统环境不要求统一到 mise/uv；它们显示原管理方式，不参与迁移与批量更新。独立安装另行核对后迁移。
- 支持已有版本选择、管理来源迁移，以及检测到的最新 LTS/稳定/预览版本更新，不提供任意远程版本目录。尚未接入 mise 的 Homebrew 语言需先统一来源；Xcode、系统语言与平台 SDK 不跨管理器更新。
- 全局默认不限制项目显式选择其他版本，也不能保证所有 IDE、容器或现有进程的环境相同。

## 验证

`Tests/MiniCareTests/DeveloperEnvironmentTests.swift` 覆盖版本共存与实际冲突的区别、精确固定、Python 迁移顺序和失败停止、禁止 prune、Rust 默认同步、过期预览、路径归属与去重、诊断隐私和子进程输出/超时边界。测试不更改真实开发环境。

`MiniCare --diagnose-development` 执行只读检测并导出 JSON；`MiniCare --page development` 打开页面。

`MiniCareDevelopmentCheck --force` 执行真实远程更新检测并导出报告，不安装语言。`DevelopmentUpdateTests.swift` 覆盖跨主版本 LTS、预览分类、禁止降级、精确更新来源、失败/过期/环境变化拦截以及通知去重依据。

`DevelopmentTerminalRepairTests.swift` 在隔离的 ZDOTDIR 中真实启动登录/交互式 zsh，复现独立 Bun 1.3.14 覆盖受管 Bun 1.4.4，验证修复后入口和版本；同时覆盖备份权限、保留用户配置、重复修复、过期预览、无效语法、符号链接、缺失文件和统一计划包含入口修复。

`DevelopmentJobTests.swift` 覆盖持久化、活动去重、顺序、任务失败继续、双 worker 排他、中断恢复、取消、记录容量、损坏文件保留、流式输出、管理器来源、Homebrew 依赖归属、真实 Kotlin 路径及缓存失效。

命令依据：[mise use](https://mise.jdx.dev/cli/use.html)、[mise unuse](https://mise.jdx.dev/cli/unuse.html)、[mise Rust](https://mise.jdx.dev/lang/rust.html)、[uv Python 安装](https://docs.astral.sh/uv/guides/install-python/)、[uv Python 版本](https://docs.astral.sh/uv/concepts/python-versions/)。

版本数据：[Node 官方发布索引](https://nodejs.org/download/release/index.json)、[mise 远程版本查询](https://mise.jdx.dev/cli/ls-remote.html)、[Microsoft .NET 发布索引](https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json)、[Azul 元数据 API](https://api.azul.com/metadata/v1/docs/swagger)。
