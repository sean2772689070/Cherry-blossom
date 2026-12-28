# Cherry blossom

Apple Silicon 上的系统监控和本地维护工具。桌面界面使用 GPUI Kit，系统菜单栏、Finder Sync、登录项、文件回收和硬件采样通过 Rust 接入 macOS。部署目标为 macOS 14。

## 当前验收范围

这是独立工作树中的本地验收构建。GPUI 主窗口、快速面板和菜单栏交互已在 macOS 27.3 实测。macOS 14 是构建目标，实际运行一般验证需要对应系统。

首发前还需补齐旧工具链迁移与依赖复核、应用卸载的完整关联项归属、访达可配置快捷项和永久删除，以及归档创建的加密与压缩参数。另需在签名环境实测 Finder 扩展、登录项、风扇服务和覆盖升级。当前 ZIP 使用 ad-hoc 签名。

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
- 菜单栏可以调整指标顺序、磁盘和更新周期。左键打开 GPUI 快速面板，右键显示系统菜单。
- 扫描、归档和迁移在后台执行。更新队列可跨主窗口生命周期运行，保留状态和失败信息。可以取消等待项。
- 清理预览默认不勾选。移到废纸篓之前会再次验证文件身份。恢复会重新验证来源，并拒绝覆盖已有文件。归档覆盖需要再次确认，完成后会保留同级备份。
- 压缩支持 ZIP 和 7z。访达支持新建文档、路径复制、用指定应用打开、打开终端和切换隐藏状态。隐私页提供微信与 QQ 缓存和日志扫描，以及附件占用分析。
- Finder Sync 和鼠标滚动需在 macOS 中分别授权。手动风扇控制需要签名服务和支持的硬件。默认由系统自动控制。

## 签名

默认使用 ad-hoc 签名，适用于本地验收。设置 `CHERRY_SIGN_IDENTITY` 与 `CHERRY_SIGN_TEAM` 可以使发布脚本包含以同一开发团队签名的风扇控制服务。风扇写入还受设备型号、转速上限、温度和控制租约约束。设置 `CHERRY_NOTARY_PROFILE` 后，打包脚本也会提交 Developer ID 签名的应用、附加已签发的公证票据，再重新生成 ZIP。公证凭据使用签名 Mac 钥匙串中的 notarytool 配置。 [Apple 公证说明](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow/)

## 验证

```sh
MACOSX_DEPLOYMENT_TARGET=14.0 cargo test --locked --features fan-helper
MACOSX_DEPLOYMENT_TARGET=14.0 cargo clippy --locked --features fan-helper --all-targets -- -D warnings
cargo fmt --check
```

界面采用按作用分组的边栏，以及适合实时数据与密集表格的布局。开发参考 [Argus](https://gpui-kit.com/apps/argus/)、[GPUI Kit App Stories](https://gpui-kit.com/apps/)、[Design Guides](https://gpui-kit.com/docs/design-guides/) 和 [Coding Guides](https://gpui-kit.com/docs/coding-guides/)。
