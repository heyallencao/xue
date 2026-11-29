# Xue — Personal Agent for iPhone

[English](README.md) · [简体中文](README.zh-CN.md)

Xue is an open-source Personal Agent for iPhone. Give it a task in plain language, and it can open apps, read the screen, perform actions, and check what changed. The phone handles observation and execution, and you choose the model service. There is no companion server or Xue account.

Xue is a side project and evolves at its own pace.

## Example workflows

- **Apple Maps.** “Find a coffee shop near South Station and save it.” The workflow is to search in Maps, find a match, ask for approval at the save step, and check for the place in the saved list.
- **Apple Reminders.** “Remind me tomorrow at 9 a.m. to pick up my prescription.” The workflow is to prepare the reminder, confirm its title and time, then check that it appears in the list.

These examples show the intended workflows. The exact steps depend on the app, iOS version, and device setup. See the validation status below for results on physical iPhones.

## What it does

- **An agent you can keep talking to.** Streaming replies, persistent conversations that resume after relaunch, cancellation, and a memory manager for saved preferences. The conversation runtime uses PiSwift’s `AgentSession`.
- **Bring your own model.** Settings-page presets for 7 providers, three protocol shapes (two OpenAI-compatible variants and Anthropic), online `/models` probing, and a composite `protocol|endpoint` binding. Credentials live in the Keychain, never in the settings JSON.
- **On-device automation.** An in-process bridge drives observation (accessibility tree + OCR merge) and input inside real apps on the same phone: open app → observe → act → verify the result, with batched actions (1–8 steps per round trip), a stuck-detection self-healing ladder, and failure playbooks injected from known UI patterns.
- **Review and verification.** With standard permissions, Xue asks for confirmation when it recognizes a consequential action such as a purchase or submission. Irreversible actions require a plan for checking the result. System authentication stays with the user. The optional full-access setting changes the app’s confirmation behavior.

## How it works

```mermaid
flowchart TD
    User["User"] -->|Task and approvals| UI
    subgraph Phone["iPhone"]
        UI["SwiftUI · AppModel"] --> Agent["XueAgent · PiSwift"]
        Agent <-->|Tool calls and results| Core["XueCore · authorize, execute, verify"]
        Core <-->|Observe and act| Bridge["iOS device bridge"]
        Bridge <-->|Screen and input| Target["Target app"]
        Tunnel["XueTunnel · local extension"] -. Device setup .-> Bridge
    end
    Agent <-->|HTTPS request and streamed response| Model["Your model endpoint"]
    Mac["Mac · Xcode and USB tools"] -. Build, sign, and prepare .-> Phone
```

- **Model channel.** The iPhone sends requests directly to your configured HTTPS endpoint. PiSwift runs the conversation and returns proposed tool calls to Xue. Credentials are read from Keychain. Xue filters observations before including them in model requests. Screenshot upload is opt-in, and local OCR can still be used when image upload is off. [Model transport](Sources/XueAgent/PiModelService.swift) · [Observation filtering](Sources/XueCore/ModelService.swift)
- **Device channel.** `DeviceAgentTools` hands actions to `ExecutionCoordinator`, which checks authorization and the current device state before passing input to the bridge. A fresh observation lets the verifier check the result. The device channel requires a prepared iPhone. [Execution coordinator](Sources/XueCore/ExecutionCoordinator.swift) · [Device bridge](iOSApp/XueApp/BridgeDeviceDriver.swift)
- **Development channel.** Xcode and the USB tools on the Mac are for building, signing, and device preparation. `XueTunnel` is an iPhone extension used in the developer setup. Conversations and device actions run from the iPhone during a task. [Tunnel extension](iOSApp/XueTunnel/) · [macOS USB tools](native/bridge-rs/)

## Current status

On physical iPhones, Xue has connected to a live model, resumed a conversation after relaunch, and used the model to open apps, read their screens, and navigate through UI elements. The flow from a natural-language request through opening iOS Settings to checking the result has also passed on a physical device.

The iOS app builds from source with Xcode. App-specific workflows such as the examples above, repeatable multi-step cross-app runs, and background execution are still being validated. Android is currently a project skeleton.

## Repository layout

| Path | What |
|---|---|
| `Sources/XueCore/` | Platform-independent execution types, authorization boundary, structured verification, device driver boundary, serialized coordinator, model-service client, task history |
| `Sources/XueAgent/` | Agent session host around the Pi kernel: credential-bound transport, privacy filters, journal storage, budgets, device tools |
| `iOSApp/` | SwiftUI iPhone app (preparation guide, chat, model-service settings, memory management, history) + XCUITest suite |
| `native/bridge-rs/` | macOS USB developer-service tools using [idevice](https://github.com/jkcoxson/idevice) |
| `Checks/` | Deterministic core/agent checks (61 + agent suites) that run without XCTest |
| `android/` | Kotlin skeleton with behavior samples mapped to the Swift contracts |
| `Tools/` | Third-party notices generator |

## Build and check

The package requires Swift tools 6.2 or later. The build below was verified with Xcode 27.2 and the iOS 27.2 simulator on Apple silicon. The app's deployment target is iOS 18.0.

### Start with the simulator

Build with the versions checked into the Xcode lockfile:

```sh
xcodebuild -project iOSApp/Xue.xcodeproj -scheme xue -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
  CODE_SIGNING_ALLOWED=NO build
```

The command above checks compilation. To run the app, open `iOSApp/Xue.xcodeproj`, select the `xue` scheme and an iPhone simulator, and click Run with simulator code signing enabled. Configure a model service in Settings to try chat. Run XCUITest from the same scheme with signing enabled so the Keychain test fixtures can run. Device-only cases require physical hardware.

### Run on a physical iPhone

In Signing & Capabilities, select your Apple Development team for `xue`, `XueTunnel`, and `XueProgress`. Use a bundle ID you control for the app and give both extensions IDs under that prefix, such as `<app-id>.tunnel` and `<app-id>.progress`. The tunnel target requires the Network Extensions signing capability. Configure signing for `XueUITests` if you want to run device tests.

Start by checking chat. For automation, use the in-app preparation guide and see the [real-device checks](CONTRIBUTING.md#real-device-checks). The full first-time setup has yet to be reproduced on an external developer's device.

### Run the core and Agent checks

These checks do not require XCTest:

```sh
swift run --disable-automatic-resolution xue-core-checks
swift run --disable-automatic-resolution xue-agent-checks
swift build --disable-automatic-resolution -Xswiftc -warnings-as-errors
```

## Privacy model

- Model requests go to the endpoint you configure and may include conversation text and device observations needed for the task.
- Credentials are Keychain-backed; the settings file never contains them.
- Screenshot upload defaults to off; a sensitive-content gate runs on outbound payloads.
- Session journals and task history stay local (50 sessions / 30 days, 50 history records / 30 days), are excluded from backups, and there is no telemetry anywhere in the codebase.

## License and credits

Xue’s code is available under the [MIT license](LICENSE).

- [PiSwift](https://github.com/xibbon/PiSwift) provides the model and agent runtime. Xue pins the dependency to `f8696524`. The [MIT license and copyright notice for that exact revision](https://github.com/xibbon/PiSwift/blob/f8696524cf41ca0a7f42f5b230eafa443daececd/LICENSE) are reproduced in the bundled third-party notices.
- [idevice](https://github.com/jkcoxson/idevice) provides protocol support for the macOS USB tooling. Its MIT notice is included as well.

See the bundled [third-party notices](iOSApp/XueApp/ThirdPartyNotices.txt) for the full notices and the [contribution guide](CONTRIBUTING.md#third-party-notices) for how to verify or regenerate them.
