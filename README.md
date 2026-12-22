# ChatGPT Proxy

用已有的 HTTP / Mixed 代理启动 ChatGPT，不必修改 Mac 的系统代理。也可以把同一套代理和直连规则同步给 Codex CLI。

**[下载 macOS 通用版（DMG）](https://github.com/leosam1024/chatgpt-proxy/releases/latest/download/ChatGPT-Proxy-macOS12-Universal.dmg)** · [版本记录](https://github.com/leosam1024/chatgpt-proxy/releases) · [使用说明](使用说明.txt)

启动器支持 macOS 12 及以上版本，兼容 Apple Silicon 和 Intel。ChatGPT 桌面客户端需另行安装；即使电脑不支持该客户端，也能使用网络检测和 Codex 环境变量同步。

## 开始使用

1. 打开 DMG，把 `ChatGPT Proxy.app` 拖入「应用程序」。
2. 先启动你的代理软件，再打开 ChatGPT Proxy。若 macOS 提示无法验证开发者，请先确认下载来源，再参考[首次打开示意图](docs/首次打开-隐私与安全性.png)。
3. 首次运行会自动探测常见端口。确认代理地址和端口（例如 `127.0.0.1:7890`），点击右下角的「启动 ChatGPT」。如果 ChatGPT 已在运行，选择「应用并重启 ChatGPT…」。

首次运行会申请登录时启动，之后默认静默启动。关窗后可从菜单栏重新打开；按 ⌘Q 完全退出并停止守护。

## 代理与连通性

- **检查网络**：查看 ChatGPT 官网和 Codex 接口的响应时间，比较自定义服务走代理和直连时的表现。检测不发送 API 密钥；图中的 HTTP 401 表示接口可达，但需要认证。
- **设置直连规则**：在「跳过代理」中添加域名或 IP，输入网址即可在本机试算会命中哪条规则。
- **同步 Codex**：新安装默认自动更新 `~/.codex/.env` 中的代理项，保留其他内容。重启已运行的 CLI 后生效，可在「工具」中关闭同步。

![代理与连通性：探测常见端口，对比自定义服务的代理与直连延迟（示例数据）](docs/connection.png)

## 守护与保活

- **启动守护**：直接打开 ChatGPT 时，只有在缺少有效代理参数、且本机 Clash / Mihomo 确认 TUN 已关闭时，守护才会请求 ChatGPT 正常退出。确认退出后，尝试用指定代理重启一次。
- **任务保活**：检测到本机 Codex 桌面或 CLI 任务时，阻止 Mac 因闲置而自动休眠，仍可息屏和锁屏。也可以手动选时长，或设置接电、开盖时保活。

![守护与保活：查看运行中的任务，设置保活条件和启动守护（示例数据）](docs/keep-awake.png)

新安装默认开启启动守护、代理重启和任务保活。升级保留原有设置。更多选项见[功能总览与迭代历史](docs/功能总览与迭代历史.md)。

## 构建与发布

在 macOS 上使用 Swift 工具链，运行测试并打包公开版：

```sh
zsh scripts/test.sh
zsh scripts/package-dmg.sh --public
```

公开版输出到 `dist/ChatGPT-Proxy-macOS12-Universal.dmg`。只需构建应用时，运行 `zsh scripts/build.sh --public`，输出为 `build/ChatGPT Proxy.app`。

如需内置自己的直连规则，可在 Git 忽略的 `.local/bypass.txt` 中每行写一个域名或通配域名（如 `*.example.test`），支持空行和以 `#` 开头的整行注释。构建时去掉 `--public` 即可嵌入这些规则，打包文件名以 `-local.dmg` 结尾。新增内置规则只影响新建配置和恢复内置规则。

**本地规则可从二进制中读取。请勿写入密钥，公开分发时务必使用 `--public`。**
