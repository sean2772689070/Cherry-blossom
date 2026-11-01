# Tinycast 本地效率插件

两个基于 Tinycast Raycast 扩展机制的本地插件：双引擎翻译、本机 OCR 与文本工具。界面在 Tinycast 中显示，原生组件在扩展的 `assets/TinycastTools` 内，按操作启动、完成后退出，没有独立主窗口或 Dock 图标。

翻译交互采用选词后直接翻译、输入停顿自动翻译和一键复制。参考 [网易有道翻译的官方功能说明](https://apps.apple.com/us/app/youdao-translate/id491854842) 中的快捷键取词与实时文本翻译，界面仅保留原文、引擎与译文。

## 实现

- React / Raycast API 的 Form 在 Tinycast 的 JavaScriptCore 中运行，由 Tinycast 渲染原生界面。
- DeepSeek：插件 → 随包 Swift 组件 → 本机 OpenCode 适配服务 → OpenCode Go `deepseek-v4.1-flash`。
- 苹果离线翻译：插件 → 随包 Swift 组件 → 系统 `Translation.framework`，要求对应离线语言包。
- OCR：随包 Swift 组件调用 `Vision.framework`。
- JSON、编码与文本清理：插件内 JavaScript 计算。
- Apple 语言包在系统设置下载，插件可直接打开“语言与地区”；不再需要单独的语言包设置 App。

DeepSeek 的本机适配服务补全 OpenCode 所需的会话标识，继续沿用原有 DSH 凭据，供 Tinycast AI 聊天与翻译共用。服务只监听 `127.0.0.1:18904`，不是独立使用的翻译客户端。

## 构建

```sh
mkdir -p integrations/tinycast-tools/build
xcrun swiftc -parse-as-library -O integrations/tinycast-tools/native/TinycastTools.swift \
  -o integrations/tinycast-tools/build/TinycastTools
node integrations/tinycast-tools/build-extensions.mjs
xcrun swiftc integrations/tinycast-tools/native/MakeIcons.swift \
  -o integrations/tinycast-tools/build/MakeIcons
integrations/tinycast-tools/build/MakeIcons integrations/tinycast-tools/dist
```

在 Tinycast 设置 → 扩展 → 从文件夹添加，分别选择 `dist/tinycast-dual-translate` 和 `dist/tinycast-local-toolkit`。AI 适配服务及凭据沿用本机先前配置，不包含在插件的源代码或构建产物中。

## 验证

`tests/extensions.mjs` 使用 Tinycast 0.12.1 官方源码中的运行时测试工具，路径由 `TINYCAST_SOURCE` 指定：

```sh
TINYCAST_SOURCE=/path/to/tinycast node integrations/tinycast-tools/tests/extensions.mjs
```

覆盖自动翻译、输入防抖、取消旧请求、过期结果拦截、面板内缓存、引擎切换、失败重试、不自动读取旧剪贴板、OCR 传文以及本地文本工具。交互逻辑用模拟组件验证；真实 DeepSeek 请求和苹果语言包状态另行检查。

1.1.1：限制原生组件返回数据为 2 MiB，超限结束进程并提示；保留原快捷键与历史。已用官方 v0.12.1 runtime 测试工具验证，Tinycast 内真实 JSON 格式化通过。
