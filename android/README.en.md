# CarWithin for Android

**English** · [简体中文](README.md) · [CarWithin project home](../README.en.md) · [Android screenshots](../README.en.md#android-screenshots)

CarWithin receives the system CarLife interface on the same Android phone and provides local preview, touch input, and Wi-Fi Direct projection to compatible dashboards.

The map overview shows travel times, the first route as suggested, and the fastest and shortest options when distinct. The chosen route is green with a blue outline and white arrows. Alternatives are light blue with a blue outline. Navigation hides the traveled section while on route. Speed is visible by default. Turn off “Show speed” to move the turn card to the speed badge’s position. Use − and + below the preview to zoom and tap the middle button to reset. Weather offsets are saved per model. The NX Wind Pro 2026 weather badge starts 96 px lower to clear the gear indicator.

Bluetooth output automatically corrects the aspect ratio for all Bluetooth models. The full frame remains visible, with blurred padding when needed. Horizontal and vertical trim each default to 100% and range from 50% to 150%. Turn correction off to access Stretch to fill. These settings are saved per model and included in parameter snapshots.

## Android 1.3.1

- Swipe left from the middle of the right edge in full screen to exit, enter picture-in-picture or stop CarLife. Thanks to [colyandtomy](https://github.com/xmz28/CarWithin/pull/371) for the menu and [KYMCO H150 support](https://github.com/xmz28/CarWithin/pull/373).
- For [SYM Cruisym 250](https://github.com/xmz28/CarWithin/pull/378) and [Husky 150](https://github.com/xmz28/CarWithin/pull/401), join your SmartWF- hotspot in system Wi-Fi settings and confirm it in the app. The Husky dashboard QR code supplies the password.
- For [Likemoto Gobi 250](https://github.com/xmz28/CarWithin/pull/405), exit MotoFUN and open phone connectivity on the dashboard. Scan for P2P devices, select your EASYCONN_5G- dashboard and wait for it to connect before starting CarLife.
- OPPO Car+ preserves non-16:9 video. A brief decoder timeout triggers recovery while keeping the connection. Repeated timeouts can still stop projection.

## Saving and sharing NIU profiles

Under Vehicle presets → NIU projection, choose Custom to name a copy of the current settings. Editing a built-in profile also creates a copy on the first change. Subsequent edits update that copy. Select the built-in model to return to its original settings.

Swipe left or long-press a custom profile to share a .cwprofile file, rename it or delete it. Use Import from file at the top of the model list to review the model and settings before adding a copy. Duplicate names receive a numeric suffix. Files omit network addresses, passwords, Bluetooth bindings, accounts and location. Use local network settings on the receiving phone. Platform-specific features still depend on the receiving device.

Speed, turn and arrival panels follow the map theme, with dark text on white by day and white text on navy at night. Alternate routes use outlined sky-blue dashes. Compare addresses and straight-line distances before choosing a destination. The optional motorcycle plate is stored encrypted on this device and can be cleared. Sending it to AMap for motorcycle routing and rerouting requires separate consent, which resets on edits. The information panel transparency slider above Map weather adjusts the panel background opacity in the preview and projected map. The default is 34% transparent. Text and route colors stay unchanged.



## Upstream Android 1.2.1 features

This fork targets Android 1.3.1 (build 15). Stop projection and open Settings → Import and manage external vehicles. Import a file or GitHub link, scan a QR code or select an image. Check the source before saving. Select the dashboard hotspot and follow the password hint if provided. Confirm the network in Android. Open Diagnostics to copy recent messages or export retained logs. Review device details before sharing.

## Download and install

[Download Android builds](https://github.com/LuoJuly/Carwithin_NIU/releases) for Android 8.0 or newer. The current source may include features missing from older builds.

- Choose Wi-Fi 投屏 or 蓝牙投屏 under 当前输出 → 小牛, then open 设置 → 车型预设 to select a [NIU profile](../README.en.md#supported-devices). Selecting a model switches to its output mode. Review the recommendation after sign-in or choose manually.
- Wi-Fi uses H.264 over TCP 11119. Choose the dashboard AP, phone hotspot, configured network or Wi-Fi Direct. Authorized protocols 20 and 21 offer experimental AP activation and network provisioning. See [setup and verification limits](../README.en.md#ble-provisioning-and-wi-fi-transport).
- The single-image test opens on the CarWithin logo. Swipe the preview or tap a selector to switch between the logo, demo route and RGB bars. Switching only prepares the JPEG. Confirm while parked to send the displayed image.
- Bluetooth projection works without joining Wi-Fi or starting a hotspot. Save a device under 蓝牙预设 and test a single JPEG under 蓝牙输出设置 before starting continuous CarLife projection. NX Wind has a reported vehicle result. MT Sport 2026 (4.3-inch display) is verified on Android. NLT Citi 2025 (4.3-inch display) uses the same Bluetooth image parameters as MT Sport 2026 (345×255, 50% first-frame quality, 70% subsequent quality, 300 ms minimum interval, 9216-byte cap) with repeated frames enabled and separate settings; it is verified on Android. NST Sport 2025 uses these defaults and is also verified on Android. NST Citi 2026 (4.3-inch display) uses the same Bluetooth image parameters as NLT Citi 2025 with separate settings. Android requests a 512-byte ATT MTU for v21. NST Citi, NL Citi and FS Citi are unverified. NL Citi 2025 starts with MT Sport settings. FS Citi 2026 starts with NX Wind settings. Both have a 4.3-inch display and save their own settings. NXT2 Citi 2026, NXT2 Sport 2026 and NX Marathon 2026 (5-inch displays) use 345×255 images, 50% first-frame quality, 70% subsequent quality, a 300 ms minimum interval, 494-byte chunks and a 9216-byte cap with repeated frames enabled and separate settings; they have not been vehicle-verified. FXT Sport 2025 and NXT Sport 2025 (5-inch displays) use 345×255 images, 50% first-frame quality, 30% subsequent quality, a 300 ms minimum interval and a 9216-byte cap. NXT Sport still needs vehicle testing. On BLE 20, NXT Play 2024 and both Wind Plus models default to Compatibility. MT Sport defaults to 345×255, 50% first-frame quality, 70% subsequent quality and a 300 ms minimum interval with repeated frames enabled. Advanced Bluetooth Parameters under Bluetooth Output Settings stores the projection strategy, automatic same-version fallback on failure, static frame keepalive, 21 auto image-navigation entry/exit, overlay cleanup, compatible JPEG limit and timing, and business receipt timeout per model and Bluetooth version; device-level advanced settings can override them separately and be cleared.
- The widget opens the app and shows a recent frame. Open 诊断与实验 to inspect Bluetooth and export combined logs.

The test APK uses a fresh signing key for each build. For upgrades, sign the unsigned APK with your own consistent key.

Update checks and release history use this fork’s Android releases. Versions without update metadata link to GitHub for manual download. The main branch incorporates [CarWithin Android 1.1.5 (build 11)](https://github.com/xmz28/CarWithin/commit/ece8497), including the Voge SR250GT Gen 2 Pro 7-inch and ZXMOTO 500RR 2025/2026 experimental profiles and connection recovery changes. The experimental Cyclone RT250 profile supports the dashboard hotspot or Wi-Fi Direct. For the RC401, join the dashboard to the phone hotspot and enter the dashboard IPv4 address.

The 5-inch NX Wind Pro 2026 defaults to 800×480 with a 32 px top margin. After the first frame, every NIU Wi-Fi Direct (P2P) session sends heartbeats every 2 seconds during streaming and disconnects after 30 seconds without a valid reply. It retains Wi-Fi Direct by default, timestamp and countdown framing with CRC16, and the existing compatible/strict startup strategies are not replaced by the new dashboard-hotspot compatibility chain. That chain applies only to NX Hyper 2024 5-inch and U3 Pro 2026. Use a phone hotspot for NXT Hyper and NX Hyper on Android. Dashboard Wi-Fi is also available for NX Hyper and is the default for U3 Pro. To use it, join the NIU Link+ dashboard hotspot first, reuse an existing preset when available, manual IPv4 wins, a blank value uses the gateway, TCP 11119, with no forced Bluetooth, P2P or phone hotspot. The model order is NXT Hyper / NX Wind Pro / NX Hyper / NX Pro 2025 / FX Pro 2025 / NXT Ultra / FXT Ultra / U3 Pro.

NX Hyper 2024 5-inch is a separate Wi-Fi model that recognizes NX Hyper without matching NXT Hyper or NX Pro 2025. Use a phone hotspot on Android. The default video settings are 800×480, Extreme quality, 60 FPS send rate, fixed 6 Mbps, 60 FPS source, 2 s GOP, fragmented adaptive pacing with a 1 ms lower bound, 3 s automatic refresh. Refresh after motion defaults to off for all models. Its default top margin is 48 px only when the 320 px minimum side still fits; saved margins win and are scoped per model/size.

U3 Pro 2026 defaults to dashboard Wi-Fi and 480×192; all non-resolution defaults match NX Hyper: Extreme, 60 FPS, 6 Mbps, 60 FPS source, 2 s GOP, adaptive pacing with 1 ms lower bound, 3 s automatic refresh with motion refresh off by default. The default keeps the full frame without the 48 px top inset so scaling the small source canvas does not crop content. Saved old settings remain; reset/reselect restores the new preset; the generic custom size editor remains available. NX / FX and other model defaults are unchanged.

All NIU models on dashboard Wi-Fi start with their configured transport. On a TCP failure, startup timeout or first-frame write failure, the app can retry on the same network and IP using the iOS NX Wind Pro compatibility handshake. It skips this switch on explicit refusal, cancellation, successful first-frame delivery to the socket or when already using that profile. It does not invoke Android Wi-Fi Direct discovery or group creation.

The NX Hyper / U3 Pro dashboard-hotspot switch selects compatibility for the initial attempt. It defaults to on and is persisted. Effective parameters: reused 05/09 handshake, 350 ms later 05/07 without waiting for 06/07; explicit refusal/occupancy stops immediately without automatic retry; standard countdown 4096-byte fragments (`03 05` + six zero bytes + 3-byte full frame size + 2-byte countdown + data + `00 00` + `96`), zero checksum forced and never overridden by timestamp/CRC choices; active heartbeat and old timeout detection off. Optional adaptive fragment pacing uses whole-frame tiers `<8/<16/<24/<32/other KiB` at `0.5/1/2/4/6 ms`, with the user fragment delay (default 1 ms) as the lower bound. Optional stall reconnect safely triggers on 20 s with no reply data, a fresh source within 2 s but >4 s without a successful write, or a TCP send queue >96 KiB continuously for >3 s, using the existing bounded recovery. Android reads the send queue through `Os.ioctlInt`/`TIOCOUTQ` or equivalent and skips backlog detection when unsupported without fabricating values. Turning compatibility off keeps the saved handshake, heartbeat, framing and checksum choices for the first attempt. The compatibility settings page shows only a short readable explanation and current effective status; protocol details live here.

#### Advanced projection options and optional features (Android)

New dashboard and compatible Wi-Fi entries start with `NIU Link+ XXXXXX`. Replace the suffix, enter the full name or scan a Wi-Fi QR code at the top of Wi-Fi management. Tap a saved network to select, long-press to edit, or swipe left to edit or delete. Entries created in phone hotspot mode have a concentric ring icon. Android native P2P still uses device discovery. Temporary system hotspots remain in memory. Phone hotspot mode supports all NIU Wi-Fi models and retries transient TCP startup errors for up to 45 seconds. Optional adaptation caps video at 15 FPS and 1 Mbps and reduces frame rate under pressure.

The dashboard displays local weekday and time. Opening the app or the ride dashboard refreshes the bound vehicle ticket when signed in. Encrypted token persistence defaults to on and can be disabled on the sign-in page. The app never saves the account password.

Advanced projection options work with all four NIU Wi-Fi modes and are saved per model. Changes apply on the next start. Static refresh, the 1.5.44 encoder strategy and active delay default to off. Adaptive pacing and stall recovery are separate switches. The selected transport protocol is preserved.

- **Static refresh**: interval Off (default) / 5 / 8 / 10 / 15 / 20 / 25 / 30 seconds; style Breathe (default), Water, Dim or Black; a separate **Show breathing glow ring** switch defaults off and only draws the moving white ring for Breathe/Water. It triggers only after the real encoded picture has been static for the chosen interval and exits immediately on real motion or manual refresh with a restore keyframe request. Breathe/Water refresh continuously on 10 Hz time phases without redrawing a phase twice (following a lower output frame cap), with a 5 s ±3% brightness cycle, an 8 s circular water-wave path and an opposite-phase soft white radial glow for the ring (about 0.06 center alpha to transparent, radius 0.55 of the short side, no fixed stroke, only for Breathe/Water). Dim uses a 0.12 mask and Black a single full-black frame, immediately restored on the next frame with a forced keyframe and no glow. Effects are drawn on the already-composited encoded frame, keeping the real encoded output, BMS overlay and source orientation/aspect. When off, no per-frame redraw, extra frames or queues are created. Enabling Breathe/Water suppresses the 3 s periodic soft refresh including the wait for the configured interval, while Dim/Black still trigger at their threshold; a manual refresh or a change above 18% resets the timer and ends the effect; active delay, disconnect or switching pauses/cleans automatic refresh and static effects.
- **Keyframe interval**: selectable 1 / 2 / 3 / 5 seconds through settings, storage, measured profile snapshots, encoder GOP and the sending layer keepalive; existing model defaults are unchanged (NX Hyper / U3 Pro remain 2 s, other legacy models remain 1 s).
- **1.5.44 encoding strategy**: off by default. When enabled it matches SPS Level 2.2/3.0 from the macroblock count and send frame rate (for example 800×480@60, 800×336@60 and 1024×600@60 use 3.0; 480×192@60 uses 2.2). While static animation runs, the encoder GOP is set to 60 s and periodic IDR requests are suppressed; motion or animation exit immediately requests a keyframe. Other models and outputs are not changed.
- **Active delay**: off by default; 0.1–2.0 s in 0.1 s steps, initial value 0.5 s. Real encoded frames are delayed by N seconds, so navigation prompts are delayed by the same amount. A bounded monotonic-clock queue keeps strict order and frame dependencies without blocking source or stop threads; overflow drops old GOPs and requests a new keyframe; disconnect, switching or manual refresh clears it. While enabled, automatic refresh, refresh-after-motion and static animation are paused; use manual refresh. The stall watchdog adds the delay as margin to its write-stall threshold. Independent projection sources share this send queue, but actual dashboard output and delay stability still need hardware verification.
- **Background location keepalive**: global Settings → Background & keepalive option, on by default with existing opt-outs preserved, not limited by model, NIU P2P or link mode; the legacy local entry in advanced projection options is kept and synchronized with the same global switch. When permission is missing during projection, the app explains the feature before requesting access (exact or approximate is accepted; no new manifest permission, no background-location permission, no implicit grant or startup prompt). During an active projection session it uses the existing `ProjectionService` foreground service and visible notification plus a low-power location listener when authorized. It never stores, persists or uploads coordinates, remains compatible with existing independent map/ride-dashboard location subscriptions and background audio, and releases immediately on stop, switch-off or permission loss. Actual behavior under real Android vendor background limits needs hardware verification.
- **Use current Wi-Fi / auto-match current Wi-Fi**: the bottom of the Wi-Fi preset page always offers the manual **Use current Wi-Fi** action and the new single global boolean **Auto-match current Wi-Fi** (default off, persisted, independent of model, P2P and the legacy per-model switch; legacy per-model matching is preserved and labeled separately). When on, on page appearance, foreground resume, switch-on and appropriate pre-start it exact-matches the current real SSID against existing app Wi-Fi presets (normal presets/dashboard Wi-Fi/configured network, not limited to NIU P2P), updates the current selection/display for launch, and takes any password only from existing app secure storage. It never requests permission, reads system Wi-Fi passwords, auto-connects, creates a network, changes connection mode or overrides phone hotspot, P2P independent bindings or other models' manual bindings; no match, no permission, running/editing/switching keep the existing selection, and stale async results are discarded. The manual action reads the SSID only after an explicit tap/permission: an existing preset is selected, while an unsaved SSID only prefills the edit form for manual confirmation and never auto-saves a password or reads the system password.
- Open the guide manually in Settings. Advanced projection options have their own page in Wi-Fi output settings. In fullscreen the Exit fullscreen button idles 5 s, fades over 0.3 s to alpha 0.3 while remaining clickable, and any touch on the picture restores alpha 1 over 0.18 s and resets the 5 s timer; tapping it while faded still exits. Safe areas, original touch forwarding, exit, rotation and gestures are preserved, with timers/callbacks cleaned on leave/destroy.
- Basic logs use up to 512 KiB. Debug mode keeps up to four daily files of 4 MiB each. Connection and key Bluetooth events remain on the device across restarts. Up to 16,384 detailed Bluetooth events stay in process memory. Clearing local history leaves previously exported files intact.
- **Default log export folder**: Diagnostics page lets the user pick an optional default folder through the system SAF tree picker (unset by default). Only a manual export writes the redacted full log; a stale or revoked folder is cleared and falls back to the system file picker. Nothing is exported or uploaded automatically.
- **Instructions entry**: the existing Settings → Instructions entry stays on demand and is never shown automatically.

These features are verified only by JVM unit tests and a Debug build, not on Android hardware or a real dashboard; no real-device test pass is claimed. Verify connection, display and authorization behavior while parked first. Sending/connection behavior follows this repository's iOS 1.5.44 reference sources; compatibility pacing, watchdog and BMS composition reference open-source `DestroyerNo18/Carwithin-NX2026pro5inch` commit `8a24d92` as an implementation reference only.

The app defaults to NIU Wi-Fi on a fresh install. NXT Hyper 2024 stays at 800×260 / 60 FPS / 6 Mbps. The 2025 NX Pro, FX Pro, NXT Ultra and FXT Ultra default to phone hotspot (compatible Wi-Fi is optional), 800×336, 60 FPS output, fixed 6 Mbps and a 60 FPS source. Saved old 15 FPS / 1 Mbps or custom settings and snapshots remain until reset/reselect. NX Wind Pro 2026 is unchanged at 800×480 / 60 FPS / 6 Mbps. See [video and connection settings](../README.en.md) for frame pacing, packet formats and diagnostics.

Bluetooth models offer CarLife, Map, the ride dashboard and screen sharing. The ride dashboard uses location and ride data without CarLife. Save a Bluetooth preset, select Map, open settings and start projection. The app sends JPEG frames after authorization. Live maps and navigation use the instrument’s white dot by default. For instruments without a dot, turn off alignment below Show speed to restore the rider marker.

Use the home screen to preview a map or ride dashboard before connecting to the instrument. Android supports AMap routes with a locally encrypted Web Services key and offline GPX tracks. See [independent projection and navigation](../README.en.md#independent-projection-and-navigation) for guidance, weather and battery options.

## Quick start

1. Enable Wi-Fi on the phone and put the dashboard into its projection or connected navigation mode.
2. From CarWithin's home screen, open Current output, select the dashboard profile, scan, and connect to your dashboard. Grant Android's nearby-device or location permission when prompted.
3. Return home and tap Start local CarLife. Under Settings → CarLife, keep automatic host selection or select an installed host. Follow its connection prompts, then return to CarWithin to view the interface or enter full screen. The app sends video to the connected dashboard and tries to reconnect to the last verified dashboard on a later launch.
4. If the dashboard stays blank, try the moving test pattern in Current output. Stop CarLife from the home screen when finished.

After opening the app once, you can long-press the CarWithin launcher icon and select Start CarLife or Stop CarLife.

Settings offers 20, 30, and 60 FPS for local CarLife. Actual rates depend on the phone and dashboard. Other profiles use their own presets.

In development builds, under Settings → Picture and sound → Display area, adjust and preview the margins for each dashboard model or restore the defaults.

### New experimental profiles in Android 1.0.11

- Honda NWG150 7-inch, Zeeho AE3/AE3i 5-inch (1600×770), and CFMOTO 800MT-X portrait.
- Kove 450RR Man Island first generation (EasyConn BLE) and Kove 450R Man Island first generation (ThinkerRide). Select the profile for your exact model and dashboard protocol.

Full-map mode for Amap is optional under Settings → CarLife. Projection and touch controls depend on the phone host and dashboard firmware.

### New experimental profiles in Android 1.0.10

- Honda NS150LA, NS150GX (2025), NS125LA 5-inch TFT, and Zongshen RT150E.
- Kaiyue 800X Hard and 450RR High Performance, and Shouqu 5-inch JPEG. The Shouqu 5-inch H.264 profile remains available separately.
- CFMOTO 5-inch, 6.2-inch, 700MT-ADV, 800MT, 675SRR, and 500SR, plus Benelli TRK 502/702/702X.
- Voge DS800X and SR150C, Zontes 368E, 368G, and 703RR, and QJMotor SRT550.

In development builds, the P2P scan lists the current connection first. AP-capable profiles include a hotspot scan below the P2P controls. Use Android Wi-Fi settings to join the dashboard network. For browser output, the viewing device can join the phone hotspot or the same trusted Wi-Fi network. Reopen the address shown on the home screen when the network changes.

Development builds also include experimental Voge 250RR support based on [#143](https://github.com/xmz28/CarWithin/pull/143), a separate 1024×600 Tailing 7-inch profile, and local .cwprofile packages under Current output. Auto-start, dashboard input and volume key mappings are opt-in.

Find **自动启停** under Settings → CarLife, below the display row. NIU Wi-Fi and Bluetooth share this page. **打开应用时自动投屏** is off by default; on a cold launch the app tries the last selected source once. Wi-Fi and Bluetooth support CarLife, navigation, the ride dashboard and screen sharing. On Bluetooth, connect the display and tap Share phone screen on Home. Only CarLife needs a local host. Navigation and the dashboard need location permission. Screen sharing requires system approval each time. Foreground resume, manual stop and failure do not retrigger it. Other supported vehicles still start on a verified dashboard response.

**断开车辆时自动停止** is independent of launch auto-start and off by default. After projection is established, it monitors this vehicle's relevant links using the current model, connection mode and preset. It stops the session after all links stay disconnected for about 3 seconds: with both Wi-Fi and Bluetooth connected, both must disconnect; Wi-Fi-only does not wait for a never-connected auxiliary Bluetooth link, and Bluetooth-only ignores Wi-Fi. A returning link cancels the pending stop, and other outputs are untouched.

Select the matching dashboard profile first. For dashboard hotspots, join your dashboard in Android Wi-Fi settings, then use the current Wi-Fi hotspot option in CarWithin when available. For Wi-Fi Direct, open the dashboard's projection mode, scan, and verify its name and MAC address before connecting. Compatibility depends on the dashboard firmware and connection mode.

NX Wind Pro 2026 needs a new vehicle test for the periodic heartbeat and top margin. The new compatibility chain, defaults, keyframe 1/2/3/5 s, global Wi-Fi matching, global background location keepalive, fullscreen exit fade and second-round advanced projection options for NX Hyper and U3 Pro have not been verified on hardware and are not claimed as tested; verify with the test pattern while parked before use. A first-launch request for the **Unrestricted** battery policy is also added (`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`); it is shown automatically only once, and if declined it can still be opened from the home-screen hint or **Settings → Continue projection while locked**. Background location keepalive and the default log export folder remain optional and off by default, and only a user-enabled keepalive that confirmed the explanation with granted permission uses the existing foreground service and location permission.

Android keeps its shared BMS overlay composited into the real CarLife encoding stream: when the real BMS overlay is enabled it is drawn with the existing position, size, fields and background; when turned off or the device is removed it is not drawn; data is never fabricated or stacked twice. Independent map, ride-dashboard (using real dashboard data) and phone-screen sources keep their existing independent rendering and transport. Android NX Wind Pro shared BMS behavior is unchanged. The compatibility pacing, watchdogs and BMS composition reference open-source `DestroyerNo18/Carwithin-NX2026pro5inch` commit `8a24d92`; this is an implementation reference only, not a hardware verification claim.

BMS access remains read-only. Version 1.0.10 adds protection, alarm, and MOS information on supported hardware, improves older JBD device support, and adds voltage CSV export from ride history.

### Pair a Ninebot 4.3-inch dashboard

1. In Connection settings, select Ninebot 4.3-inch, then scan under Ninebot vehicle pairing and choose your vehicle.
2. Wait for the app to say the vehicle is ready, then briefly press the P button once.
3. Start local CarLife. After navigation opens, scan for and select the vehicle’s Wi-Fi dashboard the first time. Later sessions try to wake the dashboard and use the saved association. If the dashboard is already connected, stop CarLife to associate it manually.
4. If returning to the official Ninebot app invalidates the saved key, use Re-pair (P button).

The 4.3-inch profile starts sending video after a valid heartbeat reply for the current session. Projection ends if an established session receives no valid reply for four seconds.

## LAN browser and BMS

Choose LAN browser output and start CarLife. Open the address shown on the home screen from a receiver on the same network. Select Wi-Fi audio in Sound settings to play sound on the receiver.

In Settings → Battery & BMS, scan for a device, configure the battery card, or start recording ride voltage. The new ZEEHO, Shouqu, Kove, and Moto Morini profiles are experimental. New BMS devices still need hardware verification.

## Compatibility

| Device or feature | Verification |
|---|---|
| OPPO PHB110, Android 16 | Local CarLife display and touch input verified |
| NIU NX Wind Pro 2026 5-inch | Earlier Android Wi-Fi projection verified. The new heartbeat and 32 px inset await vehicle testing. |
| NIU NXT Hyper 2024, NX Hyper 2024 | iOS dashboard Wi-Fi / Android phone hotspot. Android vehicle testing pending. |
| NIU U3 Pro 2026 | Dashboard-hotspot compatibility defaults/settings, keyframe 1/2/3/5 s, global Wi-Fi match/keepalive, fullscreen exit fade and second-round advanced projection options (off by default) provided; Android hardware verification pending |
| NIU NX Pro 2025 5-inch | Verified on iOS and on Android with both phone hotspot and compatible Wi-Fi. Defaults to phone hotspot, 800×336 at 60 FPS and 6 Mbps. |
| NIU FX Pro 2025 5-inch | Verified on iOS and Android. Defaults to phone hotspot, 800×336 at 60 FPS and 6 Mbps. |
| NIU NXT Sport 2025 5-inch | Bluetooth images at 345×255, pending vehicle verification. |
| NIU NX Wind Plus | BLE 20 compatibility by default, 345×255, 3500 bytes, unverified |
| NIU FX Wind Plus | BLE 20 compatibility by default, 345×255, 3500 bytes, unverified |
| NIU NLT Citi 2025 4.3-inch | BLE 20 Standard, 345×255, 50% / 70% JPEG quality, 300 ms minimum interval. Verified on Android. |
| NIU NST Sport 2025 4.3-inch | NLT Citi defaults with separate settings. Verified on Android. |
| NIU NST Citi 2026 4.3-inch | Bluetooth images at 345×255, 50% / 70% JPEG quality, 300 ms minimum interval, repeated frames enabled. Unverified. |
| NIU NL Citi 2025 4.3-inch | MT Sport defaults, 345×255, 50% / 70% JPEG quality, 300 ms minimum interval, repeated frames enabled. Unverified. |
| NIU FS Citi 2026 4.3-inch | NX Wind defaults, 345×255, 40% / 30% JPEG quality, 300 ms minimum interval, duplicate frames skipped. Unverified. |
| NIU NXT Play 2024 5-inch | BLE 20 Compatibility by default. Verified on Android. |
| NIU NXT2 Citi 2026 5-inch | Bluetooth images at 345×255, 50% / 70% JPEG quality, 300 ms minimum interval, 494-byte chunks, repeated frames enabled; pending vehicle verification. |
| NIU NXT2 Sport 2026 5-inch | Bluetooth images at 345×255, 50% / 70% JPEG quality, 300 ms minimum interval, 494-byte chunks, repeated frames enabled; pending vehicle verification. |
| NIU NX Marathon 2026 5-inch | Bluetooth 21 Auto (Standard first), images at 345×255, 50% / 70% JPEG quality, 300 ms minimum interval, 494-byte chunks, repeated frames enabled. Unverified. |
| NIU NXT Ultra 2025 5-inch | Android phone hotspot verified, compatible Wi-Fi pending. |
| NIU FXT Ultra 2025 | 800×336 / 60 FPS / 6 Mbps defaults provided; Android hardware verification pending |
| Ninebot KZ110 5-inch | CarLife display verified through the OPPO phone |
| Ninebot 4.3-inch | Pairing, automatic navigation startup, and projection verified on a Redmi K30 5G (Android 13) and one dashboard |
| Ninebot 7-inch | Experimental profile, hardware verification pending |
| Tailing 4.3-inch and ZEEHO 6.2-inch | Protocol presets included, CarWithin hardware verification pending |

In Bluetooth Presets, the 2025 NX Pro, FX Pro and NXT Ultra default to Bluetooth 21. A saved custom choice or an observed version for the selected device takes priority. FXT Ultra keeps its existing settings pending verification. Connections use the services detected on the dashboard.

HD images are on by default for each model under Bluetooth output settings. JPEGli keeps the current dimensions, byte limit and baseline 4:2:0 JPEG format. It starts from the first or subsequent frame quality and may raise it by up to 20 percentage points. Adaptive transfer takes priority when active. Encoding or format errors trigger a fallback to system JPEG. Turn the setting off to restore the original encoder. This applies to existing Bluetooth image sources only. Wi-Fi video is unchanged.

Choose Auto, Standard or Compatibility under Bluetooth Presets → Projection Protocol. On BLE 20, Auto tries Compatibility first for NXT Play 2024 and both Wind Plus models. NX Marathon 2026 defaults to Bluetooth 21 Auto and tries Standard first. Standard waits for receipts. Compatibility writes alone do not confirm display.

If the dashboard is already connected when you select a profile, the app prompts you when the detected and selected Bluetooth versions differ. Confirm to use the detected version with Auto in a custom profile, or keep your selection. The app checks again before sending images. Declining at that point stops the current attempt.

## Build from source

Open `android/` from this checkout in Android Studio with JDK 21, Android SDK 37, NDK 28.2.13676358 and CMake 3.22.1.

```sh
./gradlew testDebugUnitTest lintDebug assembleDebug
```

Use gradlew.bat on Windows. The Debug APK is under app/build/outputs/apk/debug/. Sign distributable builds with your own release key. Version name and build number are defined in app/build.gradle.kts.

The project is distributed under [AGPL-3.0](../LICENSE). See the [Android third-party notices](THIRD_PARTY_NOTICES.md).
