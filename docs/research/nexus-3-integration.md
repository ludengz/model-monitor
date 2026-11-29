# 新一代 Nexus 的模型额度监控接入研究

> 这份调研写于 Model Monitor 从原项目拆分出来之前。文中提到的 `build-patch.js`、`deploy.ps1` 和 `app.asar` 注入流程属于原项目的 Nexus 2 路径，不在本仓库中。

研究日期：2026-09-25。研究对象是 [hellonexus.com 的新 Nexus](https://hellonexus.com/)，不是 HYTE Nexus 2。本次仅做官方文档、公开源码及项目文档研究；未安装 app、修改 Nexus 文件、部署 widget 或更改机器设置。

## 结论

**现阶段最合适的是保留现有本地 bridge，将显示层做成独立的 WebView2 小窗；中长期的理想形态是 Nexus SDK app，但目前 SDK 缺少我们需要的受控本地数据入口。**

新 Nexus 已经有实际实现的 SDK worker runtime、app 安装目录与 Add Widget 集成，不能说它“完全没有扩展机制”。但 SDK app 的网络代理明确拒绝 loopback、私网和明文 HTTP，所以不能把现有 `http://127.0.0.1:17777/usage.json` 直接交给 SDK 的 `useFetch`。把端口换成 HTTPS、改为 `localhost` 或 NAS 私网地址也不能解决这个约束。[SDK 能力文档](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/sdk/docs/CAPABILITIES.md)、[实际代理实现](https://github.com/hello-nexus/nexus-service/blob/5c55fd825909317035e3129c9c5b8cedad700ab3/src/Widgets/AppProxyService.cs)

这里的“独立 WebView2 小窗”是待实现并验证的建议，不是已经装好的 Nexus widget。它继续直接显示本机 bridge 的脱敏数据，避免把本地额度数据发布到公网，也无需修改 Nexus 安装包。若首要目标是完全融入 Nexus 网格，应等待或贡献正式的本地数据 capability，而不是为显示几个数值维护整个 Nexus fork。

## 版本和证据基线

官方 GitHub Releases API 在研究时返回最新版本为 **v3.0.18-beta.1**，发布时间 `2026-09-25T20:44:02Z`，标记为 prerelease。官网 changelog 的搜索抓取仍停留在较早版本，因此本研究以发布 tag 为准。[发布页](https://github.com/hello-nexus/nexus/releases/tag/v3.0.18-beta.1)、[官方 Releases API](https://api.github.com/repos/hello-nexus/nexus/releases?per_page=3)

该发布 tag 固定的组件提交如下；后文源码链接固定到这两个版本，避免把 main 分支上的后续开发当成已发布行为。[发布 tag 的 Git tree API](https://api.github.com/repos/hello-nexus/nexus/git/trees/v3.0.18-beta.1)

| 组件 | 发布时提交 |
|---|---|
| `nexus-service` | `5c55fd825909317035e3129c9c5b8cedad700ab3` |
| `nexus-web` | `3f1bd8647e2b53617f0348c35fde2ca2941cb432` |

主研究代理另行只读确认本机正在运行 `C:\Program Files\Nexus\Nexus.exe`，产品版本为 `3.0.18-beta.1`，安装目录含 `wwwroot/sdk-runtime.mjs`，`C:\ProgramData\Nexus\apps` 存在且为空。这里只记录其检查结果，未读取或保存运行时凭证、账户数据或模型额度详情。

## 新旧应用的关系

新 Nexus 是原生服务加系统 WebView：后端为 .NET 10 Native AOT，前端为 React/TypeScript。项目 README 明确说明没有 Electron runtime；本地 dashboard 默认由 `9400` 提供。现有仓库的 `build-patch.js`、`deploy.ps1` 和旧 `app.asar` 注入流程是 Nexus 2 专用，不能移植部署到新应用。[官方项目架构](https://github.com/hello-nexus/nexus/tree/v3.0.18-beta.1)、[本项目 README](../../README.md)

新应用可以导入 HYTE Nexus 2 的面板设置；这是配置迁移能力，不代表会执行旧的注入脚本或迁移自定义 ASAR 补丁。[官方 FAQ](https://hellonexus.com/faq)

## SDK 已有实现，但作者工具仍是预览

发布版本内已有如下完整链条：

- 服务发现 `nexus.app/1` app，读取 `manifest.json` 和 `widget.mjs`。
- 前端将安装 app 转为 `app:<id>` 的面板类型。
- `source: user` 的 app 可以进入普通发行版的 Add Widget 列表，无须为此开启开发工具构建。
- app 在隔离 Web Worker 内运行 React，通过宿主提供的组件渲染；它不是可以任意加载 HTML、CSS 和 iframe 的网页容器。[AppRegistry](https://github.com/hello-nexus/nexus-service/blob/5c55fd825909317035e3129c9c5b8cedad700ab3/src/Widgets/AppRegistry.cs)、[marketplaceRegistry](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/src/widgets/marketplaceRegistry.ts)、[SDK 渲染模型](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/sdk/README.md)

官方作者包名称是 `@hello-nexus/sdk`，UI import 为 `@hello-nexus/sdk/ui`。发布说明仍写 **Private preview / GitHub Packages**，要求 `read:packages` token；package 配置为 `0.4.1`、restricted。不能把普通公网 npm 安装视为已经确认的可用流程，也没有验证当前账户是否有此包的下载权限。[作者包说明](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/sdk/publish/README.md)、[package 配置](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/sdk/publish/package.json)

公开源码内的 CLI 已实现 `new`、`build`、`dev`、`validate`，可以使用源码树的 runtime 构建；本次没有实际安装依赖或运行构建。源码中的部分旧 README 与 capability 示例仍使用旧 package 名、旧状态描述；实际开发应以发布版 CLI、类型和 renderer 代码为准。例如 manifest 的 `surfaces` 是 `y70`、`desktop`、`phone` 等设备 surface，`cell` / `page` 是组件渲染入口，两者不能混用。[CLI 实现](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/sdk/cli/nexus-app.mjs)

官网主页仍把 community SDK 写成 planned。这与已存在的运行时代码并不矛盾：**可运行的扩展基础已交付；面向普通第三方作者的公开、稳定、端到端发行流程尚不能据此认定成熟。**[官网主页](https://hellonexus.com/)

## 自定义 widget 实际如何安装

依据发布源码，Windows 用户 app 的根目录为 `%ProgramData%\Nexus\apps`；`C:\Program Files\Nexus\apps` 属于应用附带内容。用户目录同名 app 优先于 bundled app。生产服务会限制 app 目录写 ACL 为 SYSTEM 和 Administrators，因此侧载通常涉及一次管理员复制操作。[AppInstallPaths](https://github.com/hello-nexus/nexus-service/blob/5c55fd825909317035e3129c9c5b8cedad700ab3/src/Widgets/AppInstallPaths.cs)

规划的包结构可以是：

```text
C:\ProgramData\Nexus\apps\com.example.model-monitor\
  manifest.json
  widget.mjs
  assets\icon.svg
```

目录名必须与 manifest `id` 完全一致，manifest 使用 `schema: nexus.app/1`、`runtime: sdk`，需要 `widget.mjs`。读取根目录本身未做签名验证；第三方 app 的 `driver` block 会被忽略，不能依此让 Nexus 帮我们启动任意 native collector。registry 首次读取时扫描，源码没有 filesystem watch；手动侧载后应安排正常重启并检查发现结果。[AppRegistry](https://github.com/hello-nexus/nexus-service/blob/5c55fd825909317035e3129c9c5b8cedad700ab3/src/Widgets/AppRegistry.cs)

发现成功后，正常入口是 **Devices → Y70 → Widgets → Add Widget → 选择 app**。之后使用原有网格布局和 widget 尺寸设置。[面板操作文档](https://hellonexus.com/docs/guides/remote-devices/panel-widgets)、[用户 app 的列表条件](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/src/widgets/marketplaceRegistry.ts)

不要把 `POST /apps-api/install` 当作上传任意 ZIP 的导入 API：实现是按 id 找到已经发现的包，然后复制至用户目录。商店下载走另一条 store/install 路径，包含目录清单、hash 与 entitlement 检查。未找到文档化的通用本地 ZIP 导入按钮或将任意 URL 变成 widget 的功能。[AppInstaller](https://github.com/hello-nexus/nexus-service/blob/5c55fd825909317035e3129c9c5b8cedad700ab3/src/Widgets/AppInstaller.cs)、[AppRoutes](https://github.com/hello-nexus/nexus-service/blob/5c55fd825909317035e3129c9c5b8cedad700ab3/src/Routes/AppRoutes.cs)

以上为源码支持的安装路径，**未完成模型监控包的实机侧载、渲染和升级保持验证**。

## 为什么现有 bridge 不能直接变成 SDK app

本项目已将采集和显示分离：后台 collector 持有各 provider 的凭证，前端只读 `127.0.0.1:17777/usage.json` 的脱敏快照。旧显示层使用 `nexus-app://y70` origin，bridge 也有相应 Origin 白名单。[本项目 README](../../README.md)

新 SDK 的约束是：

1. Worker 没有一般网页的 `fetch`、WebSocket、DOM 和存储访问；数据通过 SDK 提供的 broker 获取。
2. `net.fetch` 需要 manifest host allowlist，且 URL 必须为 HTTPS。
3. 服务还检查目标 IP / DNS 结果并拒绝 loopback、RFC1918、link-local、CGNAT 等地址；添加 allowlist 不会豁免此检查。
4. `useSensor` 读取的是宿主已提供的硬件读数；它没有声明新数据源或注入模型使用率的能力。[SDK 文档](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/sdk/docs/CAPABILITIES.md)、[AppProxyService](https://github.com/hello-nexus/nexus-service/blob/5c55fd825909317035e3129c9c5b8cedad700ab3/src/Widgets/AppProxyService.cs)、[sensorFlatten](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/src/sandbox/sensorFlatten.ts)

检查发布版 OpenAPI、AppRoutes、传感器 provider 目录和 dispatch action 后，**没有找到文档化的自定义数字传感器注册、模型监控数据推送或本地外部数据源 API**。这里是已检查范围内的否定结论，不是声称穷尽每条内部路径。`POST /monitoring/events` 是事件记录，不能据其存在认定可提供实时百分比传感器。[发布版 OpenAPI](https://github.com/hello-nexus/nexus-service/blob/5c55fd825909317035e3129c9c5b8cedad700ab3/docs/openapi.json)

虽然存在 `PATCH /apps-api/instance/{instanceId}/settings`，但它修改持久化的 widget config，仅接受 manifest 声明的 key，并非 telemetry 数据通道。将不断变化的额度塞进 settings 会引入配置写入、实例发现、同步与刷新问题；本次不推荐这种绕行，也未将其描述为实测可用。[WidgetSettingsService](https://github.com/hello-nexus/nexus-service/blob/5c55fd825909317035e3129c9c5b8cedad700ab3/src/Widgets/WidgetSettingsService.cs)、[settingsBridge](https://github.com/hello-nexus/nexus-web/blob/3f1bd8647e2b53617f0348c35fde2ca2941cb432/src/widgets/settingsBridge.ts)

## 方案选择

| 方案 | 与现有采集器的适配 | Nexus 集成 | 当前判断 |
|---|---|---|---|
| 独立 WebView2 小窗 | 可继续直接使用本地脱敏 JSON | 独立窗口，不参加 Nexus 网格分页 | **当前推荐**；主要工作在显示层、窗口位置和生命周期 |
| 独立浏览器 app/kiosk 窗口 | 同样可提供本地页面并复用 bridge | 窗口控制更有限 | 适合先验证页面；不能默认它有透明、置顶、触控穿透能力 |
| 官方 SDK app | 当前网络沙盒拒绝本地 bridge | 网格、主题、尺寸、分页最自然 | **长期优选**，先解决官方受控本地数据 capability |
| 内置网页 URL widget | 没有找到此能力 | 未证实 | 不可据此规划；URL deck 按钮不等于嵌入网页 |
| 持续维护 Nexus fork / 修改发布前端 | 可自行增加数据入口 | 可以很深 | 升级和维护成本不值得作为此功能首选 |
| 沿用 Nexus 2 ASAR 补丁 | 新架构无相同入口 | 不适用 | 不使用旧部署脚本更新新 Nexus |

表中的取舍是工程建议。SDK 能力和网页 widget 限制依据前文源码；官方内置 widget 目录未列出通用 Webpage/Browser widget。[官方 widget 目录](https://hellonexus.com/docs/guides/remote-devices/panel-widgets)

## 独立窗口建议的实施边界

继续保留现有 collector。当前 HTTP server 只提供 `/usage.json`，需要新增例如 `/monitor` 的完整 HTML/CSS 页面，再由轻量桌面窗口承载；直接打开 JSON 不构成完成监控界面。显示的仍然是 Claude、Codex、可选 Kimi / Antigravity 行、reset time、更新时间和 stale 状态。页面与 JSON 尽量由同一 loopback origin 提供，bridge 的 Origin 检查按这一明确的 origin 调整，不能直接放宽为任意来源。现有 `claude-widget.js` 的渲染逻辑可复用，但旧 DOM 注入入口和绝对定位需改为独立页面布局；以上均为后续实施方案。

Y70 在 Windows 中本身就是一块显示器，新 Nexus 允许在 **Devices → Y70 → Settings** 控制 `Show Panel` 与 `Keep panel clear of other windows`。后者会把落在 Y70 上的其他窗口移回主屏；共存 overlay 必须处理此选项，否则窗口可能被驱赶。若希望整块 Y70 专门显示监控页面，可关闭 Show Panel。[Y70 设置说明](https://hellonexus.com/docs/guides/remote-devices/touch-panels)

整屏显示可优先验证 Edge kiosk 的 Digital/Interactive signage 模式，再把窗口定位到 Y70；相比编写支持透明和置顶的小窗，这条路线开发量较少，但会接管该屏的可见内容。微软文档提供 kiosk 启动与模式说明，本次未实际启动或验证多屏定位。[Microsoft Edge kiosk 文档](https://learn.microsoft.com/en-us/deployedge/microsoft-edge-configure-kiosk-mode)

如果保留 Nexus 面板并叠加小窗，尚需实机验证：topmost / Z-order、窗口是否抢焦点、触控传递、DPI 和显示器重新枚举、锁屏及休眠恢复、Nexus 页面切换与更新后的共存。不能仅凭普通桌面页面能打开就认定 Y70 overlay 已完成。

如果今后选择 SDK 路线，建议只增加一个按 app 授权的只读本地数据能力，例如宿主读取固定 loopback URL 或本机命名数据通道，限制 scheme、地址、路径、payload 大小、频率和只读方法。widget 本身只使用脱敏快照，不持有 provider credentials。此项需要宿主支持，**当前版本没有找到这种现成 capability**。

## 未验证事项

- 自定义模型 widget 没有构建、侧载或在 Y70 上实际渲染。
- 私有预览 SDK package 的当前下载资格、第三方商店发布政策与审核流程未验证。
- 官方 Add Widget 可以列出用户 app 的结论来自发布源码；本机尚未安装测试 app。
- 独立窗口是当前维护成本较低的设计选择；其窗口行为与触控兼容尚需实施验收。
- 没有为研究安装新版、修改 Nexus、改 bridge、安全策略、调度任务或现有用户数据。
