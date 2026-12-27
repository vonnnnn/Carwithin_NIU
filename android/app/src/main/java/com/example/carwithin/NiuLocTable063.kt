package com.example.carwithin

internal object NiuLocTable063 {
    val entries: Map<String, String> = hashMapOf(
        "未启动投屏：尚未选择小牛车型" to "Projection not started: no NIU model selected",
        "未启动投屏：没有可用的仪表路由（{1}）" to "Projection not started: no dashboard route available ({1})",
        "未启动投屏：当前热点与所选仪表热点不一致" to
            "Projection not started: current hotspot does not match the selected dashboard hotspot",
        "未启动投屏：仪表网络信息不可用（接口 {1}）" to
            "Projection not started: dashboard network information unavailable (interface {1})",
        "未启动投屏：仪表网络地址不匹配（接口 {1}）" to
            "Projection not started: dashboard network address does not match (interface {1})",
        "未启动投屏：500RR 默认路由不匹配（接口 {1}）" to
            "Projection not started: 500RR default route does not match (interface {1})",
        "未启动投屏：本机接口不可用（{1} 不存在或地址不匹配）" to
            "Projection not started: local interface unavailable ({1} missing or address mismatch)",
        "未启动投屏：热点路由与当前仪表地址不一致" to
            "Projection not started: hotspot route does not match the current dashboard address",
        "未启动小牛投屏：手机热点接口不可用（{1} 未就绪或本机地址不匹配）" to
            "NIU projection not started: phone hotspot interface unavailable ({1} not ready or local address mismatch)",
        "手机热点接口已变化或已关闭，未启动仪表投屏；请确认手机热点仍开启后重试" to
            "Phone hotspot interface changed or closed; dashboard projection not started. Confirm the hotspot is still on and retry",
        "未启动小牛投屏：手机热点路由复核失败（没有确认的仪表地址或配网会话已失效）" to
            "NIU projection not started: phone hotspot route check failed (no confirmed dashboard address or provisioning session expired)",
        "未启动小牛投屏：手机热点路由重解析失败（{1}）" to
            "NIU projection not started: phone hotspot route re-resolution failed ({1})",
        "手机热点路由已重新确认（接口 {1}）" to "Phone hotspot route re-confirmed (interface {1})",
        "手机热点路由已更新（接口 {1}）" to "Phone hotspot route updated (interface {1})",
        "未启动投屏：车辆导航未就绪或未关联当前仪表" to
            "Projection not started: vehicle navigation not ready or current dashboard not linked",
        "未启动投屏：已有仪表投屏会话" to "Projection not started: a dashboard projection session already exists",
        "未启动投屏：当前没有 CarLife 画面源" to "Projection not started: no CarLife video source available",
        "未启动投屏：当前车型缺少投屏参数预设" to
            "Projection not started: no projection parameter preset for the current model",
        "未启动投屏：仪表地址与所选预设不一致" to
            "Projection not started: dashboard address does not match the selected preset",
        "未启动投屏：{1}" to "Projection not started: {1}",
        "未启动投屏：未选择仪表蓝牙设备" to "Projection not started: no dashboard Bluetooth device selected",
        "投屏配置" to "Projection Configuration",
        "编辑协议配置" to "Edit protocol configuration",
        "协议 {1}" to "Protocol {1}",
        "自动 → {1}" to "Auto → {1}",
        "按设备摘要、关联机型和协议 v{1} 分别保存；保存后下一次启动连续投屏生效。" to
            "Saved per device digest, associated model, and protocol v{1}; takes effect on the next continuous projection start.",
        "请先在「蓝牙预设」选择或保存蓝牙设备，再调整蓝牙 20/21 投屏配置。" to
            "Select or save a Bluetooth device in “Bluetooth Presets” before adjusting Bluetooth 20/21 projection settings.",
        "按当前蓝牙设备、车型和协议分别保存在本机；修改后下一次启动连续投屏或单张测试生效。" to
            "Saved on this device per current Bluetooth device, model, and protocol; changes take effect on the next continuous projection start or single-image test.",
        "按车型和蓝牙协议保存；设备未单独覆盖时使用车型默认。设备级覆盖在「蓝牙输出设置 → 投屏配置 → 蓝牙 20/21」中修改。" to
            "Saved per model and Bluetooth protocol; model defaults apply when the device has no separate override. Device overrides are edited under Bluetooth Output Settings → Projection Configuration → Bluetooth 20/21.",
        "仅在本机保存备注和关联机型；投屏方式在「蓝牙输出设置 → 投屏配置」中修改；不会改变当前车型预设、自动连接选择或车辆绑定。" to
            "Only the local note and associated model are saved here; projection settings are edited under Bluetooth Output Settings → Projection Configuration. The current model preset, auto-connect choice, and vehicle binding are unchanged.",
        "仪表热点（AP）直连" to "Dashboard hotspot (AP) only",
        "退出三阳原厂应用投屏，保持仪表手机互联页打开。用仪表二维码读取密码，在系统 Wi-Fi 加入自己的 SmartWF- 热点，返回确认当前热点。" to "Stop casting from the SYM app. Keep the dashboard connection page open, scan its QR code for the password, join your SmartWF- hotspot in system Wi-Fi settings, then return to confirm.",
        "打开仪表互联页，在系统 Wi-Fi 加入自己的 SmartWF- 仪表热点。返回连接设置，确认使用当前热点，再启动本机 CarLife。" to "Open the dashboard connection page and join your SmartWF- hotspot in system Wi-Fi settings. Confirm the hotspot in Connection Settings, then start local CarLife.",
        "退出 MotoFUN，在仪表打开手机互联页。首次扫描 P2P 仪表，选择自己的 EASYCONN_5G- 设备。连上后再启动 CarLife。" to "Quit MotoFUN and open phone connectivity on the dashboard. Scan for P2P dashboards and select your EASYCONN_5G- device. Start CarLife once connected.",
        "结束光阳原厂应用投屏，打开仪表手机互联页，核对仪表显示的设备名和手机上的连接。" to "Stop casting from the KYMCO app, open phone connectivity on the dashboard and check that your phone is connected to the displayed device.",
        "力刻 戈壁250 5G 手机互联（实验）" to "Likemoto Gobi 250 5G Phone Link (Experimental)",
        "光阳 H150（25 款，实验）" to "KYMCO H150 2025 (Experimental)",
        "三阳 巡弋 250 26 款 7 寸（实验）" to "SYM Cruisym 250 2026 7-inch (Experimental)",
        "三阳 哈士奇 150 26 款（实验）" to "SYM Husky 150 2026 (Experimental)",
        "光阳" to "KYMCO",
        "三阳" to "SYM",
        "力刻" to "Likemoto",
        "从屏幕右侧边缘向左滑，打开全屏菜单" to "Swipe left from the right edge for the full-screen menu",
        "在首页自动连接已记住的戈壁仪表，收到应答后启动 CarLife。" to "On Home, reconnect to the saved Gobi dashboard and start CarLife when it responds.",
        "自动连接仪表 {1}" to "Auto-connect to dashboard {1}",
        "已记住的 P2P 仪表" to "Saved P2P dashboard",
        "记住密码，下次启动 CarLife 时连接" to "Remember the password and connect next time CarLife starts",
        "通过系统弹窗申请仪表本地网络。部分手机会切换 Wi-Fi，停止投屏时将释放此连接。" to "Allow the dashboard network in the system dialog. Your phone may switch Wi-Fi networks. The connection is released when projection stops.",
        "仪表热点连接已改变，请重新确认" to "Dashboard hotspot changed. Confirm it again.",
        "仪表热点地址已改变，请重新连接" to "Dashboard address changed. Reconnect to the hotspot.",
        "热点与当前车型预设的配网信息不匹配" to "This hotspot does not match the selected model preset.",
        "仪表解码输入超时，保留连接并重建解码器" to "Dashboard decoder input timed out. Rebuilding the decoder while keeping the connection.",
        "仪表解码重建后仍未出画" to "No video after the dashboard decoder restarted",
        "仪表解码重建后已出画" to "Dashboard video restored after decoder restart",
        "Android 光阳 H150 实车适配、OPPO Car+ 画布与全屏菜单" to "Android KYMCO H150 vehicle testing, OPPO Car+ canvas and full-screen menu",
        "Android 力刻戈壁 250 仪表适配与实车验证" to "Android Likemoto Gobi 250 dashboard support and vehicle testing",
        "三阳哈士奇 150 车型适配与二维码配网参考" to "SYM Husky 150 support and QR setup reference",
        "Android 三阳巡弋 250 七寸仪表适配与实车验证" to "Android SYM Cruisym 250 7-inch support and vehicle testing",
        "极核 AE3／AE3i 五寸档位、协议验证与 Android 握手修复" to "ZEEHO AE3/AE3i 5-inch profiles, protocol validation and Android handshake fix",
    )
}
