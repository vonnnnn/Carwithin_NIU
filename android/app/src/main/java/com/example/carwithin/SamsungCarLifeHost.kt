package com.example.carwithin

import android.app.Activity
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.widget.Toast

// Samsung CarLink (com.samsung.android.carlink) on Samsung phones.
// Some builds install the legacy smartcarlink package instead of carlink.
// Entries are tried in order and must be enabled, exported and permitted for this app.
internal object SamsungCarLifeHost {
    const val PACKAGE_NAME = "com.samsung.android.carlink"
    const val SMART_PACKAGE_NAME = "com.samsung.android.smartcarlink"
    const val ADAPTER_PACKAGE_NAME = "com.baidu.carlife.samsung"

    enum class Entry(val packageName: String, val activityName: String?) {
        CONNECT(PACKAGE_NAME, "com.samsung.android.carlink.setting.activity.carlife.CarLifeConnectCarActivity"),
        WIRELESS(PACKAGE_NAME, "com.samsung.android.carlink.connection.activity.CarLinkWirelessConnectActivity"),
        CONNECT_SETTINGS(PACKAGE_NAME, "com.samsung.android.carlink.setting.activity.CarConnectSettingActivity"),
        MAIN(PACKAGE_NAME, null),
        SMART_MAIN(SMART_PACKAGE_NAME, null),
    }

    val ENTRY_ORDER: List<Entry> = listOf(
        Entry.CONNECT,
        Entry.WIRELESS,
        Entry.CONNECT_SETTINGS,
        Entry.MAIN,
        Entry.SMART_MAIN,
    )

    fun isSamsungDevice(manufacturer: String?, brand: String?): Boolean =
        manufacturer.equals("samsung", ignoreCase = true) || brand.equals("samsung", ignoreCase = true)

    @Suppress("DEPRECATION")
    fun isPackageEnabled(activity: Activity, packageName: String): Boolean = runCatching {
        val info = activity.packageManager.getPackageInfo(packageName, PackageManager.MATCH_DISABLED_COMPONENTS)
        info.applicationInfo?.enabled == true
    }.getOrDefault(false)

    fun openedPrompt(): String = NiuLoc.pick(
        "已打开三星车联，请选择百度 CarLife+ 无线连接，再返回 CarWithin",
        "Samsung CarLink opened. Choose Baidu CarLife+ wireless connection, then return to CarWithin.",
    )

    fun manualPrompt(): String = NiuLoc.pick(
        "请手动打开三星车联设置，选择百度 CarLife+ 无线连接，再返回 CarWithin",
        "Open Samsung CarLink settings manually, choose Baidu CarLife+ wireless connection, then return to CarWithin.",
    )

    internal fun <T> launchFirst(entries: List<T>, canOpen: (T) -> Boolean, open: (T) -> Boolean): T? {
        for (entry in entries) {
            if (!runCatching { canOpen(entry) }.getOrDefault(false)) continue
            if (runCatching { open(entry) }.getOrDefault(false)) return entry
        }
        return null
    }

    fun launch(activity: Activity, log: (String) -> Unit) {
        logPackageState(activity, log, PACKAGE_NAME, "三星车联主包", "Samsung CarLink package")
        if (PACKAGE_NAME != SMART_PACKAGE_NAME) {
            logPackageState(activity, log, SMART_PACKAGE_NAME, "三星车联旧版主包", "Samsung CarLink legacy package")
        }

        val entries = ENTRY_ORDER.mapNotNull { entry -> intentFor(activity, entry)?.let { entry to it } }
        val opened = launchFirst(
            entries = entries,
            canOpen = { (_, intent) -> canStart(activity, intent) },
            open = { (_, intent) -> runCatching { activity.startActivity(intent) }.isSuccess },
        )
        if (opened != null) {
            val entry = opened.first
            val entryZh = when (entry) {
                Entry.CONNECT -> "CarLife 连接页"
                Entry.WIRELESS -> "无线连接页"
                Entry.CONNECT_SETTINGS -> "连接设置页"
                Entry.MAIN -> "主界面"
                Entry.SMART_MAIN -> "旧版主界面"
            }
            val entryEn = when (entry) {
                Entry.CONNECT -> "CarLife connection screen"
                Entry.WIRELESS -> "wireless connection screen"
                Entry.CONNECT_SETTINGS -> "connection settings screen"
                Entry.MAIN -> "main screen"
                Entry.SMART_MAIN -> "legacy main screen"
            }
            log(NiuLoc.pick("三星车联启动：已打开$entryZh", "Samsung CarLink launch: opened $entryEn"))
            NiuToast.makeText(activity, openedPrompt(), Toast.LENGTH_LONG).show()
        } else {
            log(NiuLoc.pick(
                "三星车联启动：未找到可对外启动的入口，请手动打开设置",
                "Samsung CarLink launch: no exported entry could be opened; open settings manually",
            ))
            NiuToast.makeText(activity, manualPrompt(), Toast.LENGTH_LONG).show()
        }
    }

    @Suppress("DEPRECATION")
    private fun logPackageState(
        activity: Activity,
        log: (String) -> Unit,
        packageName: String,
        labelZh: String,
        labelEn: String,
    ) {
        val info = runCatching {
            activity.packageManager.getPackageInfo(packageName, PackageManager.MATCH_DISABLED_COMPONENTS)
        }.getOrNull()
        val enabled = info?.applicationInfo?.enabled == true
        val version = info?.versionName?.takeIf { it.isNotBlank() }
        val stateZh = when {
            info == null -> "未安装"
            enabled -> "已启用"
            else -> "未启用"
        }
        val stateEn = when {
            info == null -> "not installed"
            enabled -> "enabled"
            else -> "disabled"
        }
        log(NiuLoc.pick(
            "$labelZh：$stateZh · 版本 ${version ?: "未知"}",
            "$labelEn: $stateEn · version ${version ?: "unknown"}",
        ))
    }

    private fun intentFor(activity: Activity, entry: Entry): Intent? = runCatching {
        if (entry.activityName != null) {
            Intent().setComponent(ComponentName(entry.packageName, entry.activityName))
        } else {
            val launch = activity.packageManager.getLaunchIntentForPackage(entry.packageName)
            launch?.takeIf { it.component?.packageName == entry.packageName }
        }
    }.getOrNull()

    @Suppress("DEPRECATION")
    private fun canStart(activity: Activity, intent: Intent): Boolean = runCatching {
        val component = intent.component ?: return@runCatching false
        val packageName = component.packageName
        if (!isPackageEnabled(activity, packageName)) return@runCatching false
        val info = activity.packageManager.getActivityInfo(component, PackageManager.MATCH_DISABLED_COMPONENTS)
        if (!info.enabled || !info.exported) return@runCatching false
        if (info.applicationInfo?.enabled != true) return@runCatching false
        if (info.packageName != packageName) return@runCatching false
        val permission = info.permission
        if (!permission.isNullOrEmpty() &&
            activity.checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED) return@runCatching false
        val resolved = activity.packageManager.resolveActivity(intent, 0)?.activityInfo
            ?: return@runCatching false
        resolved.packageName == packageName && resolved.name == component.className &&
            resolved.enabled && resolved.exported
    }.getOrDefault(false)
}
