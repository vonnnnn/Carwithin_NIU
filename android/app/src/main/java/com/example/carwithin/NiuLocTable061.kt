package com.example.carwithin

internal object NiuLocTable061 {
    val entries: Map<String, String> = hashMapOf(
        "使用系统 Wi-Fi 已加入的小牛仪表热点；留空时优先使用当前 Wi-Fi 网关，其次使用 192.168.1.1。" to
            "Uses the NIU dashboard hotspot already joined in system Wi-Fi; when blank, the current Wi-Fi gateway is preferred, then 192.168.1.1 is used.",
        "默认仪表 Wi-Fi：手机先连接 NIU Link+ 仪表热点；可复用已绑定预设，手填 IPv4 优先，留空时优先使用当前 Wi-Fi 网关，其次使用 192.168.1.1。" to
            "Default Dashboard Wi-Fi: phone connects to NIU Link+ dashboard hotspot first; bound presets reusable, manual IPv4 takes priority, and when blank the current Wi-Fi gateway is preferred, then 192.168.1.1 is used.",
        "仪表 Wi-Fi 目标 IPv4（留空优先使用当前 Wi-Fi 网关）" to
            "Dashboard Wi-Fi target IPv4 (blank prefers current Wi-Fi gateway)",
        "仪表 IP 地址格式无效，请填写 IPv4 地址或留空使用当前 Wi-Fi 网关。" to
            "Invalid dashboard IP format; enter an IPv4 address or leave blank to use the current Wi-Fi gateway.",
    )
}
