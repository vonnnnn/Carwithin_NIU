package com.example.carwithin;

import org.junit.Test;

import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.OutputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;
import static org.junit.Assert.fail;

public class NiuConnectionTest {
    @Test public void phoneStatusWithNonzeroSequenceRequiresAValidChecksum() throws Exception {
        byte[] frame = reply(6, 9, 3, new byte[]{1}, true);
        NiuProtocol.Reply status = NiuProtocol.readFrame(new java.io.ByteArrayInputStream(frame), true);
        assertTrue(status.checksumValid);
        assertEquals(3, status.sequence);
        frame[frame.length - 2] ^= 1;
        assertFalse(NiuProtocol.readFrame(new java.io.ByteArrayInputStream(frame), true).checksumValid);
    }

    @Test public void shortStartAckIsScopedToPhoneHotspotAndRequiresValidCrc() throws Exception {
        byte[] ack = reply(6, 7, 0, new byte[0], true);
        NiuProtocol.Reply shortReply = NiuProtocol.readFrame(new java.io.ByteArrayInputStream(ack), true);
        assertTrue(shortReply.checksumValid);
        assertEquals(0, shortReply.payload.length);
        ack[ack.length - 2] ^= 1;
        assertFalse(NiuProtocol.readFrame(new java.io.ByteArrayInputStream(ack), true).checksumValid);
    }

    private static final NiuStreamOptions PHONE = new NiuStreamOptions(true, true, 0, 0, false, 2, 0,
            true, false, 3, 15, true, false, 30, false, false, false, false, false,
            false, false, false, 0, 0, 0, false, false, true, false);

    @Test public void phoneStopRequiresMatchingReplyOnOriginalSocket() throws Exception {
        java.util.concurrent.CountDownLatch confirmed = new java.util.concurrent.CountDownLatch(1);
        NiuStreamOptions options = PHONE;
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(6, 7, 1, new byte[0], true));
            out.flush();
            assertFrame(in, NiuProtocol.START); // one ACK for both requests
            assertFrame(in, NiuProtocol.STOP);
            out.write(reply(6, 8, 1, new byte[]{0}, true));
            out.write(reply(6, 8, 0, new byte[]{0}, false));
            out.flush();
            assertFalse(confirmed.await(60, java.util.concurrent.TimeUnit.MILLISECONDS));
            out.write(reply(6, 8, 0, new byte[]{0}, true));
            out.flush();
            assertTrue(confirmed.await(2, java.util.concurrent.TimeUnit.SECONDS));
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                    route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, options, port, 2000)) {
                connection.setReplyLogger(message -> {
                    if (message.contains("已收到 06/08")) confirmed.countDown();
                });
                connection.start();
            }
        });
    }

    @Test public void oversizedFrameWarningIsRateLimitedPerConnection() {
        NiuConnection.LargeFrameWarning gate = new NiuConnection.LargeFrameWarning();
        int limit = 32 * 1024;
        long window = TimeUnit.SECONDS.toNanos(10);
        assertFalse(gate.shouldLog(limit, 0));
        assertTrue(gate.shouldLog(limit + 1, 0));
        assertFalse(gate.shouldLog(limit + 1, window - 1));
        assertTrue(gate.shouldLog(limit + 1, window));
    }

    private static final NiuStreamOptions STRICT = new NiuStreamOptions(
        true, false, 0, 0, false, 1, 0,
        true, false, 2, 0, false, false, 30);

    @Test public void phoneDoubleStartWaitsAndPadsOnlyTheParameterPacket() throws Exception {
        checkDoubleStartVideo(PHONE);
    }

    private static NiuStreamOptions phoneHotspotCaptureOptions() {
        return new NiuStreamOptions(
            true, true, 0, 0, false, 3, 0,
            true, false, 3, 0, false, false, 30, true, true,
            false, false, false, false, false, false,
            0, 0, 0, false, false,
            true, false, false, new NiuFrameOptions(), false, true, true);
    }

    private static NiuStreamOptions nxtPhoneHotspotCaptureOptions() {
        return new NiuStreamOptions(
            true, true, 0, 0, false, 3, 0,
            true, false, 3, 0, false, false, 30, true, true,
            false, false, false, false, false, false,
            0, 0, 0, false, false,
            true, false, false, new NiuFrameOptions(), false, true, false);
    }

    @Test public void phoneHotspotCaptureStartsWithHandshakeTwoStartsAndSpsPpsOnce() throws Exception {
        byte[] config = {0,0,0,1,0x67,100,0,22,1,2,3,4,5,0,0,0,1,0x68,1,2,3,4};
        byte[] idr = new byte[5000];
        idr[3] = 1; idr[4] = 0x65;
        java.util.Arrays.fill(idr, 5, idr.length, (byte) 0x55);
        byte[] idr2 = new byte[4200];
        idr2[3] = 1; idr2[4] = 0x65;
        java.util.Arrays.fill(idr2, 5, idr2.length, (byte) 0x44);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(4000);
            // NX Hyper official phone-hotspot PCAP: 05/09 handshake, then two 05/07 starts ~427 ms apart.
            assertFrame(in, NiuProtocol.HANDSHAKE);
            long handshakeAt = System.nanoTime();
            assertFrame(in, NiuProtocol.START);
            long firstStart = System.nanoTime();
            long handshakeGap = firstStart - handshakeAt;
            assertTrue("first 05/07 waits ~2.45 s after 05/09, was " + handshakeGap / 1_000_000L + " ms",
                handshakeGap >= 2_200_000_000L && handshakeGap < 4_500_000_000L);
            out.write(reply(6, 7, 0, new byte[]{0}, true));
            out.flush();
            assertFrame(in, NiuProtocol.START);
            long secondStart = System.nanoTime();
            long gap = secondStart - firstStart;
            assertTrue("two 05/07 starts ~427 ms apart, was " + gap / 1_000_000L + " ms",
                gap >= 350_000_000L && gap < 1_000_000_000L);
            out.write(reply(6, 7, 0, new byte[]{0}, true));
            out.flush();
            byte[] configWire = readWireFrame(in);
            long firstPayload = System.nanoTime();
            assertTrue("first frame waits ~1.24 s after start", firstPayload - secondStart >= 1_100_000_000L);
            int timestamp = java.nio.ByteBuffer.wrap(configWire).getInt(7);
            assertEquals(30, java.nio.ByteBuffer.wrap(configWire).getInt(11));
            assertArrayEquals(NiuProtocol.timestampCountdownPackets(java.util.Arrays.copyOf(config, 30), timestamp).get(0), configWire);
            for (byte[] packet : NiuProtocol.timestampCountdownPackets(idr, timestamp)) assertFrame(in, packet);
            // A second IDR with unchanged SPS/PPS must not resend the parameter-set access unit.
            byte[] idr2Wire = readWireFrame(in);
            int timestamp2 = java.nio.ByteBuffer.wrap(idr2Wire).getInt(7);
            assertEquals(idr2.length, java.nio.ByteBuffer.wrap(idr2Wire).getInt(11));
            java.util.List<byte[]> idr2Packets = NiuProtocol.timestampCountdownPackets(idr2, timestamp2);
            assertArrayEquals(idr2Packets.get(0), idr2Wire);
            for (int i = 1; i < idr2Packets.size(); i++) assertFrame(in, idr2Packets.get(i));
            assertFrame(in, NiuProtocol.STOP);
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                    route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, phoneHotspotCaptureOptions(), port, 5000)) {
                assertTrue(connection.phoneHotspotCaptureConfiguredForTest());
                assertTrue(connection.startWithFirstFrame(Avc.join(config, idr)));
                connection.send(Avc.join(config, idr2));
            }
        });
    }

    @Test public void nxtHyperPhoneHotspotCaptureSendsTwoStartsWithoutHandshake() throws Exception {
        byte[] config = {0,0,0,1,0x67,100,0,22,1,2,3,4,5,0,0,0,1,0x68,1,2,3,4};
        byte[] idr = new byte[5000];
        idr[3] = 1; idr[4] = 0x65;
        java.util.Arrays.fill(idr, 5, idr.length, (byte) 0x55);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(4000);
            // NXT Hyper v20 official PCAP: no 05/09 handshake; two 05/07 starts ~236 ms apart.
            assertFrame(in, NiuProtocol.START);
            long firstStart = System.nanoTime();
            out.write(reply(6, 7, 0, new byte[]{0}, true));
            out.flush();
            assertFrame(in, NiuProtocol.START);
            long secondStart = System.nanoTime();
            long gap = secondStart - firstStart;
            assertTrue("two 05/07 starts ~236 ms apart, was " + gap / 1_000_000L + " ms",
                gap >= 150_000_000L && gap < 650_000_000L);
            out.write(reply(6, 7, 0, new byte[]{0}, true));
            out.flush();
            byte[] configWire = readWireFrame(in);
            int timestamp = java.nio.ByteBuffer.wrap(configWire).getInt(7);
            assertArrayEquals(NiuProtocol.timestampCountdownPackets(
                java.util.Arrays.copyOf(config, 30), timestamp).get(0), configWire);
            // Keep the peer open until the client finishes writing the entire keyframe.
            for (byte[] packet : NiuProtocol.timestampCountdownPackets(idr, timestamp)) assertFrame(in, packet);
            assertFrame(in, NiuProtocol.STOP);
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                    route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxtPhoneHotspotCaptureOptions(), port, 5000)) {
                assertTrue(connection.phoneHotspotCaptureConfiguredForTest());
                assertTrue(connection.startWithFirstFrame(Avc.join(config, idr)));
            }
        });
    }

    private static byte[] readWireFrame(DataInputStream in) throws IOException {
        byte[] header = new byte[4];
        in.readFully(header);
        int length = ((header[2] & 0xff) << 8) | (header[3] & 0xff);
        byte[] frame = new byte[4 + length];
        System.arraycopy(header, 0, frame, 0, 4);
        in.readFully(frame, 4, length);
        return frame;
    }

    static void checkDashboardRecovery(NiuStreamOptions options) throws Exception {
        java.util.concurrent.atomic.AtomicInteger checks = new java.util.concurrent.atomic.AtomicInteger();
        java.util.List<String> logs = new java.util.concurrent.CopyOnWriteArrayList<>();
        runPeers((route, port) -> {
            try (NiuConnection.Session session = new NiuConnection.Session(route,
                    NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, options, true, port, 900)) {
                session.current().setReplyLogger(logs::add);
                session.setDashboardRecovery((policy, stopped) -> {
                    assertTrue(policy.getRequireFreshStatus());
                    assertFalse(stopped.getAsBoolean());
                    checks.incrementAndGet();
                    return route;
                });
                session.prepareNetwork();
                assertTrue(session.current().ackReceivedForTest());
                assertEquals(1, checks.get());
                assertTrue(logs.toString(), logs.stream().anyMatch(line ->
                        line.contains("06/07 11B") && line.contains("序号异常 1")));
                session.cancel();
                session.cancel();
            }
        }, (socket, in, out) -> {
            socket.setSoTimeout(5000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(6, 7, 3, new byte[]{0}, true));
            assertFrame(in, NiuProtocol.START);
            assertEquals("no STOP on an unconfirmed startup", -1, in.read());
        }, (socket, in, out) -> {
            socket.setSoTimeout(5000);
            assertEquals(1, checks.get());
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(6, 7, 0, new byte[]{0}, true));
            assertFrame(in, NiuProtocol.START);
            assertFrame(in, NiuProtocol.STOP);
            assertEquals("explicit stop after recovery is sent only once", -1, in.read());
        });
    }

    static void checkDoubleStartVideo(NiuStreamOptions options) throws Exception {
        byte[] config = {0,0,0,1,0x67,100,0,31,1,2,3,4,5,0,0,0,1,0x68,1,2,3,4};
        byte[] idr = new byte[0x4535];
        idr[3] = 1;
        idr[4] = 0x65;
        java.util.Arrays.fill(idr, 5, idr.length, (byte) 0x55);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(4000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            long hello = System.nanoTime();
            assertFrame(in, NiuProtocol.START);
            long first = System.nanoTime();
            assertTrue(first - hello >= 900_000_000L);
            out.write(reply(6, 7, 0, new byte[]{0}, true));
            assertFrame(in, NiuProtocol.START);
            assertTrue(System.nanoTime() - first >= 370_000_000L);
            long second = System.nanoTime();
            out.write(reply(6, 7, 0, new byte[]{0}, true));
            for (byte[] expected : new byte[][]{ java.util.Arrays.copyOf(config, 30), idr }) {
                java.util.List<byte[]> chunks = NiuProtocol.timestampCountdownPackets(expected, 0);
                assertEquals(expected == idr ? 5 : 1, chunks.size());
                byte[] wire = new byte[chunks.get(0).length];
                in.readFully(wire);
                assertTrue(System.nanoTime() - second >= 1_180_000_000L);
                int time = java.nio.ByteBuffer.wrap(wire).getInt(7);
                java.util.List<byte[]> packets = NiuProtocol.timestampCountdownPackets(expected, time);
                org.junit.Assert.assertArrayEquals(packets.get(0), wire);
                for (int i = 1; i < packets.size(); i++) assertFrame(in, packets.get(i));
            }
            if (options.dashboardAP()) {
                assertFrame(in, NiuProtocol.STOP);
                assertEquals("dashboard AP should send exactly one 05/08 on user stop", -1, in.read());
            } else {
                assertFrame(in, NiuProtocol.STOP);
                out.write(reply(6, 8, 0, new byte[]{0}, true));
            }
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, options, port, 5000)) {
                assertTrue(connection.startWithFirstFrame(Avc.join(config, idr)));
                if (options.dashboardAP()) connection.cancel();
            }
        });
    }

    @Test public void phoneRefusalAfterFirstSuccessBlocksVideo() throws Exception {
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(6, 7, 0, new byte[]{0}, true));
            assertFrame(in, NiuProtocol.START);
            out.write(reply(6, 7, 0, new byte[]{9}, true));
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, PHONE, port, 5000)) {
                try {
                    connection.start();
                    org.junit.Assert.fail("second refusal must stop startup");
                } catch (IOException expected) {
                    assertTrue(connection.startRejected());
                }
            }
        });
    }

    @Test public void ackBeforeStartCannotGrantStrictAck() {
        NiuConnection connection = new NiuConnection(null, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT);
        NiuProtocol.Reply ack = new NiuProtocol.Reply(
            0x06, 0x07, 0x00, new byte[]{0x00}, true, true, 11);
        connection.handleReplyForTest(ack);
        assertFalse("pre-start ACK must not complete the strict start", connection.ackReceivedForTest());
    }

    @Test public void ackAfterStrictDeadlineCannotGrantOrRefresh() {
        NiuConnection connection = new NiuConnection(null, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT);
        NiuProtocol.Reply ack = new NiuProtocol.Reply(
            0x06, 0x07, 0x00, new byte[]{0x00}, true, true, 11);
        connection.handleStrictAckForTest(ack, System.nanoTime() - 1);
        assertFalse("ACK beyond the deadline must not latch", connection.ackReceivedForTest());
    }

    @Test public void initialStrictAckStaysLatchedAgainstLateRefusal() {
        NiuConnection connection = new NiuConnection(null, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT);
        NiuProtocol.Reply ack = new NiuProtocol.Reply(
            0x06, 0x07, 0x00, new byte[]{0x00}, true, true, 11);
        connection.handleStrictAckForTest(ack, System.nanoTime() + 1_000_000_000L);
        assertTrue(connection.ackReceivedForTest());
        connection.handleReplyForTest(new NiuProtocol.Reply(
            0x06, 0x07, 0x00, new byte[]{0x02}, true, true, 11));
        assertTrue("late refusal must not clear the accepted ACK", connection.ackReceivedForTest());
    }

    @Test public void strictStartSendsOnlyStartAndAcceptsStatusZeroAck() throws Exception {
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0x00, new byte[]{0x00}, true));
            out.flush();
            sleep(400);
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT, port, 2_000)) {
                connection.start();
                assertTrue(connection.replies() >= 0);
            }
        });
    }

    @Test public void noStartUntilParameterSetsAndIdrThenFirstFrameAndStop() throws Exception {
        byte[] picture = new byte[]{0,0,0,1,0x67,1,0,0,0,1,0x68,2,0,0,0,1,0x65,3};
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0, new byte[]{0}, true));
            out.flush();
            for (byte[] packet : NiuProtocol.videoPackets(picture, true)) assertFrame(in, packet);
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_COUNTDOWN, STRICT, port, 2_000)) {
                assertFalse(connection.startWithFirstFrame(new byte[]{0,0,1,0x41,1}));
                assertFalse(connection.startWithFirstFrame(new byte[]{0,0,1,0x65,1}));
                assertFalse(connection.navigationRequested());
                assertTrue(connection.startWithFirstFrame(picture));
                assertTrue(connection.navigationRequested());
            }
        });
    }

    @Test public void fxSendsConfigurationOnFirstIdrAndChangePerConnection() throws Exception {
        byte[] config = {0,0,0,1,0x67,1,0,0,0,1,0x68,2};
        byte[] changed = config.clone();
        changed[5] = 9;
        byte[] idr = {0,0,0,1,0x65,3};
        NiuStreamOptions options = new NiuStreamOptions(true, false, 0, 0, false, 1, 0,
            true, false, 2, 0, true, false, 30, true, true);
        for (int session = 0; session < 2; session++) {
            runPeer((socket, in, out) -> {
                socket.setSoTimeout(3000);
                assertFrame(in, NiuProtocol.START);
                out.write(reply(0x06, 0x07, 0, new byte[]{0}, true));
                out.flush();
                for (byte[] unit : new byte[][]{config, idr, idr, changed, idr}) {
                    byte[] packet = new byte[NiuProtocol.timestampCountdownPackets(unit, 0).get(0).length];
                    in.readFully(packet);
                    int time = java.nio.ByteBuffer.wrap(packet).getInt(7);
                    org.junit.Assert.assertArrayEquals(NiuProtocol.timestampCountdownPackets(unit, time).get(0), packet);
                }
                assertFrame(in, NiuProtocol.stop());
            }, (route, port) -> {
                try (NiuConnection connection = new NiuConnection(
                    route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, options, port, 2_000)) {
                    assertTrue(connection.startWithFirstFrame(Avc.join(config, idr)));
                    connection.send(Avc.join(config, idr));
                    connection.send(Avc.join(changed, idr));
                }
            });
        }
    }

    @Test public void fxRecoveryResendsSameConfigurationOnceOnNextIdrOnly() throws Exception {
        byte[] config = {0,0,0,1,0x67,1,0,0,0,1,0x68,2};
        byte[] idr = {0,0,0,1,0x65,3};
        byte[] nonIdr = {0,0,0,1,0x41,4};
        NiuStreamOptions options = new NiuStreamOptions(true, false, 0, 0, false, 1, 0,
            true, false, 2, 0, true, false, 30, true, true);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0, new byte[]{0}, true));
            out.flush();
            // first IDR sends config; duplicate IDR skips; pending resend survives a non-IDR;
            // the next IDR resends config once; following IDR dedupes again.
            for (byte[] unit : new byte[][]{config, idr, idr, nonIdr, config, idr, idr}) {
                byte[] packet = new byte[NiuProtocol.timestampCountdownPackets(unit, 0).get(0).length];
                in.readFully(packet);
                int time = java.nio.ByteBuffer.wrap(packet).getInt(7);
                assertArrayEquals(NiuProtocol.timestampCountdownPackets(unit, time).get(0), packet);
            }
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, options, port, 2_000)) {
                assertTrue(connection.startWithFirstFrame(Avc.join(config, idr)));
                connection.send(Avc.join(config, idr));
                connection.resendParameterSetsOnNextIdr();
                connection.send(nonIdr);
                connection.send(Avc.join(config, idr));
                connection.send(Avc.join(config, idr));
            }
        });
    }

    @Test public void mergedKeyframeSendsSpsPpsIdrAsOneFragmentedAccessUnitWithoutDedup() throws Exception {
        byte[] config = {0,0,0,1,0x67,1,0,0,0,1,0x68,2};
        byte[] idrPayload = new byte[9_000];
        Arrays.fill(idrPayload, (byte) 0x33);
        byte[] idr = Avc.join(new byte[]{0,0,0,1,0x65}, idrPayload);
        byte[] merged = Avc.join(config, idr);
        assertTrue("merged access unit must span multiple fragments",
            NiuProtocol.timestampCountdownPackets(merged, 0).size() >= 3);
        NiuStreamOptions options = new NiuStreamOptions(true, false, 0, 0, false, 1, 0,
            true, false, 2, 0, true, false, 30, true, true, false, true);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0, new byte[]{0}, true));
            out.flush();
            // First IDR via startWithFirstFrame and a duplicate IDR are each sent whole:
            // SPS+PPS+IDR in one access unit, fragmented normally, no session dedup.
            for (int unit = 0; unit < 2; unit++) readMergedAccessUnit(in, merged);
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, options, port, 2_000)) {
                assertTrue(connection.keyframeMergeConfigured());
                assertTrue(connection.startWithFirstFrame(merged));
                connection.send(merged);
            }
        });
        // Normal mode keeps the existing split + dedup behavior (config sent once).
        NiuStreamOptions legacy = new NiuStreamOptions(true, false, 0, 0, false, 1, 0,
            true, false, 2, 0, true, false, 30, true, true, false, false);
        assertFalse(new NiuConnection(null, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, legacy)
            .keyframeMergeConfigured());
    }

    private static void readMergedAccessUnit(DataInputStream in, byte[] unit) throws IOException {
        List<byte[]> shape = NiuProtocol.timestampCountdownPackets(unit, 0);
        List<byte[]> expected = null;
        for (int packetIndex = 0; packetIndex < shape.size(); packetIndex++) {
            byte[] packet = new byte[shape.get(packetIndex).length];
            in.readFully(packet);
            if (expected == null) {
                int time = java.nio.ByteBuffer.wrap(packet).getInt(7);
                expected = NiuProtocol.timestampCountdownPackets(unit, time);
            }
            assertArrayEquals(expected.get(packetIndex), packet);
        }
    }

    @Test public void mergedKeyframeRejectsMissingParameterSetsBeforeWrite() {
        NiuStreamOptions options = new NiuStreamOptions(true, false, 0, 0, false, 1, 0,
            true, false, 2, 0, true, false, 30, true, true, false, true);
        NiuConnection connection = new NiuConnection(null, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, options);
        try {
            connection.send(new byte[]{0,0,0,1,0x65,3});
            fail("merged IDR without SPS/PPS must be refused");
        } catch (IOException expected) {
            assertTrue(expected.getMessage().contains("SPS/PPS"));
        }
    }

    @Test public void ensureParameterSetsNeverDuplicatesExistingAutoInsertedSets() {
        byte[] sps = {0,0,0,1,0x67,1};
        byte[] pps = {0,0,0,1,0x68,2};
        byte[] sei = {0,0,0,1,0x06,9};
        byte[] idr = {0,0,0,1,0x65,3};
        byte[] csd = Avc.join(sps, pps);
        byte[] complete = Avc.join(csd, idr);
        // Encoder already auto-inserted SPS/PPS in order: unchanged, no duplicate front-loading.
        assertArrayEquals(complete, Avc.ensureParameterSets(complete, csd));
        assertArrayEquals(complete, Avc.ensureParameterSets(complete, null));
        assertNalOrder(Avc.ensureParameterSets(complete, csd), 7, 8, 5);
        // Missing both: only SPS/PPS NALs from csd (not any extra csd NAL) precede the IDR.
        byte[] noisyCsd = Avc.join(csd, sei);
        byte[] bare = Avc.ensureParameterSets(idr, noisyCsd);
        assertArrayEquals(complete, bare);
        assertNalOrder(bare, 7, 8, 5);
        assertEquals(0, countNal(bare, 6));
        // Only PPS missing: the existing SPS stays first, only PPS is inserted before IDR.
        byte[] spsAndSeiAndIdr = Avc.join(Avc.join(sps, sei), idr);
        byte[] withPps = Avc.ensureParameterSets(spsAndSeiAndIdr, csd);
        assertEquals(1, countNal(withPps, 7));
        assertEquals(1, countNal(withPps, 8));
        assertEquals(1, countNal(withPps, 5));
        assertEquals(1, countNal(withPps, 6));
        assertNalOrder(withPps, 7, 8, 5);
        int seiAt = indexOfNal(withPps, 6);
        int idrAt = indexOfNal(withPps, 5);
        assertTrue("non-parameter NAL order preserved", seiAt >= 0 && seiAt < idrAt);
        // Only SPS missing: SPS from csd is inserted before existing PPS and IDR.
        byte[] ppsAndIdr = Avc.join(pps, idr);
        byte[] withSps = Avc.ensureParameterSets(ppsAndIdr, csd);
        assertEquals(1, countNal(withSps, 7));
        assertEquals(1, countNal(withSps, 8));
        assertEquals(1, countNal(withSps, 5));
        assertNalOrder(withSps, 7, 8, 5);
        assertArrayEquals(complete, withSps);
        // Existing complete sets in reversed order are reordered once each; IDR bytes stay intact.
        byte[] reversed = Avc.join(Avc.join(pps, sps), idr);
        byte[] reordered = Avc.ensureParameterSets(reversed, csd);
        assertNalOrder(reordered, 7, 8, 5);
        assertEquals(1, countNal(reordered, 7));
        assertEquals(1, countNal(reordered, 8));
        assertEquals(1, countNal(reordered, 5));
        assertArrayEquals(complete, reordered);
        // Missing configuration stays missing rather than inventing parameters.
        assertArrayEquals(idr, Avc.ensureParameterSets(idr, new byte[0]));
        assertArrayEquals(Avc.join(sps, idr), Avc.ensureParameterSets(Avc.join(sps, idr), new byte[0]));
    }

    private static void assertNalOrder(byte[] data, int... expectedTypes) {
        int[] types = new int[countAllNal(data)];
        int index = 0;
        for (int i = 0; i < data.length - 3; ) {
            int prefix = Avc.startLength(data, i);
            if (prefix > 0) {
                if (i + prefix < data.length) types[index++] = data[i + prefix] & 31;
                i += prefix + 1;
            } else {
                i++;
            }
        }
        for (int expected : expectedTypes) {
            boolean found = false;
            for (int type : types) if (type == expected) { found = true; break; }
            assertTrue("missing NAL " + expected, found);
        }
        int previous = -1;
        for (int expected : expectedTypes) {
            int at = -1;
            for (int i = 0; i < types.length; i++) if (types[i] == expected && i > previous) { at = i; break; }
            assertTrue("NAL " + expected + " out of order", at > previous);
            previous = at;
        }
    }

    private static int indexOfNal(byte[] data, int type) {
        int index = 0;
        for (int i = 0; i < data.length - 3; ) {
            int prefix = Avc.startLength(data, i);
            if (prefix > 0) {
                if (i + prefix < data.length && (data[i + prefix] & 31) == type) return index;
                i += prefix + 1;
                index++;
            } else i++;
        }
        return -1;
    }

    private static int countAllNal(byte[] data) {
        int count = 0;
        for (int i = 0; i < data.length - 3; ) {
            int prefix = Avc.startLength(data, i);
            if (prefix > 0) { count++; i += prefix + 1; } else i++;
        }
        return count;
    }

    private static int countNal(byte[] data, int type) {
        int count = 0;
        for (int i = 0; i < data.length - 3; ) {
            int prefix = Avc.startLength(data, i);
            if (prefix > 0) {
                if (i + prefix < data.length && (data[i + prefix] & 31) == type) count++;
                i += prefix + 1;
            } else {
                i++;
            }
        }
        return count;
    }

    @Test public void strictStartTimesOutWithoutAck() throws Exception {
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.START);
            socket.setSoTimeout(2000);
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT, port, 200)) {
                try {
                    connection.start();
                    fail("strict start must time out without an ACK");
                } catch (IOException expected) {
                    assertTrue(expected.getMessage().contains("超时"));
                }
            }
        });
    }

    @Test public void strictStartRejectsNonZeroAckStatus() throws Exception {
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0x00, new byte[]{0x02}, true));
            out.flush();
            sleep(400);
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT, port, 2_000)) {
                try {
                    connection.start();
                    fail("strict start must reject a non-zero ACK status");
                } catch (IOException expected) {
                    assertTrue(expected.getMessage().contains("拒绝"));
                }
            }
        });
    }

    @Test public void strictStartRejectsAckWithBadCrc() throws Exception {
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0x00, new byte[]{0x00}, false));
            out.flush();
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT, port, 2_000)) {
                try {
                    connection.start();
                    fail("strict start must reject an invalid ACK CRC");
                } catch (IOException expected) {
                    assertTrue(expected.getMessage().contains("CRC"));
                }
            }
        });
    }

    @Test public void duplicateAckOrRefusalAfterSuccessDoesNotChangeDecision() throws Exception {
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0x00, new byte[]{0x00}, true));
            out.write(reply(0x06, 0x07, 0x00, new byte[]{0x02}, true));
            out.flush();
            sleep(400);
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT, port, 2_000)) {
                connection.start();
                sleep(200);
                connection.checkHealth();
            }
        });
    }

    @Test public void heartbeatTimeoutDetectsSilentDashboardWithoutFrames() throws Exception {
        NiuStreamOptions options = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            false, true, 2, 10, false, false, 0);
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            assertFrame(in, NiuProtocol.stop());
            assertTrue("only one stop before EOF", in.read() == -1);
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_COUNTDOWN, options, port, 2_000, 200)) {
                connection.start();
                sleep(1_200);
                try {
                    connection.checkHealth();
                    fail("silent dashboard must trip heartbeat timeout");
                } catch (IOException expected) {
                    assertTrue(expected.getMessage().contains("心跳超时"));
                }
            }
        });
    }

    @Test public void optionalAckStillHonorsVerifiedRefusalAndSendsStopOnce() throws Exception {
        NiuStreamOptions lenient = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            false, false, 2, 0, false, false, 30);
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0, new byte[]{2}, true));
            out.flush();
            assertFrame(in, NiuProtocol.stop());
            assertTrue(in.read() == -1);
        }, (route, port) -> {
            try (NiuConnection link = new NiuConnection(route, NiuProtocol.FORMAT_COUNTDOWN, lenient, port, 2000)) {
                link.start();
                long deadline = System.nanoTime() + 2_000_000_000L;
                try {
                    while (System.nanoTime() < deadline) { link.checkHealth(); sleep(10); }
                    fail("valid refusal was ignored");
                } catch (IOException expected) {
                    assertTrue(link.startRejected());
                    assertTrue(expected.getMessage().contains("拒绝导航启动"));
                }
            }
        });
    }

    @Test public void lenientStartKeepsHandshakeThenStart() throws Exception {
        NiuStreamOptions lenient = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            false, false, 2, 0, false, false, 30);
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x09, 0x00, new byte[]{0, 0, 0, 0}, false));
            out.flush();
            sleep(400);
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_COUNTDOWN, lenient, port, 2_000)) {
                connection.start();
            }
        });
    }

    @Test public void cancelDuringMultiFragmentFrameFinishesFrameThenWritesSingleStop() throws Exception {
        byte[] picture = new byte[12_000];
        Arrays.fill(picture, (byte) 0x11);
        final List<byte[]> packets = NiuProtocol.videoPackets(picture, true);
        assertTrue("test frame must span multiple fragments", packets.size() >= 3);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0, new byte[]{0}, true));
            out.flush();
            // The already-started frame must arrive as whole fragments, followed by exactly one STOP.
            for (byte[] packet : packets) assertFrame(in, packet);
            assertFrame(in, NiuProtocol.stop());
            assertEquals("no video or duplicate STOP after STOP", -1, in.read());
        }, (route, port) -> {
            AtomicReference<NiuConnection> reference = new AtomicReference<>();
            AtomicBoolean cancelInjected = new AtomicBoolean();
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_COUNTDOWN, STRICT, port, 2_000)) {
                reference.set(connection);
                connection.setFragmentedWriteForTest(true);
                connection.setOutputStreamWrapperForTest(raw -> new OutputStream() {
                    private int videoWrites;
                    @Override public void write(int value) throws IOException { raw.write(value); }
                    @Override public void write(byte[] b, int off, int len) throws IOException {
                        raw.write(b, off, len);
                        if (videoPacket(b, off, len)) {
                            videoWrites++;
                            if (videoWrites == 1 && cancelInjected.compareAndSet(false, true)) {
                                // Deterministic race point: the first fragment is fully written,
                                // cancel arrives before the packet loop starts the next fragment.
                                reference.get().cancel();
                            }
                        }
                    }
                    @Override public void flush() throws IOException { raw.flush(); }
                });
                connection.start();
                connection.send(picture);
                try {
                    connection.send(picture);
                    fail("cancelled connection must not start another frame");
                } catch (IOException expected) {
                    // Expected: no new frame after cancellation.
                }
            }
        });
    }

    @Test public void partialStartWriteFailureNeverSendsStop() throws Exception {
        final byte[] prefix = Arrays.copyOf(NiuProtocol.START, 4);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(2000);
            byte[] received = new byte[prefix.length];
            in.readFully(received);
            assertArrayEquals("START may only be partially on the wire", prefix, received);
            assertEquals("unfinished START must not be followed by STOP", -1, in.read());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_COUNTDOWN, STRICT, port, 2_000)) {
                connection.setOutputStreamWrapperForTest(raw -> new OutputStream() {
                    private boolean failed;
                    @Override public void write(int value) throws IOException { raw.write(value); }
                    @Override public void write(byte[] b, int off, int len) throws IOException {
                        if (!failed) {
                            failed = true;
                            raw.write(b, off, 4);
                            throw new IOException("simulated partial START write failure");
                        }
                        raw.write(b, off, len);
                    }
                    @Override public void flush() throws IOException { raw.flush(); }
                });
                try {
                    connection.start();
                    fail("a failed START write must throw");
                } catch (IOException expected) {
                    // Expected: no STOP is eligible before a complete START.
                }
                assertFalse(connection.navigationRequested());
            }
        });
    }

    @Test public void videoWriteFailureNeverInsertsStop() throws Exception {
        byte[] picture = new byte[9_000];
        Arrays.fill(picture, (byte) 0x22);
        final List<byte[]> packets = NiuProtocol.videoPackets(picture, true);
        assertTrue("test frame must span multiple fragments", packets.size() >= 2);
        final byte[] partialSecond = Arrays.copyOf(packets.get(1), 5);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0, new byte[]{0}, true));
            out.flush();
            assertFrame(in, packets.get(0));
            byte[] partial = new byte[partialSecond.length];
            in.readFully(partial);
            assertArrayEquals(partialSecond, partial);
            assertEquals("a damaged video stream must not get STOP appended", -1, in.read());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_COUNTDOWN, STRICT, port, 2_000)) {
                connection.setFragmentedWriteForTest(true);
                connection.setOutputStreamWrapperForTest(raw -> new OutputStream() {
                    private int videoWrites;
                    @Override public void write(int value) throws IOException { raw.write(value); }
                    @Override public void write(byte[] b, int off, int len) throws IOException {
                        if (videoPacket(b, off, len)) {
                            videoWrites++;
                            if (videoWrites == 2) {
                                raw.write(b, off, partialSecond.length);
                                throw new IOException("simulated partial video write failure");
                            }
                        }
                        raw.write(b, off, len);
                    }
                    @Override public void flush() throws IOException { raw.flush(); }
                });
                connection.start();
                try {
                    connection.send(picture);
                    fail("a failed video write must throw");
                } catch (IOException expected) {
                    // Expected: stream is damaged and STOP must be withheld.
                }
            }
        });
    }

    private static NiuStreamOptions nxCompatible(boolean replyLogging) {
        return new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            false, true, 2, 10, replyLogging, false, 30, false, true, true, false, true);
    }

    private static final byte[] PICTURE = new byte[]{
        0,0,0,1,0x67,1,0,0,0,1,0x68,2,0,0,0,1,0x65,3
    };

    @Test public void compatibleStartReleasesFirstFrameWithoutAckAndLogsStages() throws Exception {
        List<String> logs = new java.util.concurrent.CopyOnWriteArrayList<>();
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            readMergedAccessUnit(in, PICTURE);
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxCompatible(true), port, 2_000)) {
                connection.setReplyLogger(logs::add);
                assertTrue(connection.nxCompatibleStartupConfigured());
                assertTrue(connection.startWithFirstFrame(PICTURE));
                assertTrue(connection.runtimeStartedForTest());
                assertTrue(connection.navigationRequested());
                assertFalse(connection.startRejected());
                sleep(80);
                assertTrue(logs.stream().anyMatch(line -> line.contains("首次心跳 05/09")));
                assertTrue(logs.stream().anyMatch(line -> line.contains("启动包 05/07")));
                assertTrue(logs.stream().anyMatch(line -> line.contains("首帧成功写入")));
                assertTrue(logs.stream().noneMatch(line -> line.contains("严格确认")));
            }
        });
    }

    @Test public void compatibleStartupWaitIsNotRuntimeTimeoutAndCancelWritesStopOnce() throws Exception {
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            assertFrame(in, NiuProtocol.stop());
            assertEquals(-1, in.read());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxCompatible(false), port, 2_000, 150)) {
                connection.start();
                assertFalse(connection.runtimeStartedForTest());
                sleep(320);
                // Startup wait is excluded from the runtime 10s read protection.
                connection.checkHealth();
                assertFalse(connection.runtimeStartedForTest());
                connection.cancel();
            }
        });
    }

    @Test public void compatibleStartupRefusalStopsFurtherVideoAndReportsRejection() throws Exception {
        List<String> logs = new java.util.concurrent.CopyOnWriteArrayList<>();
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0x00, new byte[]{0x02}, true));
            out.flush();
            assertFrame(in, NiuProtocol.stop());
            assertEquals("no video after explicit refusal", -1, in.read());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxCompatible(true), port, 2_000)) {
                connection.setReplyLogger(logs::add);
                connection.start();
                IOException failure = null;
                long deadline = System.nanoTime() + 2_000_000_000L;
                while (System.nanoTime() < deadline) {
                    try {
                        connection.checkHealth();
                        sleep(10);
                    } catch (IOException expected) {
                        failure = expected;
                        break;
                    }
                }
                assertTrue("valid refusal must fail the session", failure != null);
                assertTrue(connection.startRejected());
                assertTrue(failure.getMessage().contains("拒绝"));
                try {
                    connection.send(PICTURE);
                    fail("no frame may be sent after explicit refusal");
                } catch (IOException expected) {
                    // Expected: refused connection is closed/cancelled and never writes video.
                }
                assertTrue(logs.stream().anyMatch(line -> line.contains("明确拒绝/占用（状态 2）")));
            }
        });
    }

    @Test public void nxPeriodicHeartbeatsDoNotRefreshReadDeadlineAndReportSilence() throws Exception {
        List<String> logs = new java.util.concurrent.CopyOnWriteArrayList<>();
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            readMergedAccessUnit(in, PICTURE);
            assertFrame(in, NiuProtocol.heartbeat());
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxCompatible(false), port, 2_000, 500)) {
                connection.setReplyLogger(logs::add);
                assertTrue(connection.startWithFirstFrame(PICTURE));
                assertFalse(connection.idleHeartbeatConfigured());
                sleep(200);
                connection.heartbeat();
                sleep(380);
                try {
                    connection.checkHealth();
                    fail("outgoing heartbeats must not refresh the inbound deadline");
                } catch (IOException expected) {
                    assertTrue(expected.getMessage().contains("心跳超时"));
                }
                assertTrue(logs.stream().anyMatch(line -> line.contains("P2P 直连心跳 · 超时")
                    && line.contains("主动发送 1") && line.contains("有效心跳 0") && line.contains("从未收到")));
            }
        });
    }

    @Test public void compatibleRuntimeReadProtectionTimesOutAndReportsHeartbeatOnly() throws Exception {
        List<String> logs = new java.util.concurrent.CopyOnWriteArrayList<>();
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            readMergedAccessUnit(in, PICTURE);
            out.write(reply(0x06, 0x09, 0x00, new byte[]{0, 0, 0, 0}, false));
            out.flush();
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxCompatible(true), port, 2_000, 220)) {
                connection.setReplyLogger(logs::add);
                assertTrue(connection.startWithFirstFrame(PICTURE));
                long beatDeadline = System.nanoTime() + 800_000_000L;
                while (System.nanoTime() < beatDeadline &&
                    logs.stream().noneMatch(line -> line.contains("有效心跳（仅心跳刷新）"))) {
                    sleep(5);
                }
                assertTrue(logs.stream().anyMatch(line -> line.contains("有效心跳（仅心跳刷新）")));
                connection.checkHealth(); // heartbeat refreshed valid activity once
                sleep(300);
                try {
                    connection.checkHealth();
                    fail("runtime read idle must time out");
                } catch (IOException expected) {
                    assertTrue(expected.getMessage().contains("心跳超时"));
                }
                assertTrue(logs.stream().anyMatch(line -> line.contains("超时") && line.contains("仅收到心跳")));
            }
        });
    }

    @Test public void strictTimeoutLogsNoDataWithoutRawPayload() throws Exception {
        List<String> logs = new java.util.concurrent.CopyOnWriteArrayList<>();
        NiuStreamOptions options = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            true, false, 2, 10, true, false, 30);
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.START);
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, options, port, 180)) {
                connection.setReplyLogger(logs::add);
                try {
                    connection.start();
                    fail("strict start must time out without data");
                } catch (IOException expected) {
                    assertTrue(expected.getMessage().contains("超时"));
                }
                assertTrue(logs.stream().anyMatch(line -> line.contains("超时") && line.contains("无数据")));
            }
        });
    }

    @Test public void incompleteReplyLogsPartialBytesWithoutMixingWithStrictTimeout() throws Exception {
        List<String> logs = new java.util.concurrent.CopyOnWriteArrayList<>();
        runPeer((socket, in, out) -> {
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            // Header claims 11 payload bytes; only two body bytes arrive before EOF.
            out.write(new byte[]{(byte) 0x5a, (byte) 0xa5, 0x00, 0x0b, 0x06, 0x07});
            out.flush();
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxCompatible(true), port, 2_000)) {
                connection.setReplyLogger(logs::add);
                connection.start();
                long deadline = System.nanoTime() + 2_000_000_000L;
                IOException failure = null;
                while (System.nanoTime() < deadline) {
                    try {
                        connection.checkHealth();
                        sleep(10);
                    } catch (IOException expected) {
                        failure = expected;
                        break;
                    }
                }
                assertTrue(failure != null);
                assertTrue(logs.stream().anyMatch(line -> line.contains("收到字节但帧不完整")));
            }
        });
    }

    @Test public void replyLogsClassifyInvalidFramesWithoutPayloadOrCredentials() {
        List<String> logs = new java.util.concurrent.CopyOnWriteArrayList<>();
        NiuConnection heartbeat = new NiuConnection(
            null, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxCompatible(true));
        heartbeat.setReplyLogger(logs::add);
        NiuProtocol.Reply beat = new NiuProtocol.Reply(
            0x06, 0x09, 0x00, new byte[]{0, 0, 0, 0}, true, true, 14);
        heartbeat.handleReplyForTest(beat);
        heartbeat.handleReplyForTest(beat);
        heartbeat.handleReplyForTest(beat);
        long beatLogs = logs.stream().filter(line -> line.contains("有效心跳（仅心跳刷新）")).count();
        assertEquals("repeated identical heartbeats are merged", 1L, beatLogs);

        NiuConnection ack = new NiuConnection(
            null, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxCompatible(true));
        ack.setReplyLogger(logs::add);
        NiuProtocol.Reply ok = new NiuProtocol.Reply(
            0x06, 0x07, 0x00, new byte[]{0}, true, true, 11);
        ack.handleStrictAckForTest(ok, System.nanoTime() + 1_000_000_000L);
        assertTrue(logs.stream().anyMatch(line -> line.contains("有效确认（状态 0）")));

        NiuConnection malformed = new NiuConnection(
            null, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, nxCompatible(true));
        malformed.setReplyLogger(logs::add);
        malformed.handleStrictAckForTest(new NiuProtocol.Reply(
            0x06, 0x07, 0x00, new byte[]{'S', 'N', ':', '1'}, true, true, 14),
            System.nanoTime() + 1_000_000_000L);
        malformed.handleStrictAckForTest(new NiuProtocol.Reply(
            0x06, 0x07, 0x01, new byte[]{0}, true, true, 11),
            System.nanoTime() + 1_000_000_000L);
        malformed.handleStrictAckForTest(new NiuProtocol.Reply(
            0x06, 0x07, 0x00, new byte[]{0}, false, true, 11),
            System.nanoTime() + 1_000_000_000L);
        malformed.handleStrictAckForTest(new NiuProtocol.Reply(
            0x06, 0x07, 0x00, new byte[]{0}, true, false, 11),
            System.nanoTime() + 1_000_000_000L);
        assertTrue(logs.stream().anyMatch(line -> line.contains("长度不符（确认载荷 4 字节")));
        assertTrue(logs.stream().anyMatch(line -> line.contains("序号不符（预期 seq=0）")));
        assertTrue(logs.stream().anyMatch(line -> line.contains("校验不符（确认 CRC 异常）")));
        assertTrue(logs.stream().anyMatch(line -> line.contains("长度/尾部不符（确认帧尾异常）")));
        assertTrue(logs.stream().noneMatch(line -> line.contains("SN:1")));
        assertTrue(logs.stream().noneMatch(line -> line.contains("SSID") || line.contains("password")));
    }

    @Test public void nxWindProDefaultSendsTimestampCountdownWithCrcOnDirectLink() throws Exception {
        InstrumentModel model = InstrumentModel.NIU_OS_FIVE;
        NiuSettings settings = NiuSettings.Companion.defaultFor(model);
        StreamProfile profile = settings.toStreamProfile(model);
        NiuStreamOptions options = settings.toStreamOptions(settings.resolvedSourceFps());
        assertTrue(options.wifiDirect());
        assertTrue(profile.isNiuTimestampCountdown());
        byte[] picture = java.util.Arrays.copyOf(PICTURE, 4096);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            readMergedAccessUnit(in, picture);
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection.Session session = new NiuConnection.Session(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, options, false, port, 300)) {
                session.prepareNetwork();
                assertFalse(session.current().dashboardHotspotCompatConfigured());
                assertTrue(session.startWithFirstFrame(picture));
            }
        });
    }

    @Test public void dashboardWifiStartsOnFirstSocketWithoutAckOrProfileSwitch() throws Exception {
        Handler dashboard = (socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            for (byte[] packet : NiuProtocol.videoPackets(PICTURE, false)) assertFrame(in, packet);
            assertFrame(in, NiuProtocol.stop());
        };
        runPeers((route, port) -> {
            try (NiuConnection.Session session = new NiuConnection.Session(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT, true, port, 300)) {
                NiuConnection originalLink = session.current();
                int[] connected = {0};
                originalLink.setLinkObserver(new NiuConnection.LinkObserver() {
                    @Override public void tcpConnected() { connected[0]++; }
                });
                session.prepareNetwork();
                assertTrue(originalLink.navigationRequested());
                assertFalse(session.startWithFirstFrame(new byte[]{0,0,0,1,0x65,3}));
                assertTrue(session.startWithFirstFrame(PICTURE));
                assertEquals(1, connected[0]);
                assertTrue(originalLink == session.current());
                assertTrue(session.current().dashboardHotspotCompatConfigured());
                assertFalse(session.current().checksumConfiguredForTest());
                session.current().heartbeat();
                assertFalse(session.current().heartbeatIfIdleDue());
            }
        }, dashboard);
    }

    @Test public void configuredNetworkKeepsSuccessfulOriginalConnection() throws Exception {
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0, new byte[]{0}, true));
            out.flush();
            for (byte[] packet : NiuProtocol.videoPackets(PICTURE, true)) assertFrame(in, packet);
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection.Session session = new NiuConnection.Session(
                route, NiuProtocol.FORMAT_COUNTDOWN, STRICT, false, port, 2000)) {
                NiuConnection first = session.current();
                assertTrue(session.startWithFirstFrame(PICTURE));
                assertTrue(first == session.current());
                assertFalse(first.dashboardHotspotCompatConfigured());
            }
        });
    }

    @Test public void strictRefusalAndTimeoutNeverSwitchProfiles() throws Exception {
        for (boolean refuse : new boolean[]{true, false}) {
            runPeer((socket, in, out) -> {
                socket.setSoTimeout(3000);
                assertFrame(in, NiuProtocol.START);
                if (refuse) {
                    out.write(reply(0x06, 0x07, 0, new byte[]{2}, true));
                    out.flush();
                }
                assertFrame(in, NiuProtocol.stop());
            }, (route, port) -> {
                try (NiuConnection.Session session = new NiuConnection.Session(
                    route, NiuProtocol.FORMAT_COUNTDOWN, STRICT, false, port, refuse ? 2000 : 300)) {
                    NiuConnection first = session.current();
                    try {
                        session.startWithFirstFrame(PICTURE);
                        fail("unexpected startup");
                    } catch (IOException expected) {
                        assertTrue(first == session.current());
                        assertEquals(refuse, first.startRejected());
                    }
                }
            });
        }
    }

    @Test public void configuredCancelDuringAckWaitDoesNotOpenFallbackSocket() throws Exception {
        AtomicReference<NiuConnection.Session> active = new AtomicReference<>();
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.START);
            active.get().cancel();
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection.Session session = new NiuConnection.Session(
                route, NiuProtocol.FORMAT_COUNTDOWN, STRICT, false, port, 2000)) {
                active.set(session);
                NiuConnection first = session.current();
                try {
                    session.startWithFirstFrame(PICTURE);
                    fail("cancelled session started");
                } catch (IOException expected) {
                    assertTrue(first == session.current());
                }
            }
        });
    }

    @Test public void dashboardEditsReachTheWire() throws Exception {
        NiuStreamOptions options = new NiuStreamOptions(
            true, true, 1, 3000, true, 2, 0,
            true, true, 3, 15, true, false, 60, false, false, false, false, false,
            true, true, true);
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(6, 7, 0, new byte[]{0}, true));
            out.flush();
            assertFrame(in, NiuProtocol.videoPackets(PICTURE, true).get(0));
            assertFrame(in, NiuProtocol.heartbeat());
            assertFrame(in, NiuProtocol.stop());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                    route, NiuProtocol.FORMAT_COUNTDOWN, options, port, 2000)) {
                assertTrue(connection.startWithFirstFrame(PICTURE));
                connection.heartbeat();
            }
        });
    }

    private static NiuStreamOptions hotspotCompat() {
        return new NiuStreamOptions(
            false, true, 1, 3000, true, 2, 0,
            false, false, 3, 0, true, false, 60, false, false, false, false, false,
            true, true, true);
    }

    @Test public void dashboardHotspotCompatForcesCountdownZeroChecksumAndDisablesActiveHeartbeat() throws Exception {
        List<String> logs = new java.util.concurrent.CopyOnWriteArrayList<>();
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            assertFrame(in, NiuProtocol.videoPackets(PICTURE, false).get(0));
            // No periodic heartbeat: heartbeat() and heartbeatIfIdleDue() must write nothing.
            socket.setSoTimeout(180);
            try {
                int unexpected = in.read();
                fail("compat mode wrote unexpected trailing byte: " + unexpected);
            } catch (java.net.SocketTimeoutException expected) {
                // Expected: active heartbeats stay off in this mode.
            }
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.stop());
            assertEquals(-1, in.read());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, hotspotCompat(), port, 2_000)) {
                connection.setReplyLogger(logs::add);
                assertTrue(connection.dashboardHotspotCompatConfigured());
                assertTrue(connection.adaptiveFragmentPacingConfigured());
                assertTrue(connection.autoReconnectOnStallConfigured());
                assertFalse("compat must force zero checksum", connection.checksumConfiguredForTest());
                assertTrue(connection.startWithFirstFrame(PICTURE));
                assertTrue(connection.watchdogForTest().enabled());
                assertTrue(connection.watchdogForTest().runtimeStarted());
                assertTrue(logs.stream().anyMatch(line -> line.contains("仪表热点兼容")));
                connection.heartbeat();
                assertFalse(connection.heartbeatIfIdleDue());
                sleep(260);
            }
        });
    }

    @Test public void dashboardHotspotCompatRefusalStopsImmediatelyWithoutVideo() throws Exception {
        runPeer((socket, in, out) -> {
            socket.setSoTimeout(3000);
            assertFrame(in, NiuProtocol.HANDSHAKE);
            assertFrame(in, NiuProtocol.START);
            out.write(reply(0x06, 0x07, 0x00, new byte[]{0x03}, true));
            out.flush();
            assertFrame(in, NiuProtocol.stop());
            assertEquals("no video after explicit refusal", -1, in.read());
        }, (route, port) -> {
            try (NiuConnection connection = new NiuConnection(
                route, NiuProtocol.FORMAT_COUNTDOWN, hotspotCompat(), port, 2_000)) {
                connection.start();
                IOException failure = null;
                long deadline = System.nanoTime() + 2_000_000_000L;
                while (System.nanoTime() < deadline) {
                    try {
                        connection.checkHealth();
                        sleep(10);
                    } catch (IOException expected) {
                        failure = expected;
                        break;
                    }
                }
                assertTrue("explicit refusal must fail the session", failure != null);
                assertTrue(connection.startRejected());
                try {
                    connection.send(PICTURE);
                    fail("no frame may be sent after explicit refusal");
                } catch (IOException expected) {
                    // Expected.
                }
            }
        });
    }

    @Test public void dashboardHotspotCompatUnsupportedKernelProbeDegradesWithoutBacklogTimer() {
        NiuLinkWatchdog watchdog = new NiuLinkWatchdog();
        watchdog.reset(0L, true);
        watchdog.markRuntimeStarted(0L);
        watchdog.noteSourceActivity(0L);
        watchdog.noteInboundData(0L);
        assertEquals(NiuLinkWatchdog.Trigger.NONE, watchdog.evaluate(1_000_000_000L, 100L * 1024L));
        // Unsupported sentinel (-1) clears the continuous backlog timer.
        assertEquals(NiuLinkWatchdog.Trigger.NONE, watchdog.evaluate(2_000_000_000L, -1L));
        assertEquals(NiuLinkWatchdog.Trigger.NONE, watchdog.evaluate(4_500_000_000L, 100L * 1024L));
    }

    @Test public void unstartedConnectionCancelAndCloseWriteNothing() {
        NiuConnection connection = new NiuConnection(null, NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN, STRICT);
        connection.cancel();
        connection.close();
        assertFalse(connection.navigationRequested());
        assertFalse(connection.startRejected());
    }

    private static boolean videoPacket(byte[] b, int off, int len) {
        return len >= 6 && off >= 0 && off + 6 <= b.length
            && (b[off] & 0xff) == 0x5a && (b[off + 1] & 0xff) == 0xa5
            && (b[off + 4] & 0xff) == 0x03 && (b[off + 5] & 0xff) == 0x05;
    }

    private interface Handler {
        void handle(Socket socket, DataInputStream in, OutputStream out) throws Exception;
    }

    private interface Client {
        void run(P2pController.Route route, int port) throws Exception;
    }

    private static void runPeer(Handler handler, Client client) throws Exception {
        runPeers(client, handler);
    }

    private static void runPeers(Client client, Handler... handlers) throws Exception {
        Inet4Address loopback = (Inet4Address) InetAddress.getByName("127.0.0.1");
        try (ServerSocket server = new ServerSocket(0, 1, loopback)) {
            AtomicReference<Throwable> problem = new AtomicReference<>();
            CountDownLatch done = new CountDownLatch(1);
            Thread peer = new Thread(() -> {
                try {
                    for (Handler handler : handlers) {
                        try (Socket socket = server.accept()) {
                            DataInputStream in = new DataInputStream(socket.getInputStream());
                            handler.handle(socket, in, socket.getOutputStream());
                        }
                    }
                } catch (Throwable error) {
                    problem.set(error);
                } finally {
                    done.countDown();
                }
            }, "NIU connection test peer");
            peer.setDaemon(true);
            peer.start();
            P2pController.Route route = new P2pController.Route(null, null, loopback, loopback, null);
            client.run(route, server.getLocalPort());
            assertTrue("peer did not finish", done.await(4, TimeUnit.SECONDS));
            if (problem.get() != null) throw new AssertionError(problem.get());
        }
    }

    private static void assertFrame(DataInputStream in, byte[] expected) throws IOException {
        byte[] actual = new byte[expected.length];
        try {
            in.readFully(actual);
        } catch (EOFException error) {
            throw new AssertionError("peer closed before expected frame", error);
        }
        if (!java.util.Arrays.equals(expected, actual)) {
            throw new AssertionError("unexpected frame: " + java.util.Arrays.toString(actual));
        }
    }

    private static byte[] reply(int type, int subtype, int sequence, byte[] payload, boolean validCrc) {
        byte[] body = new byte[3 + payload.length + 3];
        body[0] = (byte) type;
        body[1] = (byte) subtype;
        body[2] = (byte) sequence;
        System.arraycopy(payload, 0, body, 3, payload.length);
        int length = body.length;
        byte[] checked = new byte[4 + length - 3];
        checked[0] = 0x5a;
        checked[1] = (byte) 0xa5;
        checked[2] = (byte) ((length >>> 8) & 0xff);
        checked[3] = (byte) (length & 0xff);
        System.arraycopy(body, 0, checked, 4, length - 3);
        int crc = validCrc ? NiuProtocol.crc16(checked) : 0x1234;
        body[length - 3] = (byte) ((crc >>> 8) & 0xff);
        body[length - 2] = (byte) (crc & 0xff);
        body[length - 1] = (byte) 0x96;
        byte[] packet = new byte[4 + length];
        System.arraycopy(checked, 0, packet, 0, 4);
        System.arraycopy(body, 0, packet, 4, length);
        return packet;
    }

    private static void sleep(long millis) {
        try {
            Thread.sleep(millis);
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
        }
    }
}
