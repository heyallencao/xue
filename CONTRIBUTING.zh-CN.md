# 参与雪糕开发

[English](CONTRIBUTING.md) · [简体中文](CONTRIBUTING.zh-CN.md)

## 开发约定

- 保留任务授权、不可逆操作验证和敏感内容过滤。
- 模型请求发往用户配置的服务，保持遥测关闭。
- 提交设备验证结果时，记录机型、系统版本、任务目标和验证方式。模拟器结果单独标注。

## 提交 PR 前

```sh
swift run --disable-automatic-resolution xue-core-checks
swift run --disable-automatic-resolution xue-agent-checks
swift build --disable-automatic-resolution -Xswiftc -warnings-as-errors
```

在 PR 里附上检查结果。界面改动请运行相关 XCUITest，Rust 改动请运行 `cargo check --locked --manifest-path native/bridge-rs/Cargo.toml`。Agent 的「取消系统授权等待后发起下一轮」用例曾在一次运行中失败，随后单独复跑全套通过。若遇到同一失败，请保留两次输出。

## 真机验证

1. 用开发机按[签名步骤](README.zh-CN.md#在真机运行)构建安装。在应用的模型服务设置里保存凭据，测试连接，再验证重启后能否继续对话。
2. 完成应用内的准备检查。让雪糕打开系统设置，遇到系统授权提示时由你确认，记录实际看到的界面和雪糕给出的验证状态。
3. 复验 Safari 多步任务时，在本地测试运行环境设置 `XUE_REAL_DEVICE_TESTS=1`，在真机选跑 `XueUITests/testComplexDeviceTaskSafariSearchPaginate`。同一轮运行需要同时得到 `completed` 和 `achieved`，回复也要包含要求的页码、条目序号和网址。早期通过结果已撤回，因为当时的断言只接受了助手回复，执行结果没有得到核实。跳过的用例仍需补跑真机。

Safari 用例会打开应用的「完全访问」。请使用专用测试设备，结束后恢复原设置。标准任务集还会修改其他 App 的数据，例如闹钟、书签、相簿和草稿。请使用测试数据，并依据 `STDTASK-RESULT:` 记录报告结果。

## 第三方声明

在仓库根目录运行 `swift package resolve --disable-automatic-resolution`，取得锁定版本的依赖，然后核验随包声明：

```sh
python3 -I Tools/generate-third-party-notices.py \
  .build/checkouts Package.resolved iOSApp/XueApp/ThirdPartyNotices.txt --check
```

更新依赖后，去掉 `--check` 并输出到新文件，检查差异后再替换随包声明。脚本会收集 SwiftPM 依赖的声明，并附加单独维护的 [Rust 声明](Tools/rust-third-party-notices.txt)。Rust 依赖变化时，请对照 `native/bridge-rs/Cargo.lock` 核对。

## 图标和应用内插画

App 图标由[生成脚本](Tools/generate-app-icon.swift)绘制。在仓库根目录运行 `swift Tools/generate-app-icon.swift` 可重新生成 PNG。应用内吉祥物由 [SwiftUI](iOSApp/XueApp/XueMascotView.swift) 绘制。

## 提报问题

请注明 Xcode 和 iOS 版本、模拟器或真机型号、失败的命令或用例，以及相关输出。自动化问题请说明通过了哪些准备检查。分享前移除凭据、配对资料和私人屏幕内容。
