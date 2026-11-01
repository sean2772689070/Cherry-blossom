# 垃圾清理：需求、调研与实现

日期：2026-10-30。用户要求：搜索相关文档、最佳实践与商业产品，新增垃圾清理，严格保护重要文件。延续已确认约束：不引入 Rust。此功能只在用户打开页面并点击扫描后执行，不添加后台扫描服务。

## 文档与商业产品调研

| 来源 | 已核对内容 | 本项目采用/限制 |
|---|---|---|
| [Apple：Using the file system effectively](https://developer.apple.com/documentation/foundation/using-the-file-system-effectively) | 缓存应可重新生成；临时目录不保证持久；减少无谓I/O、协调异步文件操作 | 使用严格目录白名单；不将任意临时文件当垃圾，不删除活跃缓存 |
| [Apple：释放Mac储存空间](https://support.apple.com/en-au/102624) | “系统数据”是汇总类别；移入废纸篓不会立即释放容量 | 不提供“清空系统数据”；显示估算与实际释放的区别 |
| [Apple：Time Machine本地快照](https://support.apple.com/en-gb/102154) | 快照承担恢复能力、由系统管理 | 不把快照、备份归为垃圾 |
| [CleanMyMac：System Junk](https://macpaw.com/support/cleanmymac/knowledgebase/system-junk) | 分类扫描、明细、搜索/排序、Quick Look、定位与忽略 | 分类/预览/逐项选择/定位/保护名单；默认不选择 |
| [CleanMyMac：Ignore lists](https://macpaw.com/support/cleanmymac/knowledgebase/ignore-lists) | 用户可将位置排除在扫描之外 | 扫描与执行都重新读取保护名单；损坏时停止，不降级为空名单 |
| [DaisyDisk：Deleting files](https://daisydiskapp.com/guide/1/en/DeletingFiles/) 与 [Tech Specs](https://web.daisydiskapp.com/specs/) | 确认不需要后删除、Finder定位、系统组件保护 | 不凭大文件/旧文件或容量标签识别垃圾；重要目录硬排除 |
| [BuhoCleaner：Flash Clean](https://www.drbuho.com/buhocleaner/guide/flash-clean) | 类别、进度、明细、取消、逐项选择 | 采用流程；其DMG、废纸篓、系统缓存等较宽范围不进入本功能 |
| [npm官方：npm-cache](https://docs.npmjs.com/cli/v11/commands/npm-cache/) 与 [cacache路径实现](https://github.com/npm/cacache/blob/main/lib/content/path.js) | `_cacache`为内容寻址缓存；常规情况下无需清理；可用verify核对 | 只处理SHA-512路径与完整内容摘要相符的旧内容对象，保留索引/配置/项目 |
| [Go官方命令说明](https://pkg.go.dev/cmd/go) 与 [cache.go](https://go.dev/src/cmd/go/internal/cache/cache.go) | build cache可再生；输出以SHA-256寻址；fuzz缓存有独立意义 | 只识别摘要一致的普通`-d`对象；保留fuzz、模块源码、工具和未知结构 |
| [Clang ASTReader源码](https://raw.githubusercontent.com/llvm/llvm-project/main/clang/lib/Serialization/ASTReader.cpp) | Clang序列化模块以CPCH标记开头 | 模块缓存目录、层级与标记共同核验，不接收任意.pcm文件 |
| [Chromium Simple缓存格式](https://raw.githubusercontent.com/chromium/chromium/main/net/disk_cache/simple/simple_entry_format.h) | 已知文件头、key长度与结束标记 | 仅已知v9普通流文件、头尾与结构符合时列出；格式变化保留，不猜测 |

调研不等于第三方产品功能/安全性全面审计，也没有下载或运行它们的清理功能。没有照搬“清理一定加速”或“所有缓存都可删”的营销结论。

## 允许范围

- Chrome/Edge/Brave/Chromium的用户`Library/Caches`内明确profile、Cache/Cache_Data中的已知Simple v9普通流文件。保留index、旧blockfile、sparse、未知格式。没有进入Application Support。
- npm默认`~/.npm/_cacache/content-v2/sha512`中的内容对象，完整SHA-512与路径吻合，单文件≤16MiB。
- Go默认`~/Library/Caches/go-build`中完整SHA-256与`xx/hash-d`路径吻合的普通对象，单文件≤16MiB。
- Xcode的`DerivedData/ModuleCache.noindex`中已知目录层级的Clang `.pcm`模块，要求CPCH标记；不处理整个DerivedData、编译产物或Archives。
- 用户DiagnosticReports直接下的旧`.ips`/`.crash`文件，要求有效崩溃报告头；明确说明其诊断价值，默认不选。

默认至少30天未修改/访问；可选7/30/90天，但不能降低每条规则的最低期限：浏览器7、编译14、npm/诊断30天。扫描为读取格式/摘要可能更新系统atime，不会伪造回原时间；本次候选保留扫描前使用时间并核对扫描后身份。

## 不纳入垃圾清理

文档、桌面、下载、照片/图库、音乐/视频、聊天附件和聊天数据库、邮件、密码与钥匙串、Cookie、历史、书签、浏览器本地存储/IndexedDB、项目/版本库、node_modules、虚拟环境、安装包、应用与语言资源、系统目录、通用`/tmp`/`/var/folders`、备份/快照、离线模型、未知应用缓存。文件扩展名、目录组件、用户标签和别名额外保留；硬链接、符号链接、可执行或带文件flags的文件不进入流程。

这里的“严格保护”由收窄能力和执行校验实现，不声称能够理解用户任意改名/伪装的数据的重要性。即使格式正确的缓存，用户仍可加入保护名单；所有候选必须明确选择、预览与确认。

## 执行契约

1. 扫描只读，默认零选择；每次最多3,000候选、200,000检查项、30秒调度预算，页面每页100条。系统调用不可中断时仍可能超过时间预算。
2. 每次执行1–500文件，只接受最近15分钟、本规则版本、未取消的扫描结果中明确选择的ID。未知ID、空选择、过期结果直接拒绝。
3. 扫描与每次移动重新检查保护名单、应用bundle ID与进程；进程信息读取失败则不处理。不会强制退出用户软件，不请求root权限。
4. 检查真实路径、每级目录FD/身份、用户归属、写权限、普通文件类型、单硬链接、时间、大小、纳秒mtime/ctime、用户标签和内容证据。不自动信任迁移链接。
5. 用openat/O_NOFOLLOW与renameatx_np(RENAME_EXCL)在同目录私有暂存区移动单个文件；移动前后与移入废纸篓前再次验证。原目录保留，不递归删除候选目录。
6. 在移动前持久化中断意图，再更新SQLite恢复记录；移入废纸篓的回执使用**原位置**而不是暂存路径。完成后只移除空暂存目录。
7. 文件移动与SQLite不是跨资源原子事务；崩溃窗口保留暂存意图。失败尝试恢复原位置，冲突时保留两份；页面提供中断核对/恢复，绝不覆盖新文件、不会自动重跑。
8. 暂存核验通过后调用系统废纸篓API，普通记录支持恢复。垃圾清理没有永久删除、清空废纸篓或静默执行入口。恢复仍需文件存在、身份一致且原位置无冲突。

## 代码

核心规则/扫描/文件句柄边界位于MiniCareCore的SafeJunk*.swift，保护名单和结构化模型位于SafeJunkModels.swift。UI为SafeJunkPage.swift，执行与中断恢复为JunkCleanupExecutor.swift/JunkPendingStore.swift。旧开发缓存整目录执行UI已移除；浏览器隐私与附件等单独的人工工具仍保留其明确入口，不纳入垃圾扫描。

测试包括Swift规则/文件系统回归和`--diagnose-junk`合成端到端废纸篓/恢复。测试不会实际清理用户缓存。构建、安装、实测和已知边界见`build/verification/safe-junk/REPORT.md`。
