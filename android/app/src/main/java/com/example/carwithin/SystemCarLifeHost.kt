package com.example.carwithin

import android.app.Activity
import android.content.ComponentName
import android.content.Intent
import android.widget.Toast

/**
 * Generic system CarLife+ fallback for ROMs that expose a system CarLife connection page
 * without a dedicated brand host (or with an engine package we only detect, not launch).
 */
internal object SystemCarLifeHost {
    val CANDIDATE_PACKAGES: List<String> = listOf(
        "com.baidu.carlife.vivo",
        "com.baidu.carlife.xiaomi",
        "com.baidu.carlife.oppo",
        "com.samsung.android.smartcarlink",
        "com.vivo.car.networking",
        "com.hihonor.auto",
    )

    fun prompt(): String = NiuLoc.pick(
        "请打开手机系统 CarLife+ 的无线连接页，点击开始连接，再返回 CarWithin",
        "Open your phone's system CarLife+ wireless connection page, tap Start Connection, then return to CarWithin.",
    )

    fun launch(activity: Activity, log: (String) -> Unit) {
        val opened = openKnownPage(activity) || CANDIDATE_PACKAGES.any { openLaunchIntent(activity, it) }
        if (opened) {
            log(NiuLoc.pick(
                "已尝试打开系统 CarLife+，请进入无线连接页并点击开始连接",
                "Opened system CarLife+; open the wireless connection page and tap Start Connection",
            ))
        } else {
            log(NiuLoc.pick(
                "未找到可直接打开的系统 CarLife+ 页面，请手动打开无线连接页",
                "No exported system CarLife+ page could be opened; open the wireless connection page manually",
            ))
        }
        NiuToast.makeText(activity, prompt(), Toast.LENGTH_LONG).show()
    }

    private fun openKnownPage(activity: Activity): Boolean {
        fun component(packageName: String, className: String): Boolean = tryStart(
            activity,
            Intent().setComponent(ComponentName(packageName, className)),
        )
        fun action(packageName: String, action: String): Boolean = tryStart(
            activity,
            Intent(action).setPackage(packageName),
        )
        return component(
            SamsungCarLifeHost.PACKAGE_NAME,
            "com.samsung.android.carlink.setting.activity.carlife.CarLifeConnectCarActivity",
        ) ||
            component(
                SamsungCarLifeHost.SMART_PACKAGE_NAME,
                "com.samsung.android.smartcarlink.setting.activity.carlife.CarLifeConnectCarActivity",
            ) ||
            action("com.vivo.carlauncher", "vivo.carlauncher.intent.action.CARLIFE_WLAN") ||
            component("com.vivo.carlauncher", "com.vivo.connectguide.activity.connect.CarLifeWlanConnectActivity") ||
            action("com.hihonor.auto", "com.hihonor.auto.action.CAR_LIFE_MANAGER_VIEW")
    }

    private fun openLaunchIntent(activity: Activity, packageName: String): Boolean {
        val intent = runCatching { activity.packageManager.getLaunchIntentForPackage(packageName) }.getOrNull()
            ?: return false
        return tryStart(activity, intent)
    }

    private fun tryStart(activity: Activity, intent: Intent): Boolean =
        runCatching { activity.startActivity(intent) }.isSuccess
}
