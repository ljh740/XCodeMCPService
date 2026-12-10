# XCodeMCPService

[English](README.md)

本地 MCP Gateway — 将 `xcrun mcpbridge` 和其他 stdio MCP Server 聚合为一个稳定的 Streamable HTTP endpoint。

Xcode 27+ 已原生提供 headless MCP 和持久授权。只连接一个 Xcode、且客户端支持 stdio 时，应优先直接运行 [`xcrun mcpbridge`](https://developer.apple.com/documentation/xcode/giving-agentic-coding-tools-access-to-xcode)，无需安装本项目。本项目适用于需要 HTTP transport、多 MCP Server 聚合、统一进程治理或旧版 Xcode 兼容的场景。

```
MCP Client ──HTTP/POST──▶ XCodeMCPService ──stdio──▶ MCP Server (xcrun mcpbridge)
           ◀──JSON-RPC───                  ◀──pipe──
```

## 是否需要本项目

| 场景 | 推荐方式 |
|------|----------|
| Xcode 27+、单个本地 Agent、客户端支持 stdio | 直接配置 `xcrun mcpbridge` |
| 客户端只支持 HTTP，或多个客户端需要稳定的 localhost endpoint | 使用 XCodeMCPService |
| 需要聚合多个 MCP Server、统一超时、重启和日志 | 使用 XCodeMCPService |
| Xcode 26.3+，需要绑定运行中的 Xcode | 使用 XCodeMCPService 的兼容模式 |

Xcode 27+ 原生直连示例：

```json
{
  "mcpServers": {
    "xcode-tools": {
      "command": "xcrun",
      "args": ["mcpbridge"]
    }
  }
}
```

首次使用 headless MCP 时，按当前 `xcode-select` 指向的 Xcode 启用一次：

```bash
sudo xcrun mcp-server enable
xcrun mcp-server status
```

> 本项目不会自动执行 `mcp-server enable`，也不会自动启用 `--unsafe-always-allow-all-agents`。Apple 仅建议在隔离的无人值守环境中使用 unsafe 模式；日常开发机应保留 Agent 授权检查。

## 功能特性

- **多服务器聚合** — 同时管理多个 MCP 子进程并自动聚合下游 capabilities；单下游时对外暴露原始 tool 名，多下游时才切换为命名空间前缀（`serverName__toolName`）避免冲突
- **MCP 兼容** — 保留下游工具的标题、annotations、输入与输出 schema、图标、元数据和结构化结果；旧版 Xcode 未提供的可选字段保持缺省
- **Streamable HTTP Transport** — 基于 `NWListener` 的轻量 HTTP 服务器，提供 `/mcp` endpoint，仅监听 localhost
- **会话管理** — 每个客户端独立会话，安全 token 标识
- **进程生命周期** — 崩溃检测 + 指数退避自动重启
- **macOS 状态栏应用** — 可视化服务状态，一键启停
- **真机解锁提醒** — `RunAllTests` / `RunSomeTests` / `RunProject` 目标为真机时，等构建完成（DerivedData 出现新的构建日志）后再通过 `devicectl` 轮询锁屏状态；设备持续锁定 30 秒后，状态栏应用在每块屏幕上持续显示仿 Apple Intelligence 的边缘流光和抖动提示，直到解锁或调用结束、被取消

### Apple Xcode 指南

Bridge 为所有接入的 MCP 客户端提供两个共享的只读工具：

| 工具 | 用途 |
|------|------|
| `xcode_guides_list` | 列出 Apple 指南摘要、引用文件路径及实际绑定的 Xcode build。 |
| `xcode_guides_read` | 按 `name` 和可选的相对 `path` 读取内容，默认读取 `SKILL.md`；可传入列表中的 `expectedBuild`，版本变化时明确报错。 |

首次使用时，服务使用当前下游实际解析出的 `DEVELOPER_DIR` 执行 `xcrun agent skills export --output-dir …`。导出成功后按 Xcode 路径与 build 缓存在 `~/Library/Caches/XCodeMCPService/Guides`，多个客户端共享同一次导出。导出失败明确报错，不用旧版冒充新版。所选 Xcode 必须支持该导出命令；若安装目录的 build 已变化而下游仍绑定旧版，需要先重连该下游。显式 `MCP_XCODE_PID` 绑定目前无法核验对应 build，因此不提供指南。多个 Xcode 下游同时运行时，两个工具均需传 `serverName`。

读取结果包含 `content`、`totalCharacters` 和 `nextOffset`；存在 `nextOffset` 时继续读取，直到该字段消失。`offset`、`limit` 按 Unicode 字符计数，默认每次 8000，最多 16000。文件必须是导出目录内不超过 2 MiB 的普通 UTF-8 文本，拒绝路径越界和符号链接。引用脚本只返回文本，不由这些工具执行。

更新服务并重连客户端即可发现工具，无需修改 MCP 地址。这不会安装 Codex／Claude 原生 skill，也不保证客户端自动加载；现有项目规则继续保留。

### LLDB 回收

在提供 `lldb-mcp` 的 Xcode 版本上，每个 HTTP 会话拥有独立的 LLDB 适配器，空闲 30 分钟后回收。LLDB 调用默认保留原有最长请求预算（`bridge.timeout` 与 `bridge.toolTimeouts` 中的最大值，单位毫秒），可通过 `bridge.toolTimeouts["lldb__command"]` 等 LLDB 工具名覆盖单次调用超时。初始化使用 `bridge.capabilityTimeout`。调用超时或取消时关闭该会话的适配器，可能结束由它创建的调试会话，后续调用会重新启动适配器。关闭会话也会取消尚未完成的适配器初始化。

启动阶段在 MCP 握手完成前采集后台进程归属。清理时确认进程退出，失败记录保留在内存中，并在服务运行期间每 30 秒重试。只处理已确认归属的进程，使用采集的进程启动时间检查 PID 复用。归属记录不跨服务重启持久化，也不会自动终止无关或历史遗留且归属不明的 LLDB 进程。

## 系统要求

- macOS 15.0+
- Swift 6.0+
- Xcode 26.3+（`xcrun mcpbridge` 支持）

## 安装

```bash
git clone git@github.com:ljh740/XCodeMCPService.git
cd XCodeMCPService

# 构建 .app（推荐）
bash build-app.sh

# 查看可用身份；Xcode 27 长期授权需要 Apple 信任链中的签名身份
security find-identity -v -p codesigning

# 本机安装可使用 Apple Development，并关闭分发用 secure timestamp
CODE_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" \
CODE_SIGN_TIMESTAMP=none \
bash build-app.sh

# 安装到 Applications
cp -r "build/XCode MCP Service.app" /Applications/
```

> 未设置 `CODE_SIGN_IDENTITY` 时，脚本从当前 Keychain 搜索列表发现有效的 Apple 代码签名身份。优先选择唯一匹配本应用未过期 Xcode signed 授权的候选 Team；没有匹配时，仅在候选 Team 唯一的情况下自动选择。多个 Team 无法唯一确定时会提示显式设置 `CODE_SIGN_IDENTITY`，并保留 ad-hoc 签名，不替用户选择个人或公司身份。同一 Team 内优先开发证书，再按到期时间和指纹稳定排序。Team ID 读取证书 OU，不使用名称括号。
>
> 自动发现依赖可选的 Ruby/OpenSSL，不安装依赖、不解锁 Keychain、不修改 Xcode 授权。依赖缺失、Keychain 不可读或无有效证书时回退 ad-hoc。`mcp-server` 仅用于偏好匹配，缺失时仍可选择唯一 Team；没有证书的 CI 保持可用。设置 `CODE_SIGN_IDENTITY="-"` 可跳过检测并强制 ad-hoc，显式指定身份可保证签名选择可复现。实际签名失败仍终止构建，不静默降级。自动选中的开发证书默认关闭时间戳，Developer ID 默认保留安全时间戳；显式 `CODE_SIGN_TIMESTAMP` 优先。ad-hoc 和普通自签名证书可能仅获 Xcode 临时授权；分发请显式选择 `Developer ID Application`。两个可执行文件的 Apple Events entitlement 均保留。

构建产物位于 `build/XCode MCP Service.app`，包含：

| 组件 | 路径 | 说明 |
|------|------|------|
| 状态栏应用 | `Contents/MacOS/XCodeMCPStatusBar` | 主入口，状态栏可视化管理 |
| CLI 服务 | `Contents/MacOS/XCodeMCPService` | 命令行服务（适合后台运行） |

打包脚本还会额外产出：

| 产物 | 路径 | 说明 |
|------|------|------|
| DMG 镜像 | `build/XCodeMCPService.dmg` | 推荐的 macOS 分发包 |
| SHA-256 | `build/XCodeMCPService.dmg.sha256` | DMG 校验值 |
| Zip 压缩包 | `build/XCodeMCPService.app.zip` | App 压缩包（自动选择签名身份，无法确定时回退 ad-hoc） |
| SHA-256 | `build/XCodeMCPService.app.zip.sha256` | 压缩包校验值 |

> 独立二进制的真实目录请通过 `swift build -c release --show-bin-path` 查询。

## 快速开始

### 1. 创建配置文件

```bash
mkdir -p ~/Library/Application\ Support/XCodeMCPService
```

```json
{
  "bridge": {
    "port": 13339,
    "host": "127.0.0.1",
    "timeout": 30000,
    "toolTimeouts": {
      "xcode-tools__BuildProject": 2400000,
      "xcode-tools__RunAllTests": 2400000,
      "xcode-tools__RunSomeTests": 2400000
    },
    "capabilityTimeout": 15000,
    "logLevel": "info"
  },
  "servers": [
    {
      "name": "xcode-tools",
      "command": "xcrun",
      "args": ["mcpbridge"],
      "enabled": true
    }
  ]
}
```

保存为 `~/Library/Application Support/XCodeMCPService/config.json`。

> 不创建配置文件时，服务会使用内置默认配置（端口 13339，自动启动 `xcrun mcpbridge`）。服务会优先选择当前运行的唯一 Xcode；多实例时优先当前活跃或 `xcode-select` 选中的安装。Xcode 27 的 headless MCP 已启用时，每次启动或重建都会按所选安装解析当前 Xcode Service 进程，并将其 PID 注入 `MCP_XCODE_PID`，避免自动路由回连前台 Xcode。不缓存 PID；找不到唯一 Service 进程时记录警告并退回原来的无绑定行为。显式 `env.MCP_XCODE_PID` 优先（应移除临时测试值才能启用自动发现）。该绑定面向 headless 工作区；仅在 GUI 中打开的工作区需显式绑定 GUI。旧版 Xcode 或未启用 headless 模式的 Xcode 27 才绑定检测到的 GUI 进程。Xcode 启动或退出后，服务会重新解析绑定，只重启 Xcode 或连接方式发生变化的 server，并等待进行中的工具调用（如构建、测试）结束后再切换；状态栏菜单也可单独重启某个 server。可通过 server 的 `env.DEVELOPER_DIR` 或 `env.MCP_XCODE_PID` 显式覆盖，显式覆盖时不会自动切换。首次启动时自动写入默认路径。

Xcode 27 的 headless MCP 只需针对当前选中的 Xcode 启用一次：

```bash
sudo xcrun mcp-server enable
xcrun mcp-server status
```

如需显式指定另一个 Xcode，可仅在命令中传入其 Developer 目录：

```bash
sudo env DEVELOPER_DIR="/path/to/Xcode.app/Contents/Developer" xcrun mcp-server enable
```

### 2. 启动服务

```bash
# 通过 .app 启动（状态栏应用）
open "/Applications/XCode MCP Service.app"

# 或通过 CLI 启动
BIN_DIR="$(swift build -c release --show-bin-path)"
"$BIN_DIR/XCodeMCPService"

# 指定配置文件
"$BIN_DIR/XCodeMCPService" --config /path/to/config.json

# 通过环境变量
CONFIG_PATH=/path/to/config.json "$BIN_DIR/XCodeMCPService"
```

### 3. 配置 MCP 客户端

在 MCP 客户端的配置文件中添加：

```json
{
  "mcpServers": {
    "local-mcp": {
      "type": "http",
      "url": "http://127.0.0.1:13339/mcp"
    }
  }
}
```

## 配置参考

### BridgeConfig

| 字段 | 类型 | 默认值 | 说明 |
|------|------|--------|------|
| `port` | Int | `13339` | HTTP 监听端口 |
| `host` | String | `"127.0.0.1"` | 监听地址（仅支持 `127.0.0.1` 或 `localhost`） |
| `timeout` | Int | `30000` | 请求超时（毫秒） |
| `toolTimeouts` | {String: Int} | 上例中的三项覆盖 | 按 `server__tool` 规范名配置工具超时（毫秒） |
| `capabilityTimeout` | Int | `15000` | 启动和重连时获取单类 capability 的超时（毫秒） |
| `logLevel` | String | `"info"` | 日志级别：debug / info / warn / error |

省略 `toolTimeouts` 时启用三项 40 分钟默认值，旧配置文件也适用。显式配置的表替换默认表；`{}` 禁用所有覆盖。即使单服务器客户端使用无前缀工具名，配置键仍须带上配置中的服务器名。已知 Xcode 查询（工作区／运行目标／scheme 列表、导航问题、文件读取与搜索、构建／测试结果查询）默认最多 30 秒，显式工具覆盖优先。其他工具、资源和提示词继续使用 `timeout`。每项覆盖值至少为 1000 毫秒。HTTP 按最长请求超时额外等待 5 秒，以便回传结果。业务请求超时会立即重建对应下游连接，即使 ping 仍成功；共用该连接的其他请求可能失败，需要重试。HTTP 断开只取消对应请求。修改配置后需重启服务，并将客户端工具超时设为至少 40 分钟以支持这些长任务。

传入 `workspaceIdentifier` 的路径会在转发和设备检查前通过 `XcodeListWorkspaces` 换算为 ID，同时支持纯文本和 Xcode Service 返回的 JSON `message` 包装。未匹配或匹配不唯一时直接报错，请使用列表返回的 workspace ID。相对路径直接拒绝，不按服务工作目录猜测。

### ServerConfig

| 字段 | 类型 | 默认值 | 说明 |
|------|------|--------|------|
| `name` | String | — | 服务器唯一名称 |
| `command` | String | — | 启动命令 |
| `args` | [String] | `[]` | 命令参数 |
| `env` | {String: String}? | `nil` | 环境变量 |
| `enabled` | Bool | `true` | 是否启用 |

### 配置文件查找顺序

1. `--config` 命令行参数
2. `CONFIG_PATH` 环境变量
3. `~/Library/Application Support/XCodeMCPService/config.json`
4. 内置默认配置（首次启动时自动写入默认路径）

### 日志

日志文件按日期存放在 `~/Library/Application Support/XCodeMCPService/logs/` 目录下，格式为 `yyyy-MM-dd.log`。同时输出到 stderr。

## 测试

```bash
swift test
```

测试覆盖：HTTP 解析/序列化/路由、会话管理、ResponseQueue、ID 映射、Xcode 运行时选择和进程生命周期管理等。

## CI/CD

- `.github/workflows/ci.yml`：在每次 push 和 pull request 时执行 `swift build -c release` 与 `swift test --parallel`。
- `.github/workflows/release.yml`：在推送 `v*` tag 或手动触发时执行 `bash build-app.sh`，并上传 `.app`、`dmg`、`zip` 及对应的 SHA-256 校验文件作为 workflow artifact。
- tag 构建会把 `build/XCodeMCPService-<tag>.dmg`、`build/XCodeMCPService-<tag>.dmg.sha256`、`build/XCodeMCPService-<tag>.zip`、`build/XCodeMCPService-<tag>.zip.sha256` 自动发布到同名 GitHub Release。

## 许可证

MIT License

## 致谢

- [Model Context Protocol](https://modelcontextprotocol.io/) — MCP 规范
- [swift-sdk](https://github.com/modelcontextprotocol/swift-sdk) — MCP Swift SDK
