package com.example.carwithin

import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SamsungCarLifeHostTest {
    private val samsungPackage = SamsungCarLifeHost.PACKAGE_NAME
    private val adapterPackage = SamsungCarLifeHost.ADAPTER_PACKAGE_NAME
    private val samsung = LocalCarLifeHost.SAMSUNG

    @Test
    fun samsungDeviceDetectionMatchesManufacturerOrBrandIgnoringCase() {
        assertTrue(SamsungCarLifeHost.isSamsungDevice("samsung", "samsung"))
        assertTrue(SamsungCarLifeHost.isSamsungDevice("SAMSUNG", "unknown"))
        assertTrue(SamsungCarLifeHost.isSamsungDevice("unknown", "Samsung"))
        assertFalse(SamsungCarLifeHost.isSamsungDevice("OnePlus", "OnePlus"))
        assertFalse(SamsungCarLifeHost.isSamsungDevice(null, null))
    }

    @Test
    fun enabledSamsungHostIsAvailableOnSamsungDeviceWithoutBaiduOrAdapter() {
        val packages = setOf(samsungPackage)
        val hosts = LocalCarLifeHost.installed(
            hasPackage = packages::contains,
            isSamsungDevice = true,
            hasEnabledPackage = packages::contains,
        )
        assertEquals(listOf(samsung), hosts)
        assertEquals(samsung, LocalCarLifeHost.resolve(null, hosts))
    }

    @Test
    fun disabledOrMissingSamsungHostIsNotAvailable() {
        val installed = setOf(samsungPackage)
        val disabled = LocalCarLifeHost.installed(
            hasPackage = installed::contains,
            isSamsungDevice = true,
            hasEnabledPackage = { false },
        )
        assertEquals(emptyList<LocalCarLifeHost>(), disabled)
        assertNull(LocalCarLifeHost.resolve(null, disabled))

        val missing = LocalCarLifeHost.installed(
            hasPackage = { false },
            isSamsungDevice = true,
            hasEnabledPackage = { false },
        )
        assertEquals(emptyList<LocalCarLifeHost>(), missing)
    }

    @Test
    fun samsungAdapterAloneIsNotLaunchableAndDoesNotDuplicateHost() {
        val onlyAdapter = setOf(adapterPackage)
        assertEquals(emptyList<LocalCarLifeHost>(), LocalCarLifeHost.installed(
            hasPackage = onlyAdapter::contains,
            isSamsungDevice = true,
            hasEnabledPackage = onlyAdapter::contains,
        ))
        val adapterWithBaidu = setOf(adapterPackage, "com.baidu.carlife")
        assertEquals(listOf(LocalCarLifeHost.BAIDU_CARLIFE), LocalCarLifeHost.installed(
            hasPackage = adapterWithBaidu::contains,
            isSamsungDevice = true,
            hasEnabledPackage = adapterWithBaidu::contains,
        ))
        val withHost = setOf(samsungPackage, adapterPackage)
        val hosts = LocalCarLifeHost.installed(
            hasPackage = withHost::contains,
            isSamsungDevice = true,
            hasEnabledPackage = withHost::contains,
        )
        assertEquals(listOf(samsung), hosts)
        assertFalse(LocalCarLifeHost.BAIDU_CARLIFE in hosts)
    }

    @Test
    fun samsungAutoSelectionKeepsStandaloneBaiduSelectableAndRespectsPreferredHost() {
        val packages = setOf(samsungPackage, "com.baidu.carlife")
        val hosts = LocalCarLifeHost.installed(
            hasPackage = packages::contains,
            isSamsungDevice = true,
            hasEnabledPackage = packages::contains,
        )
        assertEquals(listOf(samsung, LocalCarLifeHost.BAIDU_CARLIFE), hosts)
        assertEquals(samsung, LocalCarLifeHost.resolve(null, hosts))
        assertEquals(LocalCarLifeHost.BAIDU_CARLIFE, LocalCarLifeHost.resolve(LocalCarLifeHost.BAIDU_CARLIFE, hosts))
        assertEquals(samsung, LocalCarLifeHost.resolve(samsung, hosts))

        val baiduOnly = LocalCarLifeHost.installed(
            hasPackage = setOf("com.baidu.carlife")::contains,
            isSamsungDevice = true,
            hasEnabledPackage = { false },
        )
        assertEquals(LocalCarLifeHost.BAIDU_CARLIFE, LocalCarLifeHost.resolve(samsung, baiduOnly))
    }

    @Test
    fun nonSamsungDevicesKeepExistingHostsAndPriorities() {
        val packages = setOf(
            "com.oplus.ocar", "com.miui.carlink", "com.vivo.carlauncher", "com.baidu.carlife.vivo",
            "com.baidu.carlife", "com.hihonor.auto", samsungPackage, adapterPackage,
        )
        val hosts = LocalCarLifeHost.installed(
            hasPackage = packages::contains,
            isSamsungDevice = false,
            hasEnabledPackage = packages::contains,
        )
        assertEquals(
            listOf(
                LocalCarLifeHost.OPPO, LocalCarLifeHost.XIAOMI, LocalCarLifeHost.VIVO_JOVI,
                LocalCarLifeHost.BAIDU_CARLIFE, LocalCarLifeHost.HONOR,
            ),
            hosts,
        )
        assertFalse(samsung in hosts)
        assertEquals(LocalCarLifeHost.OPPO, LocalCarLifeHost.resolve(null, hosts))
        assertEquals(LocalCarLifeHost.XIAOMI, LocalCarLifeHost.resolve(LocalCarLifeHost.XIAOMI, hosts))
        assertNull(LocalCarLifeHost.resolve(null, hosts.filter { it == LocalCarLifeHost.HONOR }))

        val samsungOnly = LocalCarLifeHost.installed(
            hasPackage = setOf(samsungPackage)::contains,
            isSamsungDevice = false,
            hasEnabledPackage = { true },
        )
        assertEquals(emptyList<LocalCarLifeHost>(), samsungOnly)
    }

    @Test
    fun smartCarlinkPackageAlsoEnablesSamsungHost() {
        val smart = SamsungCarLifeHost.SMART_PACKAGE_NAME
        val hosts = LocalCarLifeHost.installed(
            hasPackage = setOf(smart)::contains,
            isSamsungDevice = true,
            hasEnabledPackage = { it == smart },
        )
        assertEquals(listOf(samsung), hosts)
        val nonSamsung = LocalCarLifeHost.installed(
            hasPackage = setOf(smart)::contains,
            isSamsungDevice = false,
            hasEnabledPackage = { it == smart },
        )
        assertFalse(samsung in nonSamsung)
    }

    @Test
    fun samsungHostKeepsHonorExplicitOnlySemantics() {
        val packages = setOf(samsungPackage, "com.hihonor.auto", "com.baidu.carlife.honor")
        val hosts = LocalCarLifeHost.installed(
            hasPackage = packages::contains,
            isSamsungDevice = true,
            hasEnabledPackage = { it == samsungPackage },
        )
        assertEquals(listOf(samsung, LocalCarLifeHost.HONOR), hosts)
        assertEquals(samsung, LocalCarLifeHost.resolve(null, hosts))
        assertEquals(LocalCarLifeHost.HONOR, LocalCarLifeHost.resolve(LocalCarLifeHost.HONOR, hosts))
        assertEquals(samsung, LocalCarLifeHost.resolve(LocalCarLifeHost.HONOR, listOf(samsung)))
    }

    @Test
    fun samsungLaunchEntriesFollowRequiredOrder() {
        assertEquals(
            listOf(
                "com.samsung.android.carlink.setting.activity.carlife.CarLifeConnectCarActivity",
                "com.samsung.android.carlink.connection.activity.CarLinkWirelessConnectActivity",
                "com.samsung.android.carlink.setting.activity.CarConnectSettingActivity",
            ),
            SamsungCarLifeHost.ENTRY_ORDER.mapNotNull { it.activityName },
        )
        assertEquals(
            listOf(
                SamsungCarLifeHost.Entry.CONNECT,
                SamsungCarLifeHost.Entry.WIRELESS,
                SamsungCarLifeHost.Entry.CONNECT_SETTINGS,
                SamsungCarLifeHost.Entry.MAIN,
                SamsungCarLifeHost.Entry.SMART_MAIN,
            ),
            SamsungCarLifeHost.ENTRY_ORDER,
        )
        assertNull(SamsungCarLifeHost.Entry.MAIN.activityName)
        assertNull(SamsungCarLifeHost.Entry.SMART_MAIN.activityName)
    }

    @Test
    fun samsungLaunchUsesFirstOpenableEntryInOrder() {
        val attempted = mutableListOf<SamsungCarLifeHost.Entry>()
        val opened = SamsungCarLifeHost.launchFirst(
            entries = SamsungCarLifeHost.ENTRY_ORDER,
            canOpen = { it != SamsungCarLifeHost.Entry.CONNECT },
            open = {
                attempted += it
                true
            },
        )
        assertEquals(SamsungCarLifeHost.Entry.WIRELESS, opened)
        assertEquals(listOf(SamsungCarLifeHost.Entry.WIRELESS), attempted)
    }

    @Test
    fun samsungLaunchFallsBackWhenEntryFailsOrThrows() {
        val checked = mutableListOf<SamsungCarLifeHost.Entry>()
        val attempted = mutableListOf<SamsungCarLifeHost.Entry>()
        val opened = SamsungCarLifeHost.launchFirst(
            entries = SamsungCarLifeHost.ENTRY_ORDER,
            canOpen = {
                checked += it
                if (it == SamsungCarLifeHost.Entry.CONNECT) throw SecurityException("not exported")
                true
            },
            open = {
                attempted += it
                if (it == SamsungCarLifeHost.Entry.WIRELESS) false else true
            },
        )
        assertEquals(SamsungCarLifeHost.Entry.CONNECT_SETTINGS, opened)
        assertEquals(
            listOf(
                SamsungCarLifeHost.Entry.CONNECT,
                SamsungCarLifeHost.Entry.WIRELESS,
                SamsungCarLifeHost.Entry.CONNECT_SETTINGS,
            ),
            checked,
        )
        assertEquals(
            listOf(SamsungCarLifeHost.Entry.WIRELESS, SamsungCarLifeHost.Entry.CONNECT_SETTINGS),
            attempted,
        )
    }

    @Test
    fun samsungLaunchReturnsNullWhenAllEntriesFail() {
        val attempted = mutableListOf<SamsungCarLifeHost.Entry>()
        val opened = SamsungCarLifeHost.launchFirst(
            entries = SamsungCarLifeHost.ENTRY_ORDER,
            canOpen = { true },
            open = {
                attempted += it
                throw IllegalStateException("cannot open")
            },
        )
        assertNull(opened)
        assertEquals(SamsungCarLifeHost.ENTRY_ORDER, attempted)
        assertNull(SamsungCarLifeHost.launchFirst(
            entries = SamsungCarLifeHost.ENTRY_ORDER,
            canOpen = { false },
            open = { error("must not start unavailable entry") },
        ))
    }

    @Test
    fun samsungHostUsesProtocol41Traits() {
        assertEquals(1, samsung.protocolMinor)
        assertTrue(samsung.defersChannels)
        assertTrue(samsung.officialDeviceInfo)
    }

    @Test
    fun samsungTitleAndPromptsFollowLanguage() {
        val previous = Locale.getDefault()
        try {
            Locale.setDefault(Locale.SIMPLIFIED_CHINESE)
            assertEquals("三星车联（实验）", samsung.title)
            assertTrue(SamsungCarLifeHost.openedPrompt().contains("百度 CarLife+"))
            assertTrue(SamsungCarLifeHost.manualPrompt().contains("手动打开"))

            Locale.setDefault(Locale.US)
            assertEquals("Samsung CarLink (Experimental)", samsung.title)
            assertTrue(SamsungCarLifeHost.openedPrompt().contains("Baidu CarLife+"))
            assertTrue(SamsungCarLifeHost.manualPrompt().contains("manually"))
        } finally {
            Locale.setDefault(previous)
        }
    }
}
