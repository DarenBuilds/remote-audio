# Use your own Mac and iPad

[Home](../README.md) · [简体中文](SETUP.zh-CN.md) · [Validation](VALIDATION.md)

This is a source release. Download and extract the ZIP or tar.gz for **v0.6.0**. First-time installation and pairing on a new device pair still need end-to-end hardware testing. The [device results](VALIDATION.md) cover upgrades on previously paired devices.

Keep both devices near you for the first setup and end other calls. Save both prior signed apps and note the original Mac input before upgrading. Keep the development team and bundle identifiers stable. A new namespace creates an independent installation that needs its own pairing.

## 1. Prepare the network and audio driver

- Use macOS 14.2 or newer for full system playback and iPadOS or iOS 17 or newer on the mobile device. Building requires full Xcode, a matching iOS SDK, Python 3, Ruby and the `xcodeproj` gem. Install it with `gem install --user-install xcodeproj -v 1.27.0` if needed. XcodeGen can generate the main project. Simulator fixtures use the Ruby generator.
- Obtain the **2ch** driver separately from [BlackHole](https://github.com/ExistentialAudio/BlackHole). Check that it appears in Audio MIDI Setup. Leave your normal input and output selected and keep microphone monitoring off.
- Install [Tailscale](https://tailscale.com/kb/1017/install) on both devices. Allow the tablet to reach the Mac over private UDP 48140 in your tailnet policy. The listener binds only to the active Mac tunnel's Tailscale IPv4 address. No public port forwarding is required. Do not post device addresses or pairing data.

## 2. Build and sign

From the extracted source root, build the unsigned targets and create an ignored configuration file. Unsigned products check compilation and resources only.

```sh
zsh scripts/build-local.sh --unsigned
cp -n project.local.example.yml project.local.yml
```

In `project.local.yml` choose a lower-case reverse DNS `BUNDLE_PREFIX` you control and enter your ten-character `DEVELOPMENT_TEAM` identifier from Xcode. Keep this file private. The next command prepares a separate copy with your own namespace and leaves the original source intact.

```sh
personal="$(python3 scripts/prepare-personal.py)" && cd "$personal"
zsh scripts/build-local.sh --unsigned
open RemoteAudio.xcodeproj
```

1. Add your Apple Account in Xcode. Under Signing & Capabilities for `RemoteMicMac` and `RemoteMicPhone` enable automatic signing and select the same team. The bundle identifiers should end in `.mac` and `.phone`. Both display as Remote Audio.
2. Run `RemoteMicMac` on My Mac. For a private development ZIP, run the two commands below in the same copy. The archive appears under `build/RemoteAudio17/Local-…`. Extract the app into your personal Applications folder. Run only one Mac copy.
3. Connect and unlock your iPad. Verify the computer before trusting it and enable Developer Mode if prompted. Run `RemoteMicPhone` with that device selected. Upgrade in place under the same identity to preserve local settings and pairing data.

```sh
zsh scripts/build-duplex.sh mac
zsh scripts/package-mac.sh
```

## 3. Pair and authorize

1. On Mac, click the QR button and select the corresponding tablet or phone slot. For a fresh installation, confirm the Mac's Tailscale address and choose **另建独立配对…** then **保留原记录并新建**. Existing users should try **恢复配对** first and handle Keychain prompts personally. Pause standby before changing slots.
2. Tap the tablet's QR icon and **扫描二维码**. Scan only the code from your Mac. Camera access is for scanning. A complete private pairing link also works. An address alone is insufficient. Check the Mac name and address before accepting **继续使用** (Keep Using) on a restored device.
3. Choose **开始通话** on Mac. Allow standby only if this paired device may hear all applications and notifications during a call. When **已就绪** appears, keep **双向通话** enabled and tap the large microphone button on the tablet. Speak. Review network and microphone prompts and the Mac system audio recording prompt. You may decline without resetting Keychain.
4. Once **通话中** appears, speak out of microphone range of the Mac and listen for a spoken reply and a system alert on the iPad. Tap the white button containing a square to stop. When the microphone icon returns, check local input and playback on the Mac.
5. Open **通话设置与诊断…** from the Mac menu bar to pause standby, revoke system audio access or expand diagnostics. Version information appears at the bottom of Mac settings and under **关于** in mobile pairing. Tablet and phone slots are independent and only one is active at a time. Turning off **双向通话** changes the action to **开始传声**, which sends the microphone only.

## Compatibility and troubleshooting

| Symptom | First checks |
| --- | --- |
| Cannot connect | Keep the Mac awake. Check both Tailscale clients and tailnet policy. Confirm an address change in the Mac pairing panel. |
| Call could not start or there is no reply | Set the receiving app to use the default microphone. Check BlackHole 2ch, system audio recording permission and two-way mode. Permission names vary by OS. |
| Echo | Disable UU computer sound and mic forwarding. Turn off other monitor paths. Speaker use relies on supported device voice processing. |
| Another app takes audio | iOS may allow recovery. Explicit stops and prolonged interruptions require a new user action. Check the route after unplugging headphones. |
| Local mic unavailable after stop | Wait for disconnect confirmation and reconnect the original device. If **恢复本机** appears, select it only if the built-in mic is appropriate. A new manual input choice is respected. |

The Mac deployment target is 14.0. System-wide playback depends on Core Audio process taps available from 14.2. Hardware and permissions affect support. A global tap mutes ordinary local playback during capture without raising system volume. Protected media, direct hardware sounds and muted alerts may be unavailable. Latency varies with the network, background restrictions and apps that pin devices.

## Distribution limits

- [Personal Team](https://developer.apple.com/help/account/basics/about-your-developer-account/) profiles expire seven days after issuance. Rebuild and reinstall when they expire. Development IPAs are restricted by their profile and registered devices.
- Public Mac distribution needs a suitable Developer ID signature, [notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) and clean-machine checks. This release has no notarized Mac installer. Leave Gatekeeper enabled and keep signing assets private.
- To run an iOS beta, enroll in the Apple Developer Program. Prepare an app identifier, App Store Connect record, privacy information, testing notes and [export compliance assessment](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/). Review the encryption declaration for your own build. Only with explicit release approval should you archive, validate and upload through Xcode, then assign groups in App Store Connect. The first external build requires Beta App Review. Builds can be tested for up to 90 days. See [TestFlight overview](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/). This release has no public TestFlight build.
