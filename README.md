# Cherry blossom

Apple Silicon 上的系统监控和本地维护工具。桌面界面使用 GPUI Kit，系统菜单栏、Finder Sync、登录项、文件回收和硬件采样通过 Rust 接入 macOS。部署目标为 macOS 14。

## 本机交付

本机打包使用现有的本地签名证书。已验证 macOS 27.3 上的系统概览、快速面板、菜单栏和归档往返。安装脚本保留旧应用和数据的回退副本。macOS 14 目前仅验证了构建目标。

本次增加访达配置迁移和永久删除保护、应用卸载关联项、旧工具链迁移、加密及分卷归档。Finder 自定义快捷项可在访达工具页打开配置文件。涉及真实工具链移除、卸载和风扇写入的操作仅在用户确认后执行。

## 构建与运行

```sh
zsh scripts/package.zsh
```

构建锁定 Rust 1.101.0、GPUI Kit 1.2.0 和 Cargo.lock。需要 Xcode、Python 3 和 `make`。脚本生成本地应用和带 SHA-256 校验文件的 arm64 ZIP。

使用独立的数据目录查看构建结果：

```sh
'build/Cherry blossom.app/Contents/MacOS/CherryBlossom' --preview
```

预览模式提供真实采样和只读扫描，并将设置写入临时目录。可用 `--preview --agent` 启动单独的菜单栏入口。

正式覆盖安装使用同一应用标识 `local.sean.MiniCare` 和路径 `/Applications/Cherry blossom.app`。启动新版前退出旧版的主程序和菜单栏组件。首次运行会在 `~/Library/Application Support/Cherry blossom/previous-v1/` 保留读取到的旧资料。数据库通过 SQLite 在线备份 API 读取，包括已提交的 WAL 记录。旧目录仍可用于回退。

## 窗口与后台

- 系统概览展示 CPU、内存、上下行速率和应用聚合排行。硬件页展示 GPU、温度、风扇、核心和本地卷，读不到的值用空值表示。
- 菜单栏可以调整指标顺序、磁盘和更新周期。状态读数按优先级单行显示，右键菜单提供开发环境更新数量。左键在当前屏幕的读数下方打开 GPUI 快速面板。
- 快速面板提供概览、内存和工具。支持散热方案和采样开关、应用内存排行与正常退出、内存整理、剪贴板工具和维护页入口。
- 扫描、归档和迁移在后台执行。更新队列可跨主窗口生命周期运行，保留状态和失败信息。可以取消等待项。
- 清理预览默认不勾选。移到废纸篓之前会再次验证文件身份。恢复会重新验证来源，并拒绝覆盖已有文件。归档覆盖需要再次确认，完成后会保留同级备份。
- 压缩支持 ZIP 和 7z。访达支持新建文档、路径复制、用指定应用打开、打开终端和切换隐藏状态。隐私页提供微信与 QQ 缓存和日志扫描，以及附件占用分析。
- 鼠标页提供 Windows 滚动预设、双轴设置、模拟触控板、滚动功能键和按应用规则。按键动作可绑定系统操作、键盘快捷键、应用、文件或脚本。为菜单栏组件开启「辅助功能」后才能改写滚轮事件。Logitech 专用键另外需要「输入监控」，适用于提供 HID++ 可编程按键接口的设备。
- Finder Sync 需在系统设置中启用。手动风扇控制需要签名服务和支持的硬件。默认由系统自动控制。

## 签名

使用本机证书时，将 `CHERRY_SIGN_IDENTITY` 和 `CHERRY_LOCAL_CERTIFICATE` 都设为本地代码签名身份的指纹。本机包的登录启动使用当前账户的 LaunchAgent，权限助手的通信继续检查当前登录账户和客户端签名。旧风扇助手迁移需要系统管理员授权。

默认使用 ad-hoc 签名，适用于本地验收。设置 `CHERRY_SIGN_IDENTITY` 与 `CHERRY_SIGN_TEAM` 可以使发布脚本包含以同一开发团队签名的风扇控制服务。风扇写入还受设备型号、转速上限、温度和控制租约约束。设置 `CHERRY_NOTARY_PROFILE` 后，打包脚本也会提交 Developer ID 签名的应用、附加已签发的公证票据，再重新生成 ZIP。公证凭据使用签名 Mac 钥匙串中的 notarytool 配置。 [Apple 公证说明](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow/)

## 验证

```sh
MACOSX_DEPLOYMENT_TARGET=14.0 cargo test --locked --features fan-helper
MACOSX_DEPLOYMENT_TARGET=14.0 cargo clippy --locked --features fan-helper --all-targets -- -D warnings
cargo fmt --check
```

界面采用按作用分组的边栏，以及适合实时数据与密集表格的布局。开发参考 [Argus](https://gpui-kit.com/apps/argus/)、[GPUI Kit App Stories](https://gpui-kit.com/apps/)、[Design Guides](https://gpui-kit.com/docs/design-guides/) 和 [Coding Guides](https://gpui-kit.com/docs/coding-guides/)。
