# Contributing to Xue

[English](CONTRIBUTING.md) · [简体中文](CONTRIBUTING.zh-CN.md)

## Ground rules

- Preserve the task authorization, irreversible-action verification, and sensitive-content filtering boundaries.
- Keep model traffic on the user-configured service and leave telemetry disabled.
- For device behavior, report the device and OS version, the task goal, and how the result was verified. Label simulator results separately.

## Before opening a PR

```sh
swift run --disable-automatic-resolution xue-core-checks
swift run --disable-automatic-resolution xue-agent-checks
swift build --disable-automatic-resolution -Xswiftc -warnings-as-errors
```

Include the results in your PR. Run the relevant XCUITest cases for UI changes and use `cargo check --locked --manifest-path native/bridge-rs/Cargo.toml` for Rust changes. In one verification run, the Agent case for starting a new turn after cancelling a system authorization wait failed. The full suite passed on an isolated rerun. If you see this failure, retain both outputs.

## Real-device checks

1. Start with a development iPhone and follow the [signing instructions](README.md#run-on-a-physical-iphone). Save your model credential in the app's Settings and run the connection check. Verify that a chat can resume after relaunch.
2. Complete the in-app preparation checks. Ask Xue to open Settings, respond to any system authorization prompt, and record the observed result and the app's verification status.
3. To pick up the outstanding Safari regression, enable `XUE_REAL_DEVICE_TESTS=1` in the test runner's local environment and select `XueUITests/testComplexDeviceTaskSafariSearchPaginate` on physical hardware. A pass requires `completed` and `achieved` from the same run, plus a reply with the requested page, result number, and URL. The earlier pass was withdrawn because the test accepted an assistant message without execution evidence. A skipped test still needs a real run.

The Safari test enables the app's full-access setting. Use a dedicated development device and restore the original setting afterward. The standard task suite also creates or changes data in other apps, including alarms, bookmarks, photo albums, and drafts. Run it with test data. Its `STDTASK-RESULT:` records are the basis for reporting what passed.

Other areas to pick up include incomplete Safari screen reading, CJK keyboard input, and the Android skeleton.

## Third-party notices

From the repository root, run `swift package resolve --disable-automatic-resolution` to obtain the locked checkouts, then verify the bundled file:

```sh
python3 -I Tools/generate-third-party-notices.py \
  .build/checkouts Package.resolved iOSApp/XueApp/ThirdPartyNotices.txt --check
```

To regenerate after a dependency change, omit `--check` and write to a new file. Review the diff before replacing the bundled file. The script collects SwiftPM notices from the resolved checkouts and appends the maintained [Rust notice source](Tools/rust-third-party-notices.txt). Review that source against `native/bridge-rs/Cargo.lock` when Rust dependencies change.

## Artwork

The app icon is drawn from geometric shapes by [the icon generator](Tools/generate-app-icon.swift). Run `swift Tools/generate-app-icon.swift` from the repository root to regenerate the bundled PNG. The in-app mascot is drawn in [SwiftUI](iOSApp/XueApp/XueMascotView.swift).

## Reporting issues

Include the Xcode and iOS versions, simulator or physical device model, the failing command or test, and relevant output. For automation issues, describe which preparation checks passed. Remove credentials, pairing records, and personal screen content from anything you share.
