<img src="assets/brand/remote-audio-master.png" width="74" align="left" alt="Remote Audio microphone">

# Remote Audio

**Your Mac stays home. Your AI goes with you.**

[简体中文](README.zh-CN.md) · [Install and pair](docs/SETUP.md) · [Changelog](CHANGELOG.md) · [Security](SECURITY.md)

Remote Audio is a voice connection to the Personal Agent on your Mac. Tap once on a paired iPad to use its microphone and hear the Mac’s system audio, including replies, other apps and alerts. When you stop the call or the connection times out, the Mac automatically restores its previous microphone and local playback.

Use UU or another remote desktop for the screen and controls. Leave its audio and microphone forwarding off. Remote Audio works on its own over a private network, including over 5G.

> **Important: turn off computer audio and microphone forwarding in UU or any other remote desktop app when using Remote Audio.** Running both audio paths at once may cause echo or duplicate playback. Use UU for the screen and controls only; let Remote Audio handle two-way audio independently.

**v0.6.0 (build 17) · Source release.** Download the source from Releases, then [build, sign and pair both apps](docs/SETUP.md).

<table>
  <tr>
    <td valign="top" width="52%">
      <img src="docs/media/mac-ready.png" alt="The Mac ready for a call" width="320"><br>
      <img src="docs/media/mac-call.png" alt="Call in progress on the Mac with Stop Call available" width="320">
    </td>
    <td valign="top">
      <img src="docs/media/ipad-call.png" alt="iPad with the Stop button and two-way audio enabled" width="310">
    </td>
  </tr>
</table>

[Watch the silent call demo](docs/media/call.mp4) · [See the landscape layout](docs/media/ipad-landscape.png)

The images show the actual build 17 SwiftUI interface. The app rendered the Mac windows. The iPad screenshots and silent demo come from an isolated Simulator run with synthetic signals and a masked test address. See [device results](docs/VALIDATION.md) for the separate hardware tests.

## Set up once, then tap on the iPad

1. Put both devices on the same private Tailscale network. Install BlackHole 2ch separately on the Mac. Follow [the setup guide](docs/SETUP.md) to build, sign and pair the apps.
2. On the Mac, choose **开始通话** (Start Call). Review the system-wide audio warning before choosing **允许并待命** (Allow and Stand By). Once the app shows **已就绪** (Ready), the window can close and the menu bar app can stay open.
3. Leave **双向通话** (Two-way Call) on. Tap the round microphone on the iPad and speak. Once the authenticated audio path is ready, apps following the default microphone hear the iPad. The Mac mutes ordinary local playback while streaming it to the tablet.
4. Tap the round square-icon button on the iPad or **停止通话** (Stop Call) on the Mac. A stop or confirmed disconnection releases playback and restores the previous microphone. A manual input choice takes precedence.

**Review what the tablet will hear.** The system mix can include private notifications, browser tabs and other calls. Use devices you control and get permission from anyone whose audio could be shared. Standby does not capture the system mix. The pairing QR contains a secret. Keep it private.

## Requirements and limits

- System audio needs macOS 14.2 or newer, iOS or iPadOS 17 or newer, a private network and BlackHole 2ch. Keep the Mac awake and connected. The iPad's built-in speaker and microphone work together. Headphones are optional. The iOS target also builds for iPhone.
- Two 5G calls on an already paired Mac and iPad mini 6 passed after an in-place upgrade. Stop and forced exit both restored local audio. First-time setup on a different pair of devices and calls on iPhone still need end-to-end hardware testing.
- Remote Audio transports audio over DTLS 1.2 with a pairing key. It stores no voice recordings. Your assistant and other receiving apps have their own privacy policies.
- An app pinned to a physical microphone, a missing device or an ambiguous route can prevent a safe handoff. Protected media, silenced notifications and hardware-generated sounds may be unavailable. See [compatibility and troubleshooting](docs/SETUP.md#compatibility-and-troubleshooting).
- The app UI is primarily Simplified Chinese. This release includes no Mac installer, iOS package, TestFlight invitation or store build. See [testing](docs/VALIDATION.md) and [contributing](CONTRIBUTING.md).

## Origin and licenses

Built on [wherexml/remote-microphone](https://github.com/wherexml/remote-microphone), which provides one-way audio from a phone’s microphone to a Mac. Remote Audio reuses its private transport, codec and pairing design for a two-way system audio bridge. Changes include Mac system playback, two-way audio and echo control, per-device authorization, automatic input handoff and recovery, interruption handling, upgrade safeguards and a new interface.

The code retains the upstream [MIT license and copyright](LICENSE). BlackHole is a separate dependency. Its source is GPL-3.0 and its official binaries and installers have separate rights notices. See [third-party notices](third-party/README.md). No driver is bundled.
