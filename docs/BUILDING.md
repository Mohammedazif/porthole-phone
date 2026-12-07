# Build from Source

## Build with GitHub Actions

The **iPhone app** workflow builds the app and its three extensions with Xcode 26.5 on macOS 26. Each run produces an unsigned `.ipa` in the run's Artifacts. Pushing a `v` tag, such as `v0.2.0`, attaches the `.ipa` to that release.

## Build on a Mac

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen).
2. Run `xcodegen generate` and open `PortholePull.xcodeproj`.
3. In Signing & Capabilities, select the same team for all four targets: the app, Broadcast, Share, and Widgets.

The app identifier is `local.porthole.pull`. The extensions add `.broadcast`, `.share`, and `.widgets`.

## App Groups

Register two App Groups for your team:

| Setting | Targets |
|---|---|
| `PORTHOLE_APP_GROUP` | App, Broadcast, and Share |
| `PORTHOLE_WIDGET_APP_GROUP` | App and Widgets |

Include both groups in each provisioning profile, and use a signing method that keeps the extensions and their entitlements. A development install may need Developer Mode on the iPhone. [Configuring App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups)

## File-Offer Alerts

To let the PC alert the iPhone about waiting files:

1. Enable Push Notifications for the app's App ID.
2. For the **PortholePull** target only, set `CODE_SIGN_ENTITLEMENTS` to `PortholePull/Porthole-APNs.entitlements`.
3. Set `PORTHOLE_APNS_ENVIRONMENT` to `development` or `production`, matching the profile.

The PC needs the same bundle ID and environment. See [Advanced settings](https://github.com/Mohammedazif/porthole/blob/main/docs/ADVANCED.md#file-offer-alerts) for the PC.

## Tests

Run `bash scripts/test-settings.sh` with Swift installed.

## Protocol

The [companion protocol](SECURE-COMPANION.md) describes pairing and the encrypted connection to the PC.
