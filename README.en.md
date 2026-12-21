![CarWithin · iOS and Android](docs/images/carwithin-niu-banner.webp)

**English** · [简体中文](README.md) · [Supported devices](#supported-devices) · [Website & Compatibility](https://www.carwithin.top/) · [NIU dashboard guide](docs/小牛GO投屏与仪表适配.md)

[![iOS 16.0+](https://img.shields.io/badge/iOS-16.0%2B-blue)](https://github.com/LuoJuly/Carwithin_NIU/releases/tag/ios-v1.2.0-niu.8) [![Android 8.0+](https://img.shields.io/badge/Android-8.0%2B-brightgreen)](https://github.com/LuoJuly/Carwithin_NIU/releases/tag/android-v1.1.5-niu.8) [![IPA 1.2.0](https://img.shields.io/badge/IPA-Releases-007ec6)](https://github.com/LuoJuly/Carwithin_NIU/releases/tag/ios-v1.2.0-niu.8) [![APK 1.1.5](https://img.shields.io/badge/APK-v1.1.5-007ec6)](https://github.com/LuoJuly/Carwithin_NIU/releases/tag/android-v1.1.5-niu.8)

CarWithin runs CarPlay on an iPhone and receives local CarLife on Android. Use navigation or music on your phone and send the picture to a compatible head unit or dashboard. This community fork of [CarWithin](https://github.com/xmz28/CarWithin/commit/9804af09a3f9492aaf2f56a34fdd76389f7b07d7) adds NIU Wi-Fi video, Bluetooth connection checks and Bluetooth image projection. Use the phone for touch input when projecting to a NIU dashboard.

Android 1.2.2 incorporates [upstream Android 1.2.1](https://github.com/xmz28/CarWithin/compare/015601d...9804af0), including vehicle profile imports, QR scanning, hotspot pairing, handlebar controls, a vertical battery card and experimental Voge 250RR and Tailing 7-inch profiles. NIU models retain this fork’s connection and streaming settings.

## Projection previews

CarPlay and CarLife show local previews on iOS and Android. The Android screen mirroring photo shows a real dashboard. Map and dashboard illustrations use fictional routes and sample data.

<table>
  <tr>
    <td width="50%"><strong>CarPlay · iOS preview</strong><br><img src="docs/images/projection/carplay-home.png" width="460" alt="CarPlay · iOS preview"></td>
    <td width="50%"><strong>CarLife · Android preview</strong><br><img src="docs/images/projection/carlife-home.png" width="460" alt="CarLife · Android preview"></td>
  </tr>
  <tr>
    <td width="50%"><strong>Apple Maps · Day routes</strong><br><img src="docs/images/projection/apple-day.svg" width="460" alt="Apple Maps · Day routes"></td>
    <td width="50%"><strong>Apple Maps · Night routes</strong><br><img src="docs/images/projection/apple-night.svg" width="460" alt="Apple Maps · Night routes"></td>
  </tr>
  <tr>
    <td width="50%"><strong>AMap · Day navigation</strong><br><img src="docs/images/projection/amap-day.svg" width="460" alt="AMap · Day navigation"></td>
    <td width="50%"><strong>AMap · Night navigation</strong><br><img src="docs/images/projection/amap-night.svg" width="460" alt="AMap · Night navigation"></td>
  </tr>
  <tr>
    <td width="50%"><strong>Ride dashboard · Snow</strong><br><img src="docs/images/projection/dash-snow.svg" width="460" alt="Ride dashboard · Snow"></td>
    <td width="50%"><strong>Ride dashboard · Sunset</strong><br><img src="docs/images/projection/dash-sunset.svg" width="460" alt="Ride dashboard · Sunset"></td>
  </tr>
  <tr>
    <td width="50%"><strong>Ride dashboard · Black</strong><br><img src="docs/images/projection/dash-black.svg" width="460" alt="Ride dashboard · Black"></td>
    <td width="50%"><strong>Android screen mirroring · Photo</strong><br><img src="docs/images/projection/android-mirror-gold.png" width="460" alt="Android screen mirroring"></td>
  </tr>
</table>

## Supported devices

Local CarPlay requires an iPhone running iOS 16 or later. On Android, use a phone running Android 8.0 or later with a compatible local CarLife service.

### NIU Wi-Fi projection

Choose NIU Wi-Fi under Current Output, then open Settings → 车型预设 and select the **dashboard installed on the vehicle**, especially after a retrofit. The tables use the Chinese model names and order shown in the app. Test results apply only to the combinations listed.

| Dashboard profile | Connection | Video size | Default output | Vehicle testing |
| --- | --- | --- | --- | --- |
| 小牛 NXT Hyper 2024 5 寸 | Dashboard Wi-Fi | 800×260 | 60 FPS · 6 Mbps | iOS verified |
| 小牛 NX Hyper 2024 5 寸 | Dashboard Wi-Fi | 800×480 | 60 FPS · 6 Mbps | iOS verified |
| 小牛 NX 风速 Pro 2026 5 寸 | iOS dashboard Wi-Fi / Android Wi-Fi Direct | 800×480 | 60 FPS · 6 Mbps | iOS and Android verified |
| 小牛 U3 Pro 2026 4.3 寸 | Dashboard Wi-Fi | 480×192 | 60 FPS · 6 Mbps | iOS verified |
| 小牛 NX Pro 2025 5 寸 | iOS compatible Wi-Fi / Android phone hotspot | 800×336 | 60 FPS · 6 Mbps | Verified on iOS and on Android with both phone hotspot and compatible Wi-Fi |
| 小牛 FX Pro 2025 5 寸 | iOS compatible Wi-Fi / Android phone hotspot | 800×336 | 60 FPS · 6 Mbps | Verified on iOS and Android |
| 小牛 NXT Ultra 2025 5 寸 | iOS compatible Wi-Fi / Android phone hotspot | 800×336 | 60 FPS · 6 Mbps | Android phone hotspot verified, compatible Wi-Fi pending |
| 小牛 FXT Ultra 2025 5 寸 | iOS compatible Wi-Fi / Android phone hotspot | 800×336 | 60 FPS · 6 Mbps | Pending |

> NXT Hyper, NX Hyper and U3 Pro use dashboard Wi-Fi. NX Wind Pro 2026 uses dashboard Wi-Fi on iOS and native Wi-Fi Direct on Android.

Wi-Fi projection requires a dashboard that accepts video on TCP port 11119. See [connection modes](docs/小牛GO投屏与仪表适配.md#连接方式) and [video settings](#niu-video-settings).

### NIU Bluetooth image projection

Choose NIU Bluetooth under Current Output, then select a Bluetooth model in Settings → 车型预设. You can also switch Bluetooth models in 蓝牙输出设置. The standard NX Wind and FX Wind use Bluetooth images. The NX Wind Pro appears in the Wi-Fi table above.

The map overview shows travel times, the first route as suggested, and the fastest and shortest options when distinct. The chosen route is green with a blue outline and white arrows. Alternatives are light blue with a blue outline. Navigation hides the traveled section while on route. Speed is visible by default. Turn off “Show speed” to move the turn card to the speed badge’s position. Use − and + below the preview to zoom and tap the middle button to reset. Weather offsets are saved per model. The NX Wind Pro 2026 weather badge starts 96 px lower to clear the gear indicator.

On Android, Bluetooth projection works without joining Wi-Fi or starting a hotspot. On iOS, only local CarPlay requires the iPhone to join an external Wi-Fi network. Maps and the ride dashboard can use Bluetooth alone.

Bluetooth image projection requests the dashboard aspect ratio from CarLife or CarPlay. A 345×255 display requests 736×544, both 23∶17. Bluetooth output automatically corrects the aspect ratio for all Bluetooth models. The full frame remains visible, with blurred padding when needed. Horizontal and vertical trim each default to 100% and range from 50% to 150%. Turn correction off to access Stretch to fill. These settings are saved per model and included in parameter snapshots. The phone preview and dashboard use the same JPEG. If Bluetooth audio stutters, try a minimum send interval of 2000 ms. This slows map updates.

| Dashboard profile | Image size | Minimum interval | Image size limit | First / subsequent JPEG quality | Verification status |
| --- | --- | --- | --- | --- | --- |
| 小牛 NX 风速 2026 4.3 寸 | 345×255 | 300 ms | 9216 bytes | 40% / 30% | Verified on Android |
| 小牛 FX 风速 2026 4.3 寸 | 345×255 | 300 ms | 9216 bytes | 40% / 30% | Pending |
| 小牛 MT Sport 2026 4.3 寸 | 345×255 | 300 ms | 9216 bytes | 50% / 70% | Verified on Android |
| 小牛 FXT Sport 2025 5 寸 | 345×255 | 300 ms | 9216 bytes | 50% / 30% | Maps and ride dashboard verified on iOS |
| 小牛 NXT Sport 2025 5 寸 | 345×255 | 300 ms | 9216 bytes | 50% / 30% | Pending vehicle verification |
| 小牛 NXT Play 2024 5 寸 | 345×255 | 300 ms | 3500 bytes | 50% / 30% | Pending verification |

While parked, select the Bluetooth preset and start projection. All Bluetooth profiles start streaming automatically once vehicle authorization succeeds, the image channel is bound and a frame is available. Stopping the stream keeps it stopped for that session. The single-image test in 蓝牙输出设置 still sends only one image.

NX Wind and FX Wind skip duplicate frames by default. MT Sport, FXT Sport, NXT Sport and NXT Play allow repeated frames by default. Each image must be acknowledged before the next one can be sent.

**MT Sport 2026 (4.3-inch display)** is available under 设置 → 车型预设 → 小牛蓝牙投屏 on iOS and Android. It uses automatic protocol detection and needs no dashboard Wi-Fi setup. A capture from the official NIU app 5.14.0 showed BLE v20, up to 501 JPEG bytes per chunk and approximately 2.17 seconds between stationary frames. CarWithin uses a 300 ms minimum interval and a 9 KiB image cap. Actual refresh times depend on image size and dashboard acknowledgments.

### Other displays

- **Head units and browsers** include compatible wireless CarLife head units and browsers on phones, tablets and computers on the same local network.
- **Electric scooters** include Ninebot 4.3-, 5- and 7-inch dashboards, TAILG 4.3-inch dashboards, ZEEHO AE and SE+ models, and selected Shouqu dashboards.
- **Motorcycles** include the CFMOTO 800MT-X, KOVE 450RR, Honda NWG150, Voge SR250GT Gen 2 Pro and ZXMOTO 500RR.

Some profiles are experimental. See the [iOS dashboard guide](docs/dashboards/README.en.md) and [Android device list](android/README.en.md) for model, connection and testing details.

## Download and install

[Download from GitHub Releases](https://github.com/LuoJuly/Carwithin_NIU/releases)

Choose the package for your device. The test-signed APK is ready to install. Sign unsigned APKs and IPAs yourself. Local CarPlay requires an authorized MFi identity, which is not included.

Each test APK uses a fresh temporary key. Android requires a matching signing key to update an installed app. For ongoing updates, sign each unsigned APK with the same private key.

In-app update checks and version history use this repository’s published releases for each platform. Releases without an update manifest remain available for manual download on GitHub and do not trigger automatic upgrade prompts.

New installations default to NIU Wi-Fi projection. Upgrades keep the saved output and settings.

## What changed in Android 1.1.5 niu.8

This Android release adds a local-only hotspot, optional projection after setup, adaptive Bluetooth image transfer and limited reconnection. It also updates dashboard artwork and screen sizes. The iOS source includes the shared changes. The published iOS package is unchanged.

## Quick start

On iOS, sign and install the IPA. In Settings → MFi 身份, select your authorized `certificate.p7b`, `leaf.cer` and `private.x963` together. The app saves the identity in the device Keychain after local checks. Stop projection to replace or remove the stored identity. Your original files stay intact. Keep the private key out of public repositories and logs.

In the Wi-Fi form, tap 读取当前 Wi-Fi 名称 to read the network name. 打开系统设置 opens the app’s iOS settings. On return the app tries to fill in the name if both fields are empty. This requires the Wi-Fi information entitlement and precise location permission. You can also enter the name manually.

For local CarPlay on a protected network, enter the password once even when already connected. Copy it from iPhone Settings after authentication and paste it into the app. The app can reuse passwords saved in its own Keychain. If your signature only supports temporary storage, enter it again on the next launch. Choose an open network only for a hotspot without a password.

1. Park the vehicle, open the dashboard's projection screen, close any app using the connection and join the dashboard Wi-Fi network.
2. Select NIU Wi-Fi under Current Output. On [Android](android/README.en.md), select the dashboard in Settings → 车型预设, then use the current Wi-Fi hotspot (AP). Leave the dashboard IP blank for gateway selection or enter the dashboard's local IPv4 address. The receiver must support TCP port 11119.
3. With projection stopped, choose a size and adjust the options below. Start local CarPlay or CarLife. For a target of 60 FPS set the source rate to 60 as well.
4. If a status bar covers the image, increase the top margin in Display Area. On iOS the source canvas must retain at least 320 pixels on each side. A 480×192 stream uses a 960×384 CarPlay source canvas. Restart projection after changes.

To request a network when projection starts, select **启动时加入 Wi-Fi** in NIU output settings. iOS uses a saved Wi-Fi preset and requires Hotspot Configuration and Access Wi-Fi Information in the signing profile. Android 10 or later can request an open or WPA2 network by name. The system may ask for confirmation. The original manual flow remains the default.

## NIU features

### Auto-start

In Settings → CarPlay (CarLife on Android), enable **自动启动** below the display row. This switch is off by default and shared by NIU Wi-Fi and Bluetooth presets. Select the vehicle and confirm that a manual start works first.

On a cold start, the app tries the last selected source once. iOS supports CarPlay, navigation and the ride dashboard. Android Wi-Fi supports CarLife, navigation, the ride dashboard and screen sharing. Android Bluetooth supports CarLife and navigation. Screen sharing requires fresh system approval each time. Confirm any location and network prompts. Returning to the foreground, stopping manually or failing to connect does not trigger another attempt.

### Compatible Wi-Fi

All NIU Wi-Fi presets on iOS and Android show this option. Selecting or reselecting the 2025 NX Pro, FX Pro, NXT Ultra or FXT Ultra defaults to compatible Wi-Fi on iOS and phone hotspot on Android. Android users can select compatible Wi-Fi manually. Support depends on the dashboard and its authorization status. Park first, select your actual model, sign in to NIU and choose your dashboard in **Settings → Bluetooth presets**. Compatibility mode uses that selection. Bind the dashboard network in **Wi-Fi presets → Compatible Wi-Fi (兼容 Wi-Fi)** and tap **Start local CarPlay**. If the iPhone is already connected to the bound network, projection starts directly. Otherwise the app requests the dashboard hotspot over Bluetooth and asks iOS to join it when ready. Approve any system prompt. Map and dashboard projection use the same process when you tap Start.

If iOS requires a manual join, select the bound hotspot in Settings → Wi-Fi and return to the app. It checks the Wi-Fi address and the authorized dashboard service automatically. If iOS hides the network name and the address has stayed the same, confirm the hotspot and tap **立即检测** once.

If the preset or password is missing, tap Start to turn on the dashboard hotspot. Join it in iPhone Settings, save and bind it in **Compatible Wi-Fi → Edit network**, then tap Start again. iOS remembers the secured dashboard network. The app sends no phone hotspot credentials to the dashboard.

After connecting to TCP 11119, the sender sends one 05/09 and two 05/07 messages. It waits for a valid 06/07 and decoder startup before sending separate SPS/PPS and keyframe packets with timestamps, fragment countdowns and CRC16. Stopping projection does not request a hotspot shutdown.

These instructions describe the current source tree. Published builds may have fewer features. Park before testing and select the profile for the dashboard actually installed.

- The iPhone runs local CarPlay and Android receives local CarLife. The home screen shows the selected output, connection status and preview. Home screen widgets show a recent picture and open the app for interaction.
- Sign in to select a linked vehicle and review its resolution and capabilities. Apply the recommendation or keep your manual settings, especially for a replacement dashboard. A matching non-Direct profile with vehicle network support can recommend a shared network. Applying a profile sends no passwords.
- Wi-Fi carries H.264 video. BLE can help configure the network or carry JPEG images independently. Turn prompts alone do not establish image support.

### Independent projection and navigation

**Bluetooth maps** — Save a Bluetooth preset and select your vehicle, then choose Map under independent projection. Android supports AMap and iOS supports AMap and Apple Maps. Live and follow views align with the instrument’s white dot and hide the rider marker by default. Turn this off below Show speed. The route overview retains its marker. This switch is available only for Bluetooth models.

Select **小牛独立投屏来源** on the home screen. Open the controls to preview the map or ride dashboard locally with location permission. Start navigation to follow a route, then start projection when you want the instrument to display it. Maps and ride dashboards work independently of CarPlay and CarLife. Only Android offers whole-screen sharing. It requires system permission and can expose notifications.

- **Maps.** Use Apple Maps on iOS or AMap Web Services on either platform. Android also accepts offline GPX tracks. Enter your own AMap Web Services key and opt in to online requests. The key is saved locally in the iOS Keychain or encrypted Android storage. Clear the key to remove it.
- **Navigation.** Search for a destination, compare routes when available and start guidance. Apple cycling times and missing AMap durations use 25 km/h before departure and adapt to the moving average. Valid AMap durations take priority. Voice prompts are optional. Online rerouting can be turned off or set to 30, 50 or 100 metres. Guidance does not include lane selection.
- **Ride dashboard.** Select a background, battery source and range source. Selecting cloud battery requests fresh data for the signed-in vehicle and hides BMS-only fields. A stored Bluetooth credential alone cannot fetch cloud data. Choosing cloud range alone keeps the BMS controls available.
- **Appearance and weather.** Choose automatic, day or night mode separately for the map and dashboard. The Open-Meteo switch below the map display mode controls map weather, including Apple Maps on iOS. The ride dashboard has its own switch. Both default to on and are stored independently; turning either off keeps it off. When enabled, the app sends only your current WGS84 coordinates (not routes, destinations or search terms) to Open-Meteo and refreshes after about 20 minutes or 3 km of travel.

### Wi-Fi modes

| Mode | Setup | Dashboard address |
| --- | --- | --- |
| Dashboard Wi-Fi | Join the dashboard network in system settings or select a saved Wi-Fi preset. | A manual IPv4 address takes precedence. The default is `192.168.1.1`, TCP port 11119. |
| Compatible Wi-Fi (iOS) | Select the dashboard in Bluetooth presets and bind its network. | Tap Start to enable the hotspot and connect. |
| External Wi-Fi (iOS) | Join a router or another phone’s hotspot and select the matching preset. | For Wi-Fi projection, the dashboard must join the same network. |
| Phone hotspot (Android) | Select the vehicle and Bluetooth preset. Android requests a local-only hotspot automatically. Tap Start to provision over the authorized BLE connection when needed. | Use the reported instrument IP or enter it manually. |
| Wi-Fi Direct (P2P) | Scan for the group owner on Android or join a compatible existing network on iOS. | Use the peer address. |
| Configured network | Connect the phone to the target Wi-Fi. With vehicle network support, scan or enter its details and confirm the BLE submission. Skip setup if both devices already share the LAN. | Use a reachable address on the same LAN. Manual entries take priority. |

Select Wi-Fi 预设 on the home screen to change networks. Configured networks are under 其他配置方式. Each mode keeps its own address.

**Wi-Fi management**　Scan a Wi-Fi QR code at the top of Wi-Fi management. Tap a saved network to select, long-press to edit, or swipe left to edit or delete. Entries created in phone hotspot mode have a concentric ring icon. Android native P2P still uses device discovery.

**Keep me signed in** defaults to on. The app protects tokens with iOS Keychain or Android Keystore and never stores the account password. Opening the app, returning to the foreground or entering the ride dashboard requests a ticket refresh for the bound vehicle. Turning the switch off clears the persisted token. The dashboard shows the local weekday and time separately from trip duration.

All NIU Wi-Fi models can use phone hotspot mode. Once the dashboard IP is known, transient connection failures are retried for up to 45 seconds with gaps of 1, 2, 3 and then 5 seconds. Optional low-bitrate adaptation caps the stream at 15 FPS and 1 Mbps, reduces the rate towards 5 FPS under pressure and gradually recovers within the selected limits.

### BLE provisioning and Wi-Fi transport

1. Check the vehicle and Bluetooth preset. A reachable phone hotspot route still requires current BLE v21 authorization. In phone hotspot mode, starting projection can send the hotspot details to the authorized vehicle automatically. Shared-network setup still uses a separate confirmation.
2. Phone hotspot setup requires an authorized BLE v21 channel. A v20 account record can authorize the same vehicle over v21 without changing the saved credentials. A v20-only instrument cannot use this setup. Other connection modes keep their own protocols.
3. The app submits hotspot details once and polls every second for up to 18 seconds. After explicit acceptance, a connected instrument with a valid IPv4 address and matching local route can be probed on port 11119 if TCP status is absent. Connection and start retries share a 90-second budget. A valid 06/07 frame can omit status. Explicit refusals stop startup. FX Pro 2025 combines SPS/PPS with IDR in phone hotspot mode and retains the selected video quality.
4. Manual phone hotspot profiles use Keychain on iOS or encrypted local storage on Android. Android keeps system-generated hotspot credentials in memory. The provisioning payload has no additional application-layer encryption. Prefer a temporary password.
5. The sender prepares an IDR with SPS/PPS before starting navigation over TCP 11119. Compatibility mode tolerates silence. A verified refusal stops both modes. The app supports heartbeats, timeout checks, bounded retries and a best-effort stop frame.

For dashboard or compatible Wi-Fi, both apps prefill `NIU Link+ XXXXXX` for a new network. Replace XXXXXX with the actual suffix or enter the full network name. When connected to NIU Link+, Android can suggest the current SSID for a new dashboard preset. On iOS, tap 读取当前 Wi-Fi 名称 at the top of Wi-Fi 管理. This requires system permission. Password reuse is limited to a matching local preset. Scan a QR code or enter the password for first use.

Saved presets and network history belong to the phone. Check the vehicle status and address over an authorized connection. Disconnect the vehicle from its previous network before sending a different configuration.

If an FX Pro dashboard stays blank while the preview works, park first and check for competing projection sessions. Use 黑屏恢复 to request a keyframe with decoder configuration. If the screen stays blank, use it again to reconnect. A successful TCP write does not confirm a visible image.

After confirming a stable image, stop projection and select 保存实测参数 in the output settings. Restore or clear the local settings for that model at any time while stopped. Wi-Fi records also distinguish connection modes. The records exclude credentials.

**Starting projection.** Phone hotspot setup checks authorization, association and TCP readiness before resuming the requested source. The optional start-after-setup checkbox applies to manual provisioning flows.

**Android local-only hotspot.** Grant the requested permissions when selecting phone hotspot mode. This network is for local communication only. Retry or choose a manually configured hotspot if creation fails.

**Bluetooth projection on iOS.** For local CarPlay, connect the iPhone to an external Wi-Fi network. The iPhone’s own hotspot cannot substitute for this connection. The dashboard receives the image over Bluetooth. Maps and ride dashboards skip this Wi-Fi check.

**Vehicle testing is still needed** for BLE activation of the dashboard AP and standalone provisioning of phone and shared networks. TCP readiness and a successful write cannot confirm a visible image. A lost link can prevent the dashboard from receiving the stop request.

## NIU video settings

### Dashboard profiles and connection settings

Park first and confirm that the dashboard supports Wi-Fi projection. Choose a [dashboard profile](#supported-devices) before adjusting the settings. NXT Hyper 2024 also offers 800×336. The NX Wind Pro 2026 profile uses timestamp and countdown framing with CRC16 in legacy Wi-Fi Direct mode; its fresh/reselected iOS default is the Wi-Fi Direct (P2P) compatibility connection (standard countdown, `00 00` checksum).

On **Instrument Wi-Fi**, iOS and Android first use the vehicle’s configured transport. If TCP connection, startup confirmation or the first frame write fails, the app can reopen the same Wi-Fi route and target IP with the iOS NX Wind Pro compatibility handshake. This switch is skipped if compatibility is already active, the dashboard explicitly refuses, the user stops or the first frame has been written. The saved mode, SSID and vehicle settings stay unchanged.

All NIU Wi-Fi model presets request a **60 FPS source** by default. The 2025 NX Pro, FX Pro, NXT Ultra and FXT Ultra default to compatible Wi-Fi on iOS and phone hotspot on Android, with 60 FPS output and fixed 6 Mbps with model-specific startup and heartbeat settings. Saved custom values and unmodified legacy stock migration are handled separately; a custom 15 FPS / 1 Mbps value is not blanket-rewritten. U3 Pro 2026 uses **480×192**. You can still enter a custom size. Its fresh selection uses instrument Wi-Fi with 60 FPS, 6 Mbps, 60 FPS source and 2 s GOP.

### Standalone navigation

Apple Maps can keep a recent, matching route preview visible as a labeled fallback while loading the first navigation snapshot. The initial request has up to 10 seconds. Failed requests retry automatically. A stale position is labeled and pauses live guidance. A route diagram remains available when no map is usable.

Speed, turn and arrival panels follow the map theme, with dark text on white by day and white text on navy at night. Alternate routes use outlined sky-blue dashes. Compare addresses and straight-line distances before choosing a destination. The optional motorcycle plate is stored encrypted on this device and can be cleared. Sending it to AMap for motorcycle routing and rerouting requires separate consent, which resets on edits. The slider above Map weather adjusts preview and navigation panel transparency. It defaults to 34% and is saved locally.

### NIU custom projection profiles and cross-platform config files

- The 车型预设 page shows a dedicated **小牛投屏** section above **小牛 Wi-Fi 投屏**, using the NXT Hyper vehicle icon for the add row and all saved custom rows. It offers **自定义** (create/naming copy of the current effective NIU Wi-Fi settings and select it immediately, so later parameter edits write back to the same profile) and multiple saved custom rows with name, resolution/FPS/bitrate connection-mode summary and checkmark. Swipe left or long-press a custom row for **分享 / 编辑名称 / 删除**; deletion asks for confirmation. These actions are disabled while projecting, waiting for network or casting independently, matching the existing lock rules.
- If a built-in vehicle profile is selected, the first real manual parameter change and save automatically creates one custom profile named “original model name 自定义” (duplicates get a numeric suffix) and moves the checkmark to it; built-in configuration and its saved advanced/margin settings are not overwritten. Later edits update only that same custom profile. Selecting the same value, cancelling, initialization, reloading, runtime status/preview updates, account recommendations and global/per-vehicle Wi-Fi auto-match do not create profiles. Each custom profile is stored locally with its own UUID; multiple profiles for the same model are supported.
- Tapping a custom row restores its complete saved effective settings, underlying model identity/protocol policy and explicit connection mode without touching independent system/network credentials, Wi-Fi preset bindings, hotspot passwords or other models' bindings, and never starts projection or initiates a network connection. Selecting a built-in row restores the built-in profile and clears the custom checkmark without changing saved custom copies. Deleting the selected custom safely falls back to its corresponding built-in profile; deleting another row keeps the current selection.
- **Share** writes a real `.cwprofile` file and presents the system share/save-to-Files sheet with an iPad popover anchor. **Import from file** at the top of the model list uses the native document picker, caps input at 64 KiB, validates strictly, then shows an editable name and model/mode/parameter preview for confirmation before adding and selecting a new local profile. Blank names are rejected; duplicate names get a numeric suffix and existing profiles are never overwritten. Corrupt data, missing/unknown fields, wrong types (booleans reject integers), unsupported format/version or out-of-range values are rejected with a reason and leave state unchanged. Import never opens a network connection and preserves local network bindings, credentials and private permission settings.
- The fixed JSON root has `format = carwithin.niu.preset`, `version = 1`, and exactly these keys/types: `format, version, name, model, mode, width, height, fps, sourceFps, quality, mbps, gop, fragmented, fragmentDelayMs, autoRefreshMs, afterMotion, sps, packet, crc16, strict, heartbeat, heartbeatInterval, heartbeatTimeout, idleHeartbeat, mergeKeyframe, compatibility, adaptive, watchdog, staticSeconds, style, glow, encoding, delayEnabled, delayTenths`. `model` is one of `nxtHyper / nxWindPro2026 / nxHyper / nxPro2025 / fxPro2025 / nxtUltra / fxtUltra / u3Pro / generic`; `mode` is `instrument / p2p / hotspot / joined`; `style` is `breathe / water / dim / black`; `quality 0...4`; `mbps 0 (auto) or 1...6`; `gop 1/2/3/5`; `sourceFps 0/30/60`; `fps 0 (auto) or the app's supported standard rates`; `packet 0 countdown / 1 timestamp-offset / 2 timestamp-countdown`; `delayTenths 1...20`. Advanced fields still carry complete valid values when disabled. The shared whitelist excludes SSID, passwords, IP, Bluetooth data, vehicle/account credentials, VIN, service keys, location, permissions and global options; local records may additionally retain safe platform-only fields such as the underlying built-in preset, aspect compensation, reply logging and NX direct startup policy. Both ends validate the same fixed fixture; `compatibility` represents the corresponding platform's compatibility switch, and unsupported cross-platform combinations keep explicit values for review rather than silently changing protocol or connection mode.

### Wi-Fi Direct (P2P) compatibility connection (NX Wind Pro 2026 / NX Hyper)

- The compatibility connection switch controls the P2P handshake and framing per model. On iOS, NX Wind Pro 2026 defaults to P2P compatibility. NX Hyper 2024 defaults to dashboard Wi-Fi.
- Handshake reuses `05/09` → 350 ms → `05/07` without waiting for `06/07`; an explicit valid refusal/occupied status still stops writes immediately with no automatic retry. Legacy NX timestamp/CRC policies, forced BLE flows or stale presets cannot override it.
- Wire framing is standard countdown: 4096-byte fragments, `03 05` + six `00` bytes + 3-byte full-frame length + 2-byte countdown + data + `00 00 96`. Disabling compatibility restores the legacy P2P timestamp countdown/CRC16 and NX startup policy.
- All NIU Wi-Fi Direct (P2P) sessions send a heartbeat every 2 s after the first frame and disconnect after 30 s without a valid reply. Strict start still requires an acknowledgment before video. Adaptive fragment pacing (default on) maps `<8 / <16 / <24 / <32 / other KiB` to `0.5 / 1 / 2 / 4 / 6 ms`, with the user's fragment delay as the lower bound; disabling uses the saved fixed delay.
- The link watchdog (default on) arms only after the first frame is written and resets per connection: 20 s without data outside P2P, fresh source within 2 s but over 4 s without successful write, or pending TCP bytes over 96 KiB for over 3 s safely trigger reconnect. Active delay adds a timeout allowance. Explicit refusal handling and legacy policies remain intact.
- The **Advanced Projection Options** page under Settings shows the current scope and supports all four NIU Wi-Fi modes without forcing P2P compatibility; editing is locked while running/waiting/in a session and changes take effect on next start. New features default off and BMS composition stays enabled:
  - **Static dynamic refresh**: off (default) / 5 / 8 / 10 / 15 / 20 / 25 / 30 s; breathe, water, dim or black effect; independent white glow ring default off. Breathe/water continuously refresh at a 10 Hz time phase once real stillness reaches the selected seconds (no redraw of the same phase; 10 Hz when the frame-rate cap allows): brightness follows a 5 s ±3% cycle, water follows an 8 s circular orbit, and the ring is a soft white radial glow on the opposite orbit (alpha 0.06→0, radius 0.55 of the short side, no fixed stroke), drawn only for breathe/water. Dim applies a 0.12 dark overlay; black sends a single frame then immediately restores the original image with a forced keyframe; neither draws a ring. While static effects are configured (including waiting for stillness), periodic soft refresh is suppressed so the 3 s timer cannot reset stillness detection. Motion exits immediately and requests a keyframe; active delay pauses auto-refresh and effects; disconnect/switch clears state. Real encoded output (including BMS) and original orientation/aspect are preserved; off causes no extra frames or memory.
  - **1.5.44 encoding strategy** (default off): matches SPS level 2.2/3.0 by macroblocks and frame rate; uses a 60 s long GOP during animation to suppress large IDRs and forces a keyframe when motion returns or the original image is restored; does not affect other outputs.
  - **Active delay** (default off, 0.1–2.0 s in 0.1 steps, default 0.5 s): delays real frames and warns about navigation/input lag; bounded monotonic queue buffers compressed frames, preserves strict order, never blocks source/stop threads, clears on disconnect/switch, and pauses periodic/motion refresh and static effects while delaying. Applies to CarPlay, independent maps and ride dashboards.
  - **Background location keep-alive (legacy per-vehicle P2P)** (default off): retained for compatibility, only used in NIU P2P compatible sessions. The global switch lives in Settings > Background & PiP; the two are independent but share the location component and permissions. See the global section below.
  - **Auto use current Wi-Fi (per-vehicle P2P)** (default off): retains the legacy per-vehicle logic; only matches an already saved preset with the same current SSID that belongs to this vehicle's history and binds it to the P2P independent key; never reads system passwords or touches phone hotspot/legacy instrument Wi-Fi/joined network bindings. It is independent of the global “Auto-match current Wi-Fi” switch at the very bottom of the Wi-Fi Presets page.

### Global convenience settings

- **Global “Auto-match current Wi-Fi”**: at the very bottom of the Wi-Fi Presets page, shown with or without saved presets, persisted default off, independent of model, P2P and the legacy per-vehicle switch. When enabled, on page appearance, returning to foreground, toggling it on and before a suitable start, it exactly matches the real current SSID against existing app Wi-Fi presets and updates only the global preset selection/display for launch; passwords come only from the app Keychain. It applies to standard presets and instrument Wi-Fi, not just P2P; it never auto-connects, creates networks, changes connection modes or overwrites phone hotspot, Wi-Fi Direct (P2P) independent bindings or other per-vehicle manual bindings. Reading the real SSID requires location permission and precise location; no permission, no match, running/editing/switching states or stale async results keep the original selection. The legacy Advanced Projection Options > Auto use current Wi-Fi (per-vehicle P2P) remains independent.
- **Manual “Use current Wi-Fi”**: in the same bottom section. If the current SSID is already saved, it selects that preset and loads a password only from the app Keychain (if present); if not saved, it prefills only the name in the add-edit page. It never automatically saves passwords or presets, and never reads system Wi-Fi passwords; backing out without entering credentials does not save a preset.
- **Global “Background location keep-alive”**: enabled by default for every model under Settings > Background & PiP. Existing opt-outs are preserved. The first projection requests location access as needed. With Always authorization, it runs during projection and keeps low-accuracy location updates for background survival, not limited to NIU P2P; it releases immediately on stop, disable or revoked permission. It is used only for keep-alive and never stores, records or uploads coordinates/tracks; it does not replace existing map location or change background audio, PiP or the legacy per-vehicle P2P option. Real platform limits: iOS may deny/revoke Always permission, throttle background work or suspend the app; enabling it does not guarantee the connection never drops. Denial or downgrade automatically disables the option with a notice.
- The usage guide remains available in Settings without a startup prompt.
- **Fullscreen exit button fade**: the fullscreen “Exit fullscreen” button fades to 0.3 opacity over 0.3 s after 5 s idle and remains tappable; touching the picture immediately restores opacity 1 over 0.18 s and resets the 5 s timer, and tapping the faded button still exits. Original touch forwarding, gestures, rotation, safe-area layout and accessibility labels are preserved; the timer is cleared on exit, stop or deinit.

### BMS overlay and display-area bounds

- The existing real BMS overlay switch, position and size are reused in the actual NIU CarPlay/CarLife stream and all independent map/ride-dashboard/screen-share streams, composed into the encoded frames without duplicate overlays or fabricated readings. With no valid reading the existing waiting/hidden behavior applies; turning it off removes the card. BMS readings still depend on actual BMS access; background operation keeps existing authorization, keep-alive and system-permission flows and enables no new permission-gated options by default.
- NX Wind Pro defaults to a 32 px top margin and NX Hyper to 48 px only when the source canvas can still retain the original 320 px minimum area. U3 Pro defaults to full screen (its 480×192 source canvas upscales to 960×384 without deducting another 48 px). The global `DisplayViewArea.rect` rule stays unchanged, existing margins and legacy keys are respected, and model-scoped margins do not leak across models.
- These compatibility flows, BMS composition and new defaults still need vehicle verification. Android scope and platform differences are noted above.
- The log page offers an optional default export folder (disabled by default; manual redacted export only to the user-selected folder, falling back to the system share sheet if stale/unwritable, never auto-uploaded). The usage guide entry stays in Settings and never auto-opens. Convenience Wi-Fi actions reuse existing pages without changing phone-hotspot or P2P defaults.

| Connection setting | Behavior |
| --- | --- |
| Navigation start confirmation | Dashboard Wi-Fi starts immediately by default. Phone hotspot waits up to 5 seconds for the dashboard to confirm each start attempt. |
| Periodic heartbeat | Optional for dashboard Wi-Fi. Phone hotspot only sends an optional idle heartbeat after more than 3 seconds without writes. |
| Heartbeat interval | Dashboard Wi-Fi supports 1, 2, 3 or 5 seconds. |
| Heartbeat timeout | Dashboard Wi-Fi supports off, 10, 15 or 30 seconds. Phone hotspot monitors incoming `06/09` replies with an 8-second timeout when enabled. |
| Dashboard reply log | The four 2025 phone hotspot profiles disable reply logging and outgoing heartbeats by default. |

If the dashboard accepts navigation but stays blank, check the video dimensions first, then try another packet format. A Wi-Fi acknowledgment does not establish a Bluetooth vehicle session.

### Video and packet settings

The four standard sizes are 800×336, 800×480, 480×192 and 1024×600. Standard profiles request **H.264 at 60 FPS and 6 Mbps**. The NX Wind Pro and NX Hyper P2P compatibility defaults also use a 60 FPS source, 1 s GOP for Wind Pro or 2 s for NX Hyper, adaptive fragment floor 1 ms, 3 s auto-refresh, optional refresh after large motion and stall reconnect. Actual performance depends on source frames, hardware, Wi-Fi and dashboard firmware. Existing saved values are retained. Select the profile again to apply its defaults before customizing.

**Map cadence (2–6 FPS)** uses speed while the app is in the foreground with an existing location grant. It schedules frames every 500 ms when speed is unavailable.

Select **Dynamic (10–60 FPS)** and restart projection. The app reduces the target rate when the picture stays still and raises it during sustained changes. With the source rate set to **Auto**, the app requests 30 FPS for fixed output up to 30 FPS and 60 FPS for higher or dynamic output.

| Independent control | Options |
| --- | --- |
| Output frame rate | 10, 13, 15, 20, 30, 40, 50 or 60 FPS, Map cadence (2–6 FPS), or Dynamic (10–60 FPS) |
| Bitrate | Fixed 1–6 Mbps or automatic. Quality affects automatic mode only. |
| Restart projection | After independent projection stops, Android verifies the P2P group again. If the dashboard stays connected, start projection directly. If the link is lost, scan and select it again. Disconnect the dashboard first to change devices. |
| Top margin | Adjust independently under Display Area. Maps and ride dashboards adapt to the visible area without changing the encoded resolution. Android applies margins immediately, including screen mirroring. Phone previews of maps and dashboards show only the usable content. The inline CarPlay preview on iOS also omits app-added padding. On iOS, restart the independent map or ride dashboard to apply changes. NX Wind Pro defaults to a 32 px top margin and NX Hyper to 48 px only when the original 320 px minimum fits; U3 Pro and other models default to full screen. Margins are saved per model without leaking to other models. |
| Keyframe interval | 1, 2, 3 or 5 seconds (default still 1 s; compatibility models stay at 2 s), wired through settings, persistence, measured snapshots, real encoding and send layers. A refresh can trigger a keyframe sooner. |
| H.264 level | Auto keeps the encoder's declaration. Manual 2.2, 3.0, 3.1, 3.2, 4.0 or 4.2 changes only the SPS level declaration. Decoder capabilities stay the same. |
| Packet format | Countdown, timestamp with byte offset, or timestamp with countdown |
| Fragment checksum | Countdown supports CRC16 or `00 00`. Timestamp with byte offset omits the checksum. Timestamp with countdown always uses CRC16. |

Dashboard Wi-Fi uses countdown fragments and zero checksums by default. Select CRC16 in the fragment settings if required. Strict start, periodic and idle heartbeats, timeout detection, reply logging and compatibility mode are off by default. Compatibility mode temporarily restores the legacy handshake, zero checksums and disabled heartbeats. Editing a transport parameter exits compatibility mode.

The default dashboard handshake sends `05/09`, waits 350 ms and sends `05/07`. Strict start sends only `05/07` and waits for `06/07`. An explicit refusal stops startup in either mode.

**Former 2025 NX experimental profile** users can select 800×480 with timestamp and byte offset. The original trial used 15 FPS and 1 Mbps. All three formats carry up to 4096 bytes of video per fragment.

Both platforms offer per-fragment writes, an adjustable delay of 0–100 ms, scheduled refresh, refresh after large changes, manual refresh and TCP reconnection. For a stalled picture, try a manual refresh first. For stutter, try 30 FPS while keeping the other controls unchanged. If the TCP connection works but the screen stays blank, check the size and packet format.

## NIU Bluetooth

- In 蓝牙预设, NIU Link devices appear first. Verify the device identifier before saving a preset. The app can try to connect before Bluetooth projection. The preset remains accessible with Wi-Fi output selected.
- In 蓝牙输出设置, adjust dimensions, the image limit (1024–9216 bytes), first and subsequent JPEG quality, pacing, fragment size and acknowledgment groups. Duplicate frames can be skipped. The negotiated MTU and dashboard replies affect throughput.
- Width and height each range from 64 to 1024 pixels. Quality ranges from 1% to 100%. The default interval is 300 ms and the setting accepts 0–60000 ms. A zero interval still waits for a full acknowledgment. The maximum fragment size is 64–501 bytes and each group has 1–30 fragments. 按片数调整间隔 adds 100 ms for 7–8 fragments or 200 ms for more than 8.
- 自适应传输 is off by default. A retransmission or a confirmation taking at least 900 ms reduces the subsequent JPEG byte budget and quality and adds a delay. Three consecutive replies within 500 ms without retransmission start gradual recovery. First frames, forced refreshes and single images retain the configured starting quality. The app uses confirmed bytes and transfer time to adjust the budget within your limit.
- The Bluetooth card reports confirmed FPS, average confirmation latency, effective KiB/s, fragment retry percentage and target size. The display refresh rate can differ. After a failed speed transition the app limits the verification retry to one, continuing at the original speed only if confirmed.
- 有限自动重连 is off by default. After an unexpected disconnect during continuous transfer, the app can retry the bound dashboard up to three times and renew authorization. Stopping manually, changing profiles or denying authorization ends recovery. Android screen capture needs fresh user consent.
- Use 测试发送一张图片 to encode the NXT Hyper sample with the current settings without starting CarPlay or CarLife. Review the preview before sending. Actual transfer requires an authorized image channel. Continuous projection converts local frames to JPEG, checks transfer replies and retransmits missing fragments.
- Open 诊断与实验 → 蓝牙连接与调试 for connection and authorization details. The app recognizes protocols 10, 20 and 21. Image transfer needs a compatible business module. Protocol 21 network setup alone does not enable image transfer. Automatic speed changes require status reads, switching and verification support.
- For stutter, reduce the byte limit or subsequent JPEG quality one at a time. If the sample fails, check authorization, image channel readiness and the first transfer acknowledgment.

## Diagnostics

- Open Settings → 诊断与实验 → 日志 → 导出完整日志 on either platform. The export includes app and Bluetooth diagnostics. Check it for private information before sharing.
- Basic logs use up to 512 KiB. Debug mode keeps up to four daily files of 4 MiB each. Connection and key Bluetooth events remain on the device across restarts. Up to 16,384 detailed Bluetooth events stay in process memory. Clearing local history leaves previously exported files intact.
- Record the time, dashboard firmware, output size, packet format and checksum. Keep private vehicle identifiers and keys out of reports.

## Build from source

For a local build, open `TDSCarKit.xcodeproj` on macOS with Xcode or open `android/` in Android Studio with JDK 21 and Android SDK 37. See the [iOS build and signing guide in Chinese](README.md#从源码构建), [Android guide](android/README.en.md), [upstream guide](README.upstream.en.md) and [NIU changelog](CHANGELOG-NIU.md).

## Credits and license

Thanks to [xmz28](https://github.com/xmz28/CarWithin) for CarWithin, [DestroyerNo18](https://github.com/DestroyerNo18/Carwithin-NX2026pro5inch) for the NX Wind Pro 5-inch implementation (commit `8a24d92` referenced for the new compatibility flow; this repository does not claim vehicle verification from it), and [SakanaToT](https://github.com/SakanaToT/Carwithin-NX2025pro5inch) for the timestamp and offset format.

Thanks to [Wilsonpan0505](https://github.com/Wilsonpan0505) for sharing [CarWithin X NIU](https://github.com/Wilsonpan0505/carwithin-niu-wilsonpansys), including phone hotspot provisioning, dashboard startup and shutdown, and test results for the 2025 FX Pro and NXT Ultra.

Thanks to [riczs2022](https://github.com/riczs2022) for sharing the [CarWithNIU-U3Pro](https://github.com/riczs2022/CarWithNIU-U3Pro) source and test notes. They helped us compare how NIU dashboards acknowledge navigation requests, handle heartbeats and reassemble video frames.

Thanks to [BaesTheorem/niu-kqi](https://github.com/BaesTheorem/niu-kqi) (MIT) for the NIU KQi/Link BLE credential retrieval and two-step AES-128-ECB + MD5 handshake that this fork ports. Only the protocol and read-only credential retrieval are reused; no vehicle control commands are included.

This unofficial community fork is distributed under [AGPL-3.0](LICENSE). See the [third-party notices](THIRD_PARTY_NOTICES.txt) and [disclaimer](DISCLAIMER.md). Test while parked. Incompatible settings may cause corruption, a blank screen, overheating or a dashboard restart. Use only devices and software you are authorized to use.
