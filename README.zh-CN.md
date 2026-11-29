# 雪糕（Xue） · iPhone Personal Agent

[English](README.md) · [简体中文](README.zh-CN.md)

雪糕是一个开源的 iPhone Personal Agent。用一句话交代任务，雪糕可以打开 App、看屏幕、操作界面，再回来检查事情办成没有。观察和操作在手机上完成，模型服务由你自己选择。使用雪糕无需额外注册账号或运行配套服务器。

雪糕是我的个人项目，后续会按自己的节奏更新。

## 可以怎么用

**点一份外卖。** 比如说「帮我点一份附近的鸡肉饭，预算 35 元，送到家」。这条流程可以拆成在外卖 App 里找店、选餐、加入购物车，再核对规格、配送地址和应付金额。到下单或支付时，按默认授权设置交由你确认。遇到系统支付认证，由你在系统界面完成。最后再检查是否出现订单结果。

**把一个地点存起来。** 比如打开地图搜索一个地点，核对地址，按需确认后收藏，再到收藏列表里检查结果。

这些是雪糕希望支持的任务流程。具体表现取决于 App 界面、iOS 版本和设备准备情况，已跑通的真机范围见下文。

## 能做什么

- **可以接着用的对话。** 流式回复、重启后继续聊、随时停止当前任务，也可以管理保存的偏好。会话运行时使用 PiSwift 的 `AgentSession`。
- **自带模型服务。** 设置页内置 7 家预设、三种协议形态（两种 OpenAI 兼容变体＋Anthropic）、`/models` 在线探测、「协议|endpoint」复合绑定。凭据存钥匙串，配置文件不含密钥。
- **设备内自动化。** 进程内桥接在同机真机 App 内做观察（无障碍树＋OCR 合并）与输入：打开 App→观察→执行→核验结果，支持批量动作（单往返 1–8 步）、卡死检测自愈阶梯、失败 playbook 注入。
- **关键步骤由用户把关。** 默认授权模式会在识别到付款、对外提交等操作时请求用户确认。不可逆动作还需要明确的结果验证计划，系统身份验证由用户完成。可选的「完全访问」会改变应用内的确认行为。

## 技术实现

```mermaid
flowchart TD
    User["用户"] -->|任务和确认| UI
    subgraph Phone["iPhone"]
        UI["SwiftUI · AppModel"] --> Agent["XueAgent · PiSwift"]
        Agent <-->|工具调用与结果| Core["XueCore · 授权、执行、验证"]
        Core <-->|观察与操作| Bridge["iOS 设备桥接"]
        Bridge <-->|读屏与输入| Target["目标 App"]
        Tunnel["XueTunnel · 本机扩展"] -. 设备准备 .-> Bridge
    end
    Agent <-->|HTTPS 请求与流式回复| Model["你配置的模型端点"]
    Mac["Mac · Xcode 与 USB 工具"] -. 构建、签名与真机准备 .-> Phone
```

- **模型通道。** iPhone 直接向你配置的 HTTPS 端点发请求。PiSwift 驱动对话，把模型提出的工具调用交给雪糕。凭据从钥匙串读取，设备观察经过过滤后才进入请求。截图默认不上传，关闭图片上传时也可以在本机进行 OCR。 [模型传输](Sources/XueAgent/PiModelService.swift) · [观察内容过滤](Sources/XueCore/ModelService.swift)
- **设备通道。** `DeviceAgentTools` 把动作交给 `ExecutionCoordinator`。执行层检查授权和设备当前状态，再通过 iOS 桥接操作目标 App，之后用一次新的观察核验结果。这条通道需要在已完成准备的 iPhone 上运行。 [执行协调器](Sources/XueCore/ExecutionCoordinator.swift) · [iOS 设备桥接](iOSApp/XueApp/BridgeDeviceDriver.swift)
- **开发通道。** Mac 上的 Xcode 和 USB 工具用于构建、签名和准备真机。`XueTunnel` 是开发配置中的 iPhone 本机扩展。任务运行时，模型请求和设备操作都由 iPhone 发起。 [隧道扩展](iOSApp/XueTunnel/) · [macOS USB 工具](native/bridge-rs/)

## 目前做到哪一步

雪糕已在 iPhone 真机上接通真实模型，验证了重启后续聊，也跑通了模型驱动的 App 启动、读屏和界面导航。用一句话打开系统设置并核验结果，已经在真机上完成了整条链路。

iOS 版可以用 Xcode 从源码构建。外卖和支付等具体场景、可重复的跨 App 多步任务以及后台执行仍待验证。Android 目前是工程骨架。

## 仓库结构

| 路径 | 内容 |
|---|---|
| `Sources/XueCore/` | 平台无关执行类型、授权边界、结构化验证、设备驱动边界、串行协调器、模型服务客户端、任务历史 |
| `Sources/XueAgent/` | Pi 内核外的会话宿主：凭据传输、隐私过滤、日志存储、预算、设备工具 |
| `iOSApp/` | SwiftUI iPhone 应用（准备引导、对话、模型设置、记忆管理、历史）＋ XCUITest 套件 |
| `native/bridge-rs/` | 基于 [idevice](https://github.com/jkcoxson/idevice) 的 macOS USB 开发工具 |
| `Checks/` | 不依赖 XCTest 的确定性核心／Agent 检查（61 项＋Agent 套件） |
| `android/` | 与 Swift 契约对齐的 Kotlin 骨架 |
| `Tools/` | 第三方声明生成器 |

## 构建与检查

Swift 工具版本要求 6.2 或以上。下列构建已在 Apple 芯片的 Mac 上使用 Xcode 27.2 和 iOS 27.2 模拟器验证。工程 deployment target 为 iOS 18.0。

### 先用模拟器

按仓库的 Xcode 锁文件构建：

```sh
xcodebuild -project iOSApp/Xue.xcodeproj -scheme xue -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
  CODE_SIGNING_ALLOWED=NO build
```

上面的命令用于检查编译。要启动应用，打开 `iOSApp/Xue.xcodeproj`，选择 `xue` scheme 和一个 iPhone 模拟器，保留模拟器签名并点击 Run。在应用设置中配置模型服务即可体验对话。使用同一个 scheme 运行 XCUITest 时也要保留签名，测试需要访问钥匙串。真机专用用例需要实体设备。

### 在真机运行

在 Signing & Capabilities 中为 `xue`、`XueTunnel` 和 `XueProgress` 选择自己的 Apple Development Team。主应用使用你有权限的 Bundle ID，两个扩展沿用主应用 ID 作为前缀，例如 `<app-id>.tunnel` 和 `<app-id>.progress`。隧道扩展需要 Network Extensions 签名能力。若要在真机运行 UI 测试，也需配置 `XueUITests` 的签名。

先验证对话。测试自动化时，按应用内准备引导检查前置条件，并参考[真机验证说明](CONTRIBUTING.zh-CN.md#真机验证)。目前尚无外部开发者从零完成全套真机配置的记录。

### 运行核心和 Agent 检查

这些检查无需 XCTest：

```sh
swift run --disable-automatic-resolution xue-core-checks
swift run --disable-automatic-resolution xue-agent-checks
swift build --disable-automatic-resolution -Xswiftc -warnings-as-errors
```

## 隐私模型

- 模型请求发往你配置的端点，可能包含任务所需的对话文本和设备观察结果。
- 凭据由钥匙串保管，设置文件不含密钥。
- 截图上传默认关闭；外发载荷有敏感内容门。
- 会话日志与任务历史仅存本机（50 会话／30 天、50 条历史／30 天），排除备份；代码中没有任何遥测。

## 许可证和致谢

雪糕的项目代码采用 [MIT 许可证](LICENSE)。

- [PiSwift](https://github.com/xibbon/PiSwift) 提供模型和 Agent 运行时。雪糕将依赖固定在 `f8696524`。该版本的 [MIT 许可证原文和版权声明](https://github.com/xibbon/PiSwift/blob/f8696524cf41ca0a7f42f5b230eafa443daececd/LICENSE) 已原样收录在随包声明中。
- [idevice](https://github.com/jkcoxson/idevice) 为 macOS USB 工具提供协议支持，其 MIT 声明也已随附。

完整文本见[第三方声明](iOSApp/XueApp/ThirdPartyNotices.txt)。核验和重新生成方式见[贡献指南](CONTRIBUTING.zh-CN.md#第三方声明)。
