# ChatGPT Proxy

macOS 原生 SwiftUI 启动器，使用指定的 HTTP/Mixed 代理启动 ChatGPT，并提供连通性检查、Codex 环境变量同步、启动守护和保活功能。当前版本：4.17.1（72）。支持 macOS 12 及以上的 Intel 和 Apple Silicon；ChatGPT 客户端本身还需支持当前电脑。

## 开始使用

1. 将应用拖入「应用程序」并打开。首次打开如遇系统安全提示，请在「系统设置（或系统偏好设置）→ 隐私与安全性」中按提示允许打开。详见[首次打开示意图](docs/首次打开-隐私与安全性.png)。
2. 首次打开会显示窗口并探测常见代理端口。确认代理地址和端口后，点击「启动 ChatGPT」。修改配置后选择「应用并重启 ChatGPT…」。
3. 新安装会申请登录时启动；如需批准，请在「工具 → 窗口与菜单栏 → 登录项设置」中操作。关窗默认收起到菜单栏，完全退出后后台守护停止。

新安装默认开启 Codex .env 自动同步、启动守护、守护退出后用代理重启、Codex 任务保活和合盖时忽略手动保活。接电保活、开盖保活、任务结束通知和代理异常通知默认关闭；升级保留已有设置。详细操作见[使用说明](使用说明.txt)和[功能总览](docs/功能总览与迭代历史.md)。

## 构建与发布

在 macOS 上使用 Swift 工具链，在项目目录执行：

```sh
zsh scripts/test.sh
zsh scripts/build.sh
zsh scripts/package-dmg.sh
```

应用输出为 `build/ChatGPT Proxy.app`。若存在被 Git 忽略的 `.local/bypass.txt`，两个构建脚本默认将其规则内嵌：每行一个域名或 `*.example.test` 形式的通配域名，支持空行和以 `#` 开头的整行注释。含本地规则的 DMG 名为 `ChatGPT-Proxy-macOS12-Universal-local.dmg`。已有本机配置不会被重置；新增内置规则只影响新建配置和恢复内置规则。

公开发布时运行 `zsh scripts/package-dmg.sh --public`（或 `zsh scripts/build.sh --public`），强制忽略本地规则文件；公开版 DMG 输出为 `dist/ChatGPT-Proxy-macOS12-Universal.dmg`。**内嵌值可从二进制读取，不要在规则中写入密钥或其他秘密。**
