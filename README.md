# ChatGPT Proxy

用现有的 HTTP / Mixed 代理启动 ChatGPT，把同一套代理和直连规则同步给 Codex CLI，**不改 Mac 的系统代理**。在菜单栏就能看到任务数、生成速度和剩余额度。

**[下载 macOS 通用版（DMG）](https://github.com/leosam1024/chatgpt-proxy/releases/latest/download/ChatGPT-Proxy-macOS12-Universal.dmg)** · [所有版本](https://github.com/leosam1024/chatgpt-proxy/releases) · [使用说明](使用说明.txt) · [功能与迭代记录](docs/功能总览与迭代历史.md)

支持 macOS 12 及以上的 Apple Silicon 和 Intel Mac。ChatGPT 客户端需单独安装；即使客户端不支持这台 Mac，也可以使用代理检测和 Codex CLI 相关功能。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/monitor-dark.png">
  <img src="docs/monitor.png" alt="运行监控：上方查看用量，中间对照生成速度和网络延迟，下方查看任务进度与额度">
</picture>

截图使用示例数据，展示 `main` 分支。下载链接指向最新发布版；要体验尚未发布的功能，可[从源码构建](#从源码构建)。

## 第一次使用

1. 打开 DMG，将 `ChatGPT Proxy.app` 拖入「应用程序」。如 macOS 提示无法验证开发者，请先确认来源可信，再参照[首次打开示意图](docs/首次打开-隐私与安全性.png)操作。
2. 先启动代理软件，再打开 ChatGPT Proxy。首次会探测常见端口。确认地址和端口，例如 `127.0.0.1:7890`。只支持 HTTP 或 Mixed，不支持纯 SOCKS。
3. 点击右下角的「启动 ChatGPT」。若客户端已在运行，先保存工作，再选「应用并重启 ChatGPT…」（⇧⌘R）。「显示 ChatGPT」只切回原窗口，不会应用新配置。已运行的 CLI 也需要重启。

新安装会申请登录时启动，之后默认静默启动。关窗后可从菜单栏重新打开，按 ⌘Q 完全退出。升级保留原有设置。

## 从哪里看起

| 页面 | 常用操作 |
| --- | --- |
| ⌘1 运行监控 | 查看当前任务、最近完成的 3 个主任务、服务延迟和额度；按服务商对比生成速度。 |
| ⌘2 代理配置 | 探测或锁定端口，编辑跳过规则，试算一个地址是否直连，更新 Codex `.env`。 |
| ⌘3 守护与保活 | 检查新启动的 ChatGPT 是否带代理，让 Mac 在任务期间保持唤醒，设置通知。 |
| ⌘4 设置 | 查看各个 Codex CLI 安装位置与版本，选择更新哪一份，调整菜单栏、导出或还原配置。 |

### 任务变慢了，先看哪一段？

点开任务看耗时分布。在「等待记录」中可以核对工具返回、请求和响应的时间。等待超过 15 秒时，应用会结合本机连接判断是否疑似上传缓慢；多个任务共用进程时，不会把整条连接的速度算给某一个任务。

| 进行中：查看等待记录 | 最近完成：回看整轮耗时 |
| --- | --- |
| ![含图片的任务出现慢上传迹象](docs/task-wait.png) | ![已完成任务的起止时间、用量与耗时分布](docs/task-completed.png) |

- **任务标识**：⚡ 表示 Fast。`WS` 或 `HTTP` 来自本轮最近一次有记录的模型请求，没有记录就留空。服务旁的「允许 WS」只说明配置允许使用 WebSocket。
- **网络与生成**：⌘R 只测服务，不扫描端口。HTTP 401 表示已收到响应，但需要认证。网络延迟不是模型生成耗时；自定义服务可以分别看代理和直连结果。
- **用量与费用**：「今天 / 昨天 / 近 7 天」只切换顶部概览。按本机现有的未压缩 Codex 会话记录统计，近 7 天含今天。一次提问可能产生多次模型请求。费用按 API 价格估算，不是账单。
- **额度来源**：优先显示当前服务的记录。若改为显示 ChatGPT 登录账号的额度，卡片会注明来源，避免把它当成自定义服务的余额。

<details>
<summary><strong>代理配置</strong> · 如何挑端口、检查直连规则？</summary>

蓝框是当前端口，绿色对勾表示官网可达，橙色感叹号表示端口已连接但官网不通。点失败端口先看原因，不会直接切换。填入不在常用列表中的端口时，会多出「自定义」一行。锁定后启动时不再扫描。

在「规则试算」输入地址，例如 `https://api.example.org/v1`，右侧会标出命中的 `*.example.org`。也可以从自定义服务详情把地址带过来。试算在本机完成，不发请求。

![代理配置：探测端口，试算地址并定位命中的自定义规则](docs/connection.png)

</details>

<details>
<summary><strong>守护与保活</strong> · 直接打开 ChatGPT 或关掉窗口会怎样？</summary>

启动守护只检查新启动的 ChatGPT。只有缺少有效代理参数、且本机 Clash / Mihomo 确认 TUN 已关闭时，才请求正常退出。启用代理重启后，确认退出才尝试重启一次。TUN 状态未知时放行。

收起到菜单栏后，守护和任务保活继续运行。保活阻止闲置自动休眠，仍可息屏和锁屏。还可以按时长、接电或开盖设置保活，单独开启等待审批、长时间无进展、工具连续失败或任务结束通知。

![守护与保活：定时、自动保活、启动守护和任务提醒](docs/keep-awake.png)

</details>

<details>
<summary><strong>设置</strong> · 如何更新 CLI 或恢复配置？</summary>

「zsh PATH」标出登录 zsh 优先找到的外部命令。选择独立安装的 CLI 更新，不会改动 ChatGPT 内置版本。重置时可单独选择代理地址、端口和跳过规则。导入、重置或还原前会备份当前配置。

![设置：多版本 CLI、菜单栏样式、配置管理与本机监控](docs/settings.png)

</details>

## 本机数据与联网

- **配置**：`~/.codex/chatgpt-proxy.json` 及其备份可能含 Clash Secret，请勿直接分享。「设置 → 配置管理 → 导出」会排除密钥和本机开关，分享前仍请检查地址及规则。
- **环境变量**：新安装默认自动同步 Codex 目录下的 `.env`（通常为 `~/.codex/.env`）。只更新 `HTTP_PROXY`、`HTTPS_PROXY`、`ALL_PROXY`、`NO_PROXY` 及其小写形式，保留其他内容。关闭同步不会删除文件。
- **网络检测**：连通性检测不发送 API 密钥，不调用模型。出口 IP 查询与服务检测共用周期，第三方查询服务会看到出口 IP。收起窗口后，仅在开启代理异常提醒时按周期检查官网。
- **任务与价格**：会话日志在本机分析。每 6 小时检查 [Agent Speed 价格表](https://github.com/zoefix/agent-speed/blob/main/spec/assets/prices.json)，更新价格时不上传会话内容。

## 从源码构建

在 macOS 上安装支持双架构的 Swift 工具链，进入仓库根目录：

```sh
zsh scripts/test.sh
zsh scripts/package-dmg.sh --public
```

公开版输出为 `dist/ChatGPT-Proxy-macOS12-Universal.dmg`。只构建应用可运行 `zsh scripts/build.sh --public`，产物为 `build/ChatGPT Proxy.app`。

需要内置自己的直连规则时，在 Git 忽略的 `.local/bypass.txt` 中每行写一条域名或通配域名，例如 `*.example.test`。支持空行和以 `#` 开头的整行注释。去掉 `--public` 后，打包文件名以 `-local.dmg` 结尾。新增内置规则只影响新建配置和恢复内置规则。

**规则可从二进制中读取。不要写入密钥，公开分发务必使用 `--public`。**

### 源码导航

- [App](Sources/ChatGPTProxy/App) 串联应用生命周期、菜单栏和各项操作；[UI](Sources/ChatGPTProxy/UI) 按页面组织视图与通用控件。
- [Configuration](Sources/ChatGPTProxy/Configuration) 管理配置、直连规则和环境变量；[Network](Sources/ChatGPTProxy/Network) 负责探测与网络质量统计。
- [Monitoring](Sources/ChatGPTProxy/Monitoring) 分为任务识别、日志读取、实时指标和历史用量。排查计时问题可从 [CodexMetrics](Sources/ChatGPTProxy/Monitoring/Metrics/CodexMetrics.swift) 开始。
- [Launch](Sources/ChatGPTProxy/Launch)、[Wake](Sources/ChatGPTProxy/Wake) 和 [Installation](Sources/ChatGPTProxy/Installation) 分别处理客户端启动与守护、系统保活和安装更新。行为测试在 [Tests](Tests)。
