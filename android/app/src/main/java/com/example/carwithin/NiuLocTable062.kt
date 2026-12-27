package com.example.carwithin

internal object NiuLocTable062 {
    val entries: Map<String, String> = hashMapOf(
        "导出普通日志" to "Export standard log",
        "确认导出" to "Export",
        "请注意！完整日志可能包含但不限于账号、密码、令牌、热点名称等敏感信息，请不要将其发布在公开频道。否则有信息泄露风险。常规问题请使用普通日志。" to
            "Warning! The full log may contain sensitive information including, but not limited to, accounts, passwords, tokens, and hotspot names. Do not publish it in public channels, or information may leak. Use the standard log for regular issues.",
        "已导出普通日志（UTF-8）" to "Standard log exported (UTF-8)",
        "已导出到默认目录（完整日志，UTF-8）" to "Exported to default folder (full log, UTF-8)",
        "已导出到默认目录（普通日志，UTF-8）" to "Exported to default folder (standard log, UTF-8)",
        "将清空连接记录、蓝牙记录以及原始收发记录，保留已导出文件。" to
            "Connection records, Bluetooth records, and raw packet traces will be cleared; exported files are kept.",
        "已清空本机日志和收发记录" to "Local logs and packet traces cleared",
        "复制本次连接（最近 {1} 条）和蓝牙日志。导出普通日志另含本机历史，切后台或重启后保留；普通日志最多 512 KB，调试日志按天存储，最多 4 份、每份 4 MB。导出完整日志额外保存原始蓝牙与网络收发数据（HEX，最多约 4 MB），可能包含账号、密码、令牌、热点名称等敏感信息，请仅在私密环境查看和分享。" to
            "Copies this connection (latest {1} entries) and Bluetooth log. Exporting the standard log also includes local history, retained after backgrounding or restart; normal log max 512 KB, debug logs stored daily, up to 4 files of 4 MB each. Exporting the full log additionally saves raw Bluetooth and network transmit/receive data (HEX, up to about 4 MB), which may contain sensitive information such as accounts, passwords, tokens, or hotspot names; review only in private.",
        "在「设置 → 诊断与实验」打开调试模式。重现问题后，进入「日志」点「导出普通日志」。" to
            "Enable debug mode in “Settings → Diagnostics & Experiments”. After reproducing, go to “Logs” and tap “Export Standard Log”.",
        "使用小牛导航提示" to "Use NIU navigation prompts",
        "直行" to "Straight",
        "左转" to "Turn left",
        "右转" to "Turn right",
        "左前方" to "Slight left",
        "右前方" to "Slight right",
        "左后方" to "Sharp left / rear left",
        "右后方" to "Sharp right / rear right",
        "掉头" to "U-turn",
        "到达途经点" to "Arrive at waypoint",
        "进入环岛" to "Enter roundabout",
        "驶出环岛" to "Exit roundabout",
        "到达服务区" to "Arrive at service area",
        "到达收费站" to "Arrive at toll station",
        "到达目的地" to "Arrive at destination",
        "进入隧道" to "Enter tunnel",
        "通过人行横道" to "Cross crosswalk",
        "继续直行" to "Continue straight",
        "环岛左转" to "Turn left at roundabout",
        "环岛右转" to "Turn right at roundabout",
        "环岛直行" to "Go straight at roundabout",
        "环岛掉头" to "Make a U-turn at roundabout",
        "右转掉头" to "Turn right and make a U-turn",
        "已到达" to "Arrived",
        "未知" to "Unknown",
        "3. 导出普通日志" to "3. Export standard log",
        "进入「诊断与实验 → 日志」，点「导出普通日志」保存文件；蓝牙与网络原始收发可点「导出完整日志」。导出后可关闭调试模式。" to
            "Go to “Diagnostics & Experiments → Logs”, tap “Export Standard Log” to save. Use “Export Full Log” for raw Bluetooth and network traffic. You can turn off debug mode after export.",
    )
}
