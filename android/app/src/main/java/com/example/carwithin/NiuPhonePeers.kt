package com.example.carwithin

import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.nio.channels.SelectionKey
import java.nio.channels.Selector
import java.nio.channels.SocketChannel

/** One user-started phone-hotspot attempt. TCP availability is not a navigation ACK. */
internal class NiuPhonePeers(
    val link: NiuSubnetInterface,
    private val history: NiuIpv4?,
    private val readAddress: ((Long) -> NiuIpv4?)? = null,
) {
    var discoveryDeadline: Long = 0L
    private val attempted = mutableSetOf<NiuIpv4>()
    private val pending = ArrayDeque<NiuIpv4>()

    fun recheck(retryAt: Long, stopped: java.util.function.BooleanSupplier): Inet4Address? {
        val read = readAddress ?: return null
        fun active() = !stopped.asBoolean && !Thread.currentThread().isInterrupted &&
            System.nanoTime() < retryAt && current()
        if (!active()) return null
        val timeout = minOf(1_500L, (retryAt - System.nanoTime()) / 1_000_000L)
        if (timeout <= 0L) return null
        val fresh = runCatching { read(timeout) }.getOrNull() ?: return null
        return fresh.takeIf { active() && it in addresses() }?.toInet4Address()
    }

    fun addresses(): List<NiuIpv4> {
        val local = link.local.value
        val first = local ushr 24
        if (link.prefixLength !in 8..30 || !(first == 10 || local ushr 16 == 0xc0a8 ||
                local ushr 20 == 0xac1)) return emptyList()
        // Only this private hotspot, bounded to the local /24 or its smaller subnet.
        val mask = -1 shl (32 - maxOf(24, link.prefixLength))
        val base = local and mask
        return (1 until mask.inv()).map { NiuIpv4(base or it) }.filter { it != link.local }
    }

    private fun current() = runCatching {
        val nic = NetworkInterface.getByName(link.name)
        nic != null && nic.isUp && nic.interfaceAddresses.any {
            it.address == link.local.toInet4Address() && it.networkPrefixLength.toInt() == link.prefixLength
        }
    }.getOrDefault(false)

    fun next(previous: Inet4Address?, deadline: Long, stopped: java.util.function.BooleanSupplier): Inet4Address? {
        previous?.let { attempted += NiuIpv4.of(it) }
        fun active() = !stopped.asBoolean && !Thread.currentThread().isInterrupted && System.nanoTime() < deadline
        if (!active() || !current()) return null
        val hosts = addresses()
        if (history != null && history in hosts && attempted.add(history)) return history.toInet4Address()
        val local = link.local.toInet4Address()
        val checked = mutableSetOf<NiuIpv4>()
        if (hosts.isEmpty()) return null
        while (active()) {
            while (pending.isNotEmpty()) {
                val address = pending.removeFirst()
                if (attempted.add(address)) return address.toInet4Address()
            }
            // Connect only to the projection service. No credentials, control frames or video here.
            for (batch in hosts.filterNot { it in attempted || it in checked }.chunked(16)) {
                if (!active() || !current()) return null
                val open = mutableListOf<SocketChannel>()
                try {
                    Selector.open().use { selector ->
                        for (host in batch) {
                            if (!active()) return null
                            runCatching {
                                val socket = SocketChannel.open()
                                open.add(socket)
                                socket.configureBlocking(false)
                                socket.socket().bind(InetSocketAddress(local, 0))
                                if (socket.connect(InetSocketAddress(host.toInet4Address(), NiuProtocol.PORT))) {
                                    pending.add(host)
                                } else socket.register(selector, SelectionKey.OP_CONNECT, host)
                            }
                        }
                        val until = minOf(deadline, System.nanoTime() + 250_000_000L)
                        while (active() && selector.keys().isNotEmpty() && System.nanoTime() < until) {
                            selector.select(50)
                            val keys = selector.selectedKeys().iterator()
                            while (keys.hasNext()) {
                                val key = keys.next()
                                keys.remove()
                                val ch = key.channel() as SocketChannel
                                if (runCatching { ch.finishConnect() }.getOrDefault(false)) pending.add(key.attachment() as NiuIpv4)
                                key.cancel()
                            }
                        }
                    }
                } finally {
                    open.forEach { runCatching { it.close() } }
                }
                checked.addAll(batch)
                if (pending.isNotEmpty()) break
            }
            if (pending.isEmpty()) {
                // DHCP and the dashboard service can come up after the first pass.
                checked.clear()
                repeat(8) {
                    if (!active()) return null
                    try { Thread.sleep(50) } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                        return null
                    }
                }
            }
        }
        return null
    }
}
