package com.example.carwithin

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Email
import androidx.compose.runtime.Composable

internal const val niuUsageNotes = "请停车操作。按年款和屏幕尺寸选择车型，改装车以实际安装的仪表为准。"
internal const val niuDashboardGuide = "打开仪表热点，在系统 Wi-Fi 中加入该网络。回到「Wi-Fi 预设」选择同名网络，无需登录小牛账号或连接蓝牙。U3 Pro 默认画面为 480×192。"

internal fun niuGuideRequiresBle(ble: Boolean, mode: NiuConnectionMode?) =
    ble || mode == NiuConnectionMode.PHONE_HOTSPOT

@Composable
internal fun NiuUsageGuide(
    model: String, rawModel: Boolean = false, ble: Boolean, firstUse: Boolean, mode: NiuConnectionMode?, dashboardAP: Boolean, editable: Boolean,
    openModels: () -> Unit, openAccount: () -> Unit, openBle: () -> Unit, openWifi: () -> Unit,
) {
    val hotspot = mode == NiuConnectionMode.PHONE_HOTSPOT
    val bluetooth = dashboardAP || niuGuideRequiresBle(ble, mode)
    val connection = when {
        firstUse -> ""
        ble -> " · 蓝牙投屏"
        dashboardAP -> " · 兼容 Wi-Fi"
        mode == NiuConnectionMode.DASHBOARD_WIFI -> " · 仪表 Wi-Fi"
        mode == null -> ""
        else -> " · " + mode.title
    }
    Group("一键配置") {
        Setting(NiuQuickSetupWand, IconBlue, "可选快速方式",
            subtitle = "在「设置 → 一键配置」完成首次配置，不影响下方手动步骤。请停车操作：登录小牛账号并选车，多车时确认本次投屏的车辆；若找到本车唯一且有效的关联配置，可直接复用。")
        Rule()
        Setting(SettingsSymbols.ShieldCheck, IconTeal, "按提示连接并保存",
            subtitle = "首次配置按推荐和实际网络确认方式，再按提示连接仪表，保存并应用。可点已完成步骤返回修改，保存后回首页手动开始投屏。下方为手动配置，完成一键配置后无需再做一遍。")
    }
    Group("1. 确认车型") {
        Setting(SettingsSymbols.Cube, IconBlue, "车型预设", model, enabled = editable,
            rawDetail = rawModel, subtitle = niuUsageNotes, onClick = openModels)
    }
    val showPairing = firstUse || bluetooth
    Group(NiuLoc.tr("2. 连接仪表") + connection) {
        if (showPairing) {
            NiuPairingGuide(editable, openAccount, openBle)
            Rule()
        }
        when {
            firstUse -> Setting(SettingsSymbols.Wifi, IconTeal, "按车型选择连接方式",
                subtitle = "仪表 Wi-Fi 和 Wi-Fi 直连可跳过账号和蓝牙步骤。兼容 Wi-Fi 和手机 Wi-Fi 需要蓝牙配网。选好车型后，回这里查看对应步骤。")
            ble -> Setting(SettingsSymbols.ShieldCheck, IconTeal, "启动时自动授权",
                subtitle = "回首页开始投屏，App 会连接并授权所选仪表。蓝牙传图无需开启手机热点；魔术轮可在「设置 → 车把按键」开关、反转或抓取。")
            dashboardAP -> Setting(SettingsSymbols.Wifi, IconTeal, "设置兼容 Wi-Fi", enabled = editable,
                subtitle = "在「Wi-Fi 预设」选择「兼容 Wi-Fi」并保存。回首页启动投屏时，应用会自动请求开启仪表热点。首次使用请按提示绑定网络。",
                onClick = openWifi)
            hotspot -> {
                Setting(SettingsSymbols.PhoneHotspot, IconTeal, "设置${NiuConnectionMode.PHONE_HOTSPOT.title}", enabled = editable,
                    subtitle = "在「Wi-Fi 预设」选择应用临时热点或系统热点。使用系统热点时，先开启热点并核对名称和密码。开始投屏时会通过蓝牙自动配网。",
                    onClick = openWifi)
                Rule()
                Setting(SettingsSymbols.Wifi, IconTeal, "使用另一部手机的热点",
                    subtitle = "让手机先加入外部热点，再选对应的 Wi-Fi 预设，让仪表加入同一网络。")
            }
            mode == NiuConnectionMode.WIFI_DIRECT_P2P -> Setting(SettingsSymbols.Wifi, IconTeal,
                "使用 Wi-Fi 直连", enabled = editable, subtitle = "打开手机 Wi-Fi，在「Wi-Fi 预设」选择 Wi-Fi 直连，允许附近设备权限，搜索并选择自己的仪表。", onClick = openWifi)
            mode == NiuConnectionMode.CONFIGURED_NETWORK -> Setting(SettingsSymbols.Router, IconTeal,
                "使用已配置网络", enabled = editable, subtitle = "让手机和仪表加入同一网络，在「Wi-Fi 预设」核对仪表 IP。", onClick = openWifi)
            else -> Setting(SettingsSymbols.Wifi, IconBlue, "加入仪表 Wi-Fi", enabled = editable,
                subtitle = niuDashboardGuide, onClick = openWifi)
        }
    }
    Group("3. 回首页选择画面") {
        Setting(SettingsSymbols.Car, IconBlue, "本机 CarLife",
            subtitle = "在「小牛独立投屏来源」选 CarLife，启动本机 CarLife，按系统提示完成授权。")
        Rule()
        if (ble) {
            Setting(SettingsSymbols.Layers, IconGreen, "独立地图",
                subtitle = "选「地图」，打开设置预览路线，再点「开始投屏」。无需启动 CarLife。")
        } else {
            Setting(SettingsSymbols.Layers, IconGreen, "地图与仪表",
                subtitle = "选「地图」或「仪表」，打开设置预览画面，再点「开始投屏」。这两种来源无需启动 CarLife。")
            Rule()
            Setting(SettingsSymbols.Monitor, IconPurple, "手机画面",
                subtitle = "选「投屏」，开始投屏后按系统提示选择要共享的 App 或整个屏幕，并允许录制。")
        }
    }
    if (!showPairing) {
        Group("账号与蓝牙（可选）") { NiuPairingGuide(editable, openAccount, openBle) }
    }
    Group("常见问题") {
        Setting(SettingsSymbols.Antenna, IconOrange, "找不到仪表",
            subtitle = if (bluetooth || firstUse) "核对账号里的车辆和蓝牙预设，允许附近设备访问。打开「蓝牙预设 → 编辑蓝牙」扫描并选择自己的仪表，断开其他手机连接后重试。"
                else "确认仪表已开启投屏，检查 Wi-Fi 连接和附近设备权限，再重新连接。")
        Rule()
        Setting(SettingsSymbols.RotateCcw, IconOrange, "已连接但没有画面",
            subtitle = "先点「刷新画面」。若地图能显示，只有 CarLife 卡住，请重新启动本机 CarLife 并检查系统授权。")
        Rule()
        Setting(SettingsSymbols.Document, IconGray, "导出日志",
            subtitle = "在「设置 → 诊断与实验」打开调试模式。重现问题后，进入「日志」点「导出普通日志」。")
    }
}

@Composable
private fun NiuPairingGuide(editable: Boolean, openAccount: () -> Unit, openBle: () -> Unit) {
    Setting(SettingsSymbols.Account, IconIndigo, "登录小牛账号", enabled = editable,
        subtitle = "选择账号区域，输入账号和密码，点「登录并获取车辆」。有多辆车时，选中本次投屏的车辆。",
        onClick = openAccount)
    Rule()
    Setting(SettingsSymbols.Antenna, IconBlue, "连接蓝牙", enabled = editable,
        subtitle = "打开仪表和手机蓝牙，在「蓝牙预设」点「编辑蓝牙」打开蓝牙管理，扫描、保存并选择自己的仪表。",
        onClick = openBle)
}

@Composable
internal fun FeedbackGuide(
    openDiagnostics: () -> Unit,
    openLogs: () -> Unit,
    openBluetooth: () -> Unit,
    openWifi: () -> Unit,
    openIssues: () -> Unit,
    newIssue: () -> Unit,
    contactAuthor: () -> Unit,
) {
    Group("无法连接、断连、黑屏或卡顿") {
        Setting(SettingsSymbols.Stethoscope, IconOrange, "1. 开启调试模式",
            subtitle = "在「设置 → 诊断与实验」打开「调试模式」。问题刚发生时，先按第 3 步保存现有日志。", onClick = openDiagnostics)
        Rule()
        Setting(SettingsSymbols.Clock, IconBlue, "2. 重现问题",
            subtitle = "停车后重新连接并开始投屏，记下出问题的时间、操作步骤和屏幕提示。")
        Rule()
        Setting(SettingsSymbols.Document, IconTeal, "3. 导出普通日志",
            subtitle = "进入「诊断与实验 → 日志」，点「导出普通日志」保存文件；蓝牙与网络原始收发可点「导出完整日志」。导出后可关闭调试模式。", onClick = openLogs)
    }
    Group("申请车型适配") {
        Setting(SettingsSymbols.Car, IconIndigo, "提供仪表信息",
            subtitle = "写明车型、年款、仪表尺寸、固件版本和官方 App 能否投屏。普通故障无需抓包。")
        Rule()
        Setting(SettingsSymbols.Antenna, IconBlue, "蓝牙 HCI 抓包",
            subtitle = "安卓步骤 · 蓝牙连接、配网和图片投屏", onClick = openBluetooth)
        Rule()
        Setting(SettingsSymbols.Wifi, IconGreen, "Wi-Fi 抓包",
            subtitle = "安卓步骤 · 仪表入网后的投屏通信", onClick = openWifi)
    }
    Group("问题/建议通过 GitHub Issues 反馈") {
        Setting(SettingsSymbols.Phone, IconBlue, "描述问题或建议",
            subtitle = "附上手机型号、系统版本、App 版本和提交号、投屏方式、预期和实际表现。功能建议可直接提交。")
        Rule()
        Setting(SettingsSymbols.ShieldCheck, IconOrange, "公开前检查隐私",
            subtitle = "只附脱敏日志和截图，遮住账号、车架号、SN、设备地址、位置、热点名称、密码和令牌。原始抓包和系统报告请勿公开。")
        Rule()
        Setting(SettingsSymbols.Book, IconGray, "查看已有 Issue", external = true, onClick = openIssues)
        Rule()
        Setting(SettingsSymbols.ShareTriangle, IconBlue, "新建 Issue", external = true, onClick = newIssue)
    }
    Group("仅适配新车型/抓包文件反馈") {
        Setting(Icons.Outlined.Email, IconBlue, "联系作者", subtitle = SUPPORT_EMAIL, onClick = contactAuthor)
    }
}

@Composable
internal fun BluetoothCaptureGuide() {
    Group("安卓 · 申请车型适配") {
        Setting(SettingsSymbols.Phone, IconIndigo, "1. 打开开发者选项",
            subtitle = "在「设置 → 关于手机」连续点击「版本号」7 次。部分手机的版本号在「软件信息」里。")
        Rule()
        Setting(SettingsSymbols.Antenna, IconBlue, "2. 开启蓝牙 HCI 日志",
            subtitle = "在「开发者选项」搜索并开启「蓝牙 HCI 信息收集日志」，再关闭并重新打开蓝牙。")
        Rule()
        Setting(SettingsSymbols.Car, IconGreen, "3. 记录一次投屏",
            subtitle = "停车后只连接自己的仪表。用官方 App 从连接到开始投屏，出画后停止，记下各步时间。失败时记录卡在哪一步。")
        Rule()
        Setting(SettingsSymbols.Document, IconTeal, "4. 保存错误报告",
            subtitle = "在「开发者选项」点「提交错误报告」，如可选则选「完整报告」。等通知提示完成，将 ZIP 保存到本机。")
        Rule()
        Setting(SettingsSymbols.Sliders, IconOrange, "5. 关闭日志并查找文件",
            subtitle = "关闭蓝牙 HCI 日志，重启蓝牙。解压 ZIP 搜索 btsnoop_hci.log。部分系统不提供该文件，反馈时说明即可。")
    }
    Group("提交前") {
        Setting(SettingsSymbols.ShieldCheck, IconOrange, "原始文件仅保存在本机",
            subtitle = "在 Issue 中说明已抓包，和维护者确认安全的传递方式。请勿公开上传抓包、完整报告或分享链接。")
    }
}

@Composable
internal fun WifiCaptureGuide(getPcap: () -> Unit) {
    Group("安卓 · 申请车型适配") {
        Setting(SettingsSymbols.ShareTriangle, IconBlue, "获取 PCAPdroid", external = true, onClick = getPcap)
        Rule()
        Setting(SettingsSymbols.Sliders, IconIndigo, "1. 仅选择投屏应用",
            subtitle = "打开 PCAPdroid，在「应用过滤器」中只选用于投屏的官方 App，导出方式选「PCAP 文件」。")
        Rule()
        Setting(SettingsSymbols.Wifi, IconTeal, "2. 开始抓包",
            subtitle = "连接仪表前点开始，允许本地 VPN。无需安装证书或解密流量。")
        Rule()
        Setting(SettingsSymbols.Monitor, IconGreen, "3. 记录一次投屏",
            subtitle = "停车后用官方 App 连接自己的仪表，开始投屏。出画几秒后停止投屏，记下连接方式和各步时间。")
        Rule()
        Setting(SettingsSymbols.Document, IconBlue, "4. 停止并保存",
            subtitle = "回到 PCAPdroid 停止抓包，在保存位置查找 .pcap 文件，通常在「下载 → PCAPdroid」。")
        Rule()
        Setting(SettingsSymbols.Router, IconOrange, "未抓到仪表流量",
            subtitle = "本地 VPN 可能影响连接，部分局域网流量也可能绕过 VPN。停止抓包后复测，在 Issue 中说明差异。")
    }
    Group("提交前") {
        Setting(SettingsSymbols.ShieldCheck, IconOrange, "原始文件仅保存在本机",
            subtitle = "在 Issue 中说明已抓包，和维护者确认安全的传递方式。请勿公开上传抓包、完整报告或分享链接。")
    }
}
