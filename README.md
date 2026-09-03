# RideTalk

RideTalk is an offline-first iPhone group intercom proof of concept for two to four motorcycle riders in normal use, expandable to a hard limit of six. It uses Wi-Fi Aware for direct device-to-device transport and Bluetooth HFP for each rider's helmet headset. Cellular data, an access point, and a backend server are not required.

## Current milestone

This repository contains the first physical-device PoC:

- SwiftUI app and Xcode project
- Wi-Fi Aware pairing controls using DeviceDiscoveryUI
- simultaneous publish and browse roles
- UDP transport using Network.framework's structured-concurrency APIs
- direct peer discovery and automatic reconnect behavior
- duplicate-safe mesh envelopes supporting up to four relay devices (five radio links)
- 16 kHz mono, 20 ms Opus VOIP capture and remote playback at 24 kbit/s
- Opus DTX, in-band FEC, packet-loss concealment, and a hysteresis noise gate
- minimum-latency playback with no always-on jitter buffer; recovery runs only after loss
- Bluetooth HFP audio-session configuration
- background audio capability
- live Wi-Fi Aware signal-strength and transmit-latency readings
- safe mute on headset disconnect and audio-interruption recovery
- rider, mute, connection, and local diagnostic UI
- locally saved groups with six-digit join codes
- offline group invitations with generated and camera-scanned QR codes
- group filtering so paired devices from another RideTalk group are ignored
- persistent master volume and per-rider volume, plus per-session individual mute
- unit tests for Opus round-trip, noise gating, mesh forwarding, hop limits, and duplicate suppression
- TestFlight app icon, privacy manifest, beta metadata, checklist, and upload script

The wire protocol is version 3. Every device in a group must run the same build. The app uses `opus-binary-xcframework` 0.3.0 (libopus 1.5.2) and its required `ogg-binary-xcframework` 0.1.3 dependency; Xcode resolves both packages when the project is first opened.

## Requirements

- macOS with Xcode 26 or newer
- iOS 26 or newer on every test iPhone
- iPhone 13, 14, 15, or 16 devices; Wi-Fi Aware itself supports iPhone 12 and newer
- an Apple Developer team for device signing
- at least two physical iPhones; four for the normal group test and six for the connection-limit test; Wi-Fi Aware isn't available in Simulator
- Wi-Fi enabled on every iPhone; no Wi-Fi network or mobile data is needed

## Run on devices

1. Open `RideTalk.xcodeproj` in Xcode.
2. Select the RideTalk target, then choose your development team under Signing & Capabilities.
3. Replace `com.example.RideTalk` with a bundle identifier owned by that team if Xcode requests it.
4. Confirm the Wi-Fi Aware capability contains both Publish and Subscribe.
5. Let Xcode resolve the Opus Swift package, then build and install the same app on each physical iPhone.
6. On the first device, create a group. Let the others scan its QR code or enter its six-digit code.
7. Pair two devices at a time:
   - On one iPhone, open **端末をペアリング** and choose **受信待機を開く**.
   - On the other, choose **端末を検索**, select the first iPhone, and approve the system prompts on both.
   - For a four-device full mesh, repeat for the six device pairs.
   - For a six-device full mesh, configure all 15 pairs. Pairing neighboring riders is enough for a first relay test, but a full mesh is more resilient.
8. Pair each helmet headset with its own iPhone in iOS Settings.
9. Turn off cellular data, keep Wi-Fi and Bluetooth enabled, select the same RideTalk group, and tap **オフライン通話を開始** on every iPhone.

## First test sequence

Do not begin with public-road testing.

1. Two devices on a desk, one meter apart, with wired or Bluetooth headsets.
2. Two devices at 10, 30, and 50 meters in an open area.
3. Four stationary devices in an A-B-C-D line; verify A-to-D audio through the two relay devices.
4. Six stationary devices in an A-B-C-D-E-F line; verify A-to-F audio through the four relay devices.
5. Confirm that a seventh device cannot join.
6. Lock every screen and run for 30 minutes.
7. Repeat at low speed on a closed course with a separate safety observer.

## TestFlight

The project includes the distribution files needed to create a TestFlight build. On a Mac, follow [TestFlight/TESTFLIGHT_CHECKLIST.md](TestFlight/TESTFLIGHT_CHECKLIST.md). You must supply an Apple Developer Team ID and a unique Bundle ID owned by that team; credentials and the App Store Connect app record cannot be created from this Windows workspace.

Use the in-app diagnostics screen to capture event timing. Record distance, phone placement, speed, obstacles, battery percentage, and device temperature separately for this PoC.

## Unsigned IPA with GitHub Actions

The shared `RideTalk` scheme can be built on GitHub's `macos-26` runner without an Apple signing identity. The workflow at `.github/workflows/build-unsigned-ipa.yml` runs on every push and can also be started from the Actions tab with **Run workflow**.

1. Push this complete directory to a GitHub repository.
2. Open **Actions → Build unsigned IPA** and wait for the `RideTalk Release for iPhone` job.
3. Download the `RideTalk-unsigned-ipa-<run number>` artifact from the completed run.
4. Extract the downloaded artifact ZIP once. The contained `RideTalk-unsigned-<run number>.ipa` is the file to give AltStore or SideStore for signing and installation.

The workflow only compiles and packages the app; the resulting IPA is deliberately unsigned. AltStore or SideStore must create a valid signature and provisioning profile at installation time. Whether the free provisioning profile grants the Wi-Fi Aware entitlement is controlled by Apple. An installation can therefore succeed while Wi-Fi Aware remains unavailable. This workflow does not provide TestFlight distribution.

## Important limitations

- This is a TestFlight-ready PoC project, not a public App Store release candidate.
- Opus is configured for 24 kbit/s speech. DTX suppresses packets after the noise gate closes, while FEC and PLC repair short losses.
- There is deliberately no fixed jitter buffer in this low-latency build. Irregular delivery may cause clicks; add only a small adaptive buffer if device tests show that loss recovery alone is insufficient.
- Six remains the recommended and enforced PoC limit. iOS reports each device's hardware connection capacity at runtime, but Apple doesn't publish one fixed count for every model; larger groups also increase full-mesh pairing count, duplicated traffic, audio mixing, power use, and relay load.
- Wi-Fi Aware encrypts each radio link, but the additional QR-derived group encryption in the plan is not implemented yet.
- The link readings need calibration on real iPhone 13-16 hardware before they can drive distance warnings.
- A physical split where no iPhone can reach a member on the other side cannot be solved in software.
- The project is generated for iOS 26 APIs and must be compiled and validated on a Mac with the matching SDK.

## Project layout

```text
RideTalk/
  App/          Application state and entry point
  Audio/        AVAudioSession, Opus bridge, noise gate, capture, and playback
  Core/         Wire models and mesh-routing algorithm
  Networking/   Wi-Fi Aware services and UDP transport
  Resources/    Info.plist, entitlements, privacy manifest, and app icon
  UI/           Pairing, home, ride, and diagnostics screens
RideTalkTests/  Mesh-routing unit tests
TestFlight/     Beta metadata, review notes, and export settings
scripts/        macOS archive and upload helper
```

The complete product and road-test plan is in [APP_PLAN.md](APP_PLAN.md).
