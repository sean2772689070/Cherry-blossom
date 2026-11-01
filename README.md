# Cherry blossom

原生 macOS 系统监控与维护工具，使用 SwiftUI、AppKit、C 和系统框架，面向 Apple Silicon。最低 macOS 14，使用 Swift 6 工具链。

## 功能

- 菜单栏显示 CPU、GPU、内存、磁盘、温度、风扇和网络速率，可调整顺序与刷新间隔。
- 独立快速面板按需显示内存排行、硬件详情和趋势；关闭后退出面板进程。
- 空间分析、大文件、旧文件、完整内容重复文件与相似照片，按需扫描并逐项预览。
- 安全规则垃圾清理：默认不选择文件，确认后移到废纸篓，支持操作记录与恢复。
- 应用发现、卸载预览、孤立残留、重复安装版本和安装包检查；支持已挂载的外接盘与自定义位置。
- Finder 新建文档、鼠标滚动和压缩解压由独立工具进程处理。7-Zip 编解码组件仅在归档任务期间启动。
- 风扇系统自动、固定转速和温度曲线；自定义控制由签名权限助手执行，包含温度保护与心跳超时回退。
- 可选 Tinycast 翻译、OCR 和文本工具集成，见 [插件说明](integrations/tinycast-tools/README.md)。

监控、前台和后台工具分离，扫描按需运行。硬件信息以系统实际提供的读数为准，不支持的传感器显示不可用。

## 下载与自动发布

安装包见 [Releases](https://github.com/sean2772689070/Cherry-blossom/releases)。当前提供 Apple Silicon（arm64）ZIP 和 SHA-256 校验文件；最低 macOS 14。

公开安装包采用 ad-hoc 签名，未进行 Developer ID 签名或公证。风扇写入和需权限助手的缓存回收不可用；常规监控与文件分析不依赖权限助手。首次打开可能需要按 macOS 的安全提示处理，登录项与 Finder 扩展仍需系统批准。

推送版本标签会自动运行隐私检查、测试、构建、签名校验和打包，全部通过后创建对应 Release：

```sh
git tag v0.12.1
git push origin v0.12.1
```

标签格式为 `vX.Y.Z`，也支持 `vX.Y.Z-rc.1` 等预发布标签。应用及组件版本从标签同步生成。Actions 中的 `Build and publish Release` 也可手动选择已有标签重试；已有 Release 的安装包不会被自动覆盖。流水线不需要上传个人签名私钥。

## 构建与测试

```sh
swift build -c release
swift test
```

构建应用包需要 Xcode Command Line Tools、`make`、Python 3 和可用的本地代码签名证书：

```sh
MINICARE_SIGN_IDENTITY="Copy Local Development" zsh scripts/build-app.sh
open "build/Cherry blossom.app"
```

`vendor/7zip` 随仓库提供对应源码及许可，打包时构建 Apple Silicon 编解码组件。签名身份可通过 `MINICARE_SIGN_IDENTITY` 指定。

当前权限助手的信任要求仍绑定既有应用标识和证书指纹；仓库不包含证书私钥。其他开发者使用自己的证书时，需要同步调整 `Sources/MiniCarePrivilegedHelper/Info.plist`、`Sources/MiniCarePrivilegedHelper/main.c` 和 `scripts/build-app.sh` 中的信任要求，并重新构建。仅设置签名身份不会自动完成这一步。当前打包方式用于本地开发，未提供 Developer ID 公证分发包。

本地更新使用 `zsh scripts/install-local.sh`。脚本先验证暂存应用，再备份旧版、撤销旧组件登记、替换并重新登记；`CHERRY_INSTALL_DIRECTORY` 可指定安装目录。

## 本机路径配置

个人磁盘名、项目目录和迁移目录不写入源码。需要时将 [配置示例](config/local-paths.example.json) 复制到：

```text
~/Library/Application Support/MiniCare/local-paths.json
```

修改示例中的路径并重新启动应用：

- `externalVolumePath`：选择扫描目录时的初始位置；未配置时使用用户主目录。
- `externalCodePath`：空间分析页的代码目录快捷入口；目录存在时显示。
- `storageMigrationPath`：已确认的用户数据迁移根目录。仅接受该根目录下与原用户目录相同的相对路径，不跟随任意符号链接。未配置或配置无效时停用迁移路径支持。

这些字段均可省略。普通已挂载外接盘的容量显示和应用发现不依赖此文件。该配置只保存在本机，不应提交。

## 数据与操作边界

- 监控与文件扫描在本机执行，不上传扫描内容。可选在线翻译会将用户提交的文本发送给所选服务；OCR 和本地文本工具在本机处理。
- 清理前提供预览，重新核对路径与文件身份；默认不选择垃圾、重复文件或照片。清理规则排除文档、下载、照片库、聊天数据库、项目和备份。
- 普通清理移到废纸篓，操作记录支持在身份未变化且原位置无冲突时恢复；清空废纸篓后无法通过记录恢复。Finder 的永久删除是单独的显式确认操作。
- 卸载基于已识别的归属证据；共享数据、运行中的应用、系统组件和权限不足的内容会保留或提示后续处理。
- APFS 克隆、硬链接、快照和权限会影响空间统计与实际释放量。相似照片需要人工核对。
- 温度与风扇依赖可用 SMC 接口；自定义风扇目标最高 4200 RPM，系统自动控制不受此上限约束。
- 偏好和操作记录位于 `~/Library/Application Support/MiniCare/`。关闭主窗口保留后台；菜单栏“彻底退出”结束各组件。

## 技术文档

- [垃圾清理规则与执行边界](docs/SAFE-JUNK-CLEANUP-20261030.md)
- [风扇控制设计](docs/FAN-CONTROL-DESIGN.md)
- [全功能优化实施索引](docs/COMPREHENSIVE-IMPLEMENTATION-20261029.md)

历史性能数字只代表对应测试条件下的测量，不是所有设备或负载的保证。个人验收截图、机器快照、偏好备份和本地构建报告不随公开仓库上传。

## 公开仓库的隐私检查

`.gitignore` 排除本地配置、密钥、个人备份、截图记录和构建产物。首次发布使用 GitHub 隐私邮箱；后续提交也应使用自己的 GitHub 隐私邮箱。

仓库提供提交检查：

```sh
git config --local core.hooksPath .githooks
python3 scripts/check-publication.py --tracked
```

检查会阻止已知个人路径、凭据格式和不应发布的文件进入提交；GitHub Actions 同样检查已跟踪文件。自动扫描有识别范围限制，加入新的配置或截图前仍需核对内容。

第三方组件许可保留在 `vendor/7zip/DOC/` 与 `vendor/tool-references/`，打包脚本将所需许可复制到应用包。
