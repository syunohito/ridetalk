# RideTalk

RideTalk is a serverless group intercom for motorcycle riders. iPhone and Android devices can join the **same call group** without cellular data or internet access. Normal use is four riders; the enforced PoC limit is six.

## Implemented

- iOS 26 app for iPhone 13–16 (`RideTalk.xcodeproj`)
- Android 16 / API 36 app (`android/`)
- mixed iPhone + Android groups over one Android local-only hotspot
- shared UDP/JSON wire protocol and Bonjour/NSD host discovery
- 16 kHz mono, 20 ms Opus at 24 kbit/s
- Opus DTX, in-band FEC, packet-loss concealment, and noise gate
- full-duplex voice, master volume, per-rider volume, and individual mute
- locally saved group name and six-digit join code
- iOS-compatible group QR plus an Android Wi-Fi connection QR
- background voice service/audio mode
- GitHub Actions artifacts: installable Android debug APK and SideStore/AltStore IPA

No cloud service, account, backend, or mobile-data fallback is used.

## Mixed-device connection

The current cross-platform PoC uses a star topology:

```text
                 iPhone
                    │
Android client ─ Android host ─ iPhone
                    │
              Android client
```

The Android host creates a local-only Wi-Fi network and relays traffic between at most five other phones. This removes the Apple Wi-Fi Aware entitlement dependency and gives both platforms one compatible transport. It also means every mixed call currently requires one Android phone to remain in the group as host.

1. Use the same group name and six-digit code on every phone.
2. On one Android phone, tap **このAndroidを親機にする**.
3. Join its displayed Wi-Fi from all other phones. iPhone can scan the displayed Wi-Fi QR with Camera.
4. Start the call on the remaining Android phones.
5. On iPhone, open **Android親機へ接続**, normally leave the host IP blank, and start the call. If automatic discovery fails, enter the IP displayed by the Android host.

Pair Bluetooth helmet headsets in each phone's system settings first. Configure and test everything while stationary; do not operate the app while riding.

## Build artifacts from GitHub Actions

### Android

Push a change under `android/`, then open **Actions → Build Android APK**. Download the `RideTalk-Android-debug-<run number>` artifact and install `app-debug.apk`. Android may ask you to permit installation from the browser or file manager.

The APK is debug-signed by the GitHub runner. A later run can use a different key, so uninstall an older GitHub build first if Android reports a signature conflict.

### iPhone

Open **Actions → Build unsigned IPA**, download `RideTalk-unsigned-ipa-<run number>`, extract it once, and install the contained IPA with SideStore or AltStore. The workflow creates an ad-hoc signature so SideStore can inspect and replace the signature; Apple Developer Program membership is not required for this route.

## Local Android build

Install JDK 17, Android SDK/API 36, NDK `27.2.12479018`, and CMake `3.22.1`. Clone Opus 1.5.2, then use the checked-in Gradle Wrapper:

```powershell
git clone --depth 1 --branch v1.5.2 https://github.com/xiph/opus.git android/app/src/main/cpp/third_party/opus
cd android
.\gradlew.bat :app:assembleDebug
```

The APK is generated under `android/app/build/outputs/apk/debug/`.

## Important limitations

- The six-device cap protects bandwidth, CPU use, audio mixing, and stability; it can be reassessed only after real six-device tests.
- The Android host is a single point of failure. If it leaves or its hotspot stops, the call ends until everyone reconnects.
- Wi-Fi range is still limited by bends, slopes, trees, vehicles, bodies, and phone placement.
- There is no fixed jitter buffer in this latency-first build. FEC/PLC handles short loss; a 20 ms adaptive buffer should be added only if road tests show repeated audio breakup.
- QR-derived application-level audio encryption and Android group-QR scanning are not implemented yet. The local Wi-Fi link itself is protected by the hotspot password.
- Both applications still require stationary multi-device and closed-course validation before road use.

See [APP_PLAN.md](APP_PLAN.md) for the current validation plan and [android/README.md](android/README.md) for Android details.
