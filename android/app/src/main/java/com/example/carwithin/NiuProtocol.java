package com.example.carwithin;

import java.io.ByteArrayOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

/**
 * NIU Wi-Fi dashboard wire format, port 11119.
 *
 * <p>Control frames are copied from the captured official App traffic. The dashboard
 * answers with {@code 06 xx}; {@code 06 09} is its roughly two-second heartbeat.
 * The {@code 05 09} frame doubles as handshake and client heartbeat.
 *
 * <p>Video access units are Annex-B H.264 split into at most 4096-byte fragments.
 * The 16-bit length covers the 13-byte video header, the fragment, the CRC and the
 * trailing {@code 0x96}. The CRC-16 is calculated over every byte from {@code 5A A5}
 * through the fragment bytes. The fragment counter counts down so the last fragment
 * is zero.
 *
 * <p>The 2025 NX experimental dialect uses the same control frames and port but a
 * 4-byte timestamp, a marker byte and byte offsets instead of a countdown.
 *
 * <p>The U3 timestamp + countdown dialect keeps the Unix-seconds timestamp and the
 * full access-unit size, adds the zero-based fragment index modulo 255 and keeps the
 * descending countdown and CRC16 trailer.
 *
 * <p>This class is deliberately free of Android types so the packet layout can be
 * checked by a plain JVM test or a loopback peer.
 */
final class NiuProtocol {
    static final int PORT = 11119;
    static final int MAX_FRAGMENT = 4096;
    static final int MAX_FRAME_LENGTH = 4096;
    static final int MAX_ACCESS_UNIT = 2 * 1024 * 1024;
    static final int HEADER_BYTES = 13;
    static final int NX2025_HEADER_BYTES = 16;
    /** Bytes before the fragment in the timestamp + countdown dialect. */
    static final int TIMESTAMP_COUNTDOWN_HEADER_BYTES = 17;
    /** The length field counts the header tail, CRC and 0x96 after itself. */
    static final int TIMESTAMP_COUNTDOWN_TRAILER_BYTES = 16;

    static final int FORMAT_COUNTDOWN = 0;
    static final int FORMAT_TIMESTAMP_OFFSET = 1;
    static final int FORMAT_TIMESTAMP_COUNTDOWN = 2;

    static final byte[] HANDSHAKE = {
        0x5a, (byte) 0xa5, 0x00, 0x0a, 0x05, 0x09,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x1c, (byte) 0xd3, (byte) 0x96
    };
    static final byte[] START = {
        0x5a, (byte) 0xa5, 0x00, 0x06, 0x05, 0x07,
        0x00, 0x34, 0x68, (byte) 0x96
    };
    static final byte[] STOP = {
        0x5a, (byte) 0xa5, 0x00, 0x06, 0x05, 0x08,
        0x00, 0x60, (byte) 0xb2, (byte) 0x96
    };

    private NiuProtocol() {}

    static byte[] handshake() { return HANDSHAKE.clone(); }

    static byte[] start() { return START.clone(); }

    /** {@code 05 09} is also the heartbeat observed on the captured control channel. */
    static byte[] heartbeat() { return HANDSHAKE.clone(); }

    static byte[] stop() { return STOP.clone(); }

    /** Standard NIU framing with the official CRC-16 trailer by default. */
    static List<byte[]> videoPackets(byte[] accessUnit) {
        return videoPackets(accessUnit, true);
    }

    /**
     * Standard NIU framing. {@code checksum=true} writes the official CRC-16;
     * {@code false} writes {@code 00 00} in the same two trailer bytes. Header,
     * fragmentation and countdown stay identical.
     */
    static List<byte[]> videoPackets(byte[] accessUnit, boolean checksum) {
        if (accessUnit == null || accessUnit.length == 0) return Collections.emptyList();
        if (accessUnit.length > 0xffffff) throw new IllegalArgumentException("NIU access unit too large");
        int count = (accessUnit.length + MAX_FRAGMENT - 1) / MAX_FRAGMENT;
        List<byte[]> packets = new ArrayList<>(count);
        for (int index = 0; index < count; index++) {
            int start = index * MAX_FRAGMENT;
            int end = Math.min(start + MAX_FRAGMENT, accessUnit.length);
            int chunk = end - start;
            int payloadLength = HEADER_BYTES + chunk + 3;
            ByteArrayOutputStream checked = new ByteArrayOutputStream(4 + HEADER_BYTES + chunk);
            checked.write(0x5a);
            checked.write(0xa5);
            checked.write((payloadLength >>> 8) & 0xff);
            checked.write(payloadLength & 0xff);
            checked.write(0x03);
            checked.write(0x05);
            for (int zero = 0; zero < 6; zero++) checked.write(0);
            checked.write((accessUnit.length >>> 16) & 0xff);
            checked.write((accessUnit.length >>> 8) & 0xff);
            checked.write(accessUnit.length & 0xff);
            int remaining = count - 1 - index;
            checked.write((remaining >>> 8) & 0xff);
            checked.write(remaining & 0xff);
            checked.write(accessUnit, start, chunk);
            byte[] body = checked.toByteArray();
            int crc = checksum ? crc16(body) : 0;
            ByteArrayOutputStream packet = new ByteArrayOutputStream(body.length + 3);
            packet.write(body, 0, body.length);
            packet.write((crc >>> 8) & 0xff);
            packet.write(crc & 0xff);
            packet.write(0x96);
            packets.add(packet.toByteArray());
        }
        return packets;
    }

    /**
     * U3 timestamp + countdown framing:
     * {@code 5A A5 | u16BE(chunk + 16) | 03 05 | u8(fragment index % 255) |
     * u32BE(unix seconds) | u32BE(full access-unit size) | u16BE(chunks remaining) |
     * chunk | CRC16BE | 96}. The CRC is mandatory for this dialect and covers every
     * byte from {@code 5A A5} through the fragment. All fragments of one access unit
     * share exactly the same 32-bit Unix-seconds timestamp.
     */
    static List<byte[]> timestampCountdownPackets(byte[] accessUnit, long unixEpochSeconds) {
        if (accessUnit == null || accessUnit.length == 0) return Collections.emptyList();
        if (accessUnit.length > MAX_ACCESS_UNIT) throw new IllegalArgumentException("NIU access unit too large");
        int count = (accessUnit.length + MAX_FRAGMENT - 1) / MAX_FRAGMENT;
        int timestamp = (int) (unixEpochSeconds & 0xffffffffL);
        List<byte[]> packets = new ArrayList<>(count);
        for (int index = 0; index < count; index++) {
            int start = index * MAX_FRAGMENT;
            int end = Math.min(start + MAX_FRAGMENT, accessUnit.length);
            int chunk = end - start;
            int payloadLength = chunk + TIMESTAMP_COUNTDOWN_TRAILER_BYTES;
            ByteArrayOutputStream checked = new ByteArrayOutputStream(4 + TIMESTAMP_COUNTDOWN_HEADER_BYTES + chunk);
            checked.write(0x5a);
            checked.write(0xa5);
            checked.write((payloadLength >>> 8) & 0xff);
            checked.write(payloadLength & 0xff);
            checked.write(0x03);
            checked.write(0x05);
            checked.write(index % 255);
            writeInt(checked, timestamp);
            writeInt(checked, accessUnit.length);
            int remaining = count - 1 - index;
            checked.write((remaining >>> 8) & 0xff);
            checked.write(remaining & 0xff);
            checked.write(accessUnit, start, chunk);
            byte[] body = checked.toByteArray();
            int crc = crc16(body);
            ByteArrayOutputStream packet = new ByteArrayOutputStream(body.length + 3);
            packet.write(body, 0, body.length);
            packet.write((crc >>> 8) & 0xff);
            packet.write(crc & 0xff);
            packet.write(0x96);
            packets.add(packet.toByteArray());
        }
        return packets;
    }

    /**
     * Patches only the {@code level_idc} byte of SPS NAL units. The input is never
     * mutated and is returned by reference when no change is needed. Clone-on-change
     * preserves the original 3/4-byte Annex-B prefixes, trailing zeros and every other
     * byte. Level 0 means automatic and leaves the encoder SPS untouched.
     */
    static byte[] patchSpsLevel(byte[] accessUnit, int level) {
        if (level == 0 || accessUnit == null || accessUnit.length < 5) return accessUnit;
        byte[] patched = null;
        int at = 0;
        while (true) {
            int start = findStartCode(accessUnit, at);
            if (start < 0) break;
            int prefix = Avc.startLength(accessUnit, start);
            int payload = start + prefix;
            int next = findStartCode(accessUnit, payload);
            int end = next < 0 ? accessUnit.length : next;
            if (payload + 4 <= end && (accessUnit[payload] & 31) == 7
                && (accessUnit[payload + 3] & 0xff) != level) {
                if (patched == null) patched = accessUnit.clone();
                patched[payload + 3] = (byte) level;
            }
            if (next < 0) break;
            at = next;
        }
        return patched != null ? patched : accessUnit;
    }

    // Parameter sets and picture data each start their own length/countdown sequence.
    static List<byte[]> separateParameterSets(byte[] data) {
        int start = findStartCode(data, 0);
        if (start != 0) return Collections.singletonList(data);
        boolean sps = false, pps = false, idr = false;
        ByteArrayOutputStream config = new ByteArrayOutputStream();
        ByteArrayOutputStream picture = new ByteArrayOutputStream();
        while (start >= 0) {
            int payload = start + Avc.startLength(data, start);
            int next = findStartCode(data, payload);
            int end = next < 0 ? data.length : next;
            if (payload >= end) return Collections.singletonList(data);
            int type = data[payload] & 31;
            sps |= type == 7;
            pps |= type == 8;
            idr |= type == 5;
            if (next < 0 && !(sps && pps && idr)) return Collections.singletonList(data);
            (type == 7 || type == 8 ? config : picture).write(data, start, end - start);
            start = next;
        }
        return Arrays.asList(config.toByteArray(), picture.toByteArray());
    }

    private static int findStartCode(byte[] data, int from) {
        for (int index = Math.max(0, from); index + 2 < data.length; index++) {
            if (Avc.startLength(data, index) != 0) return index;
        }
        return -1;
    }

    /**
     * 2025 NX experimental framing: {@code 5A A5 | u16BE(chunk + 16) | 03 05 |
     * u32BE(timestamp) | 4C | u32BE(full length) | u32BE(offset) | chunk | 96}.
     * There is no CRC and no countdown. The caller supplies the timestamp so all
     * fragments of one access unit share exactly the same low 32 bits.
     */
    static List<byte[]> nx2025Packets(byte[] accessUnit, long unixEpochMillis) {
        if (accessUnit == null || accessUnit.length == 0) return Collections.emptyList();
        int count = (accessUnit.length + MAX_FRAGMENT - 1) / MAX_FRAGMENT;
        int timestamp = (int) (unixEpochMillis & 0xffffffffL);
        List<byte[]> packets = new ArrayList<>(count);
        for (int index = 0; index < count; index++) {
            int offset = index * MAX_FRAGMENT;
            int end = Math.min(offset + MAX_FRAGMENT, accessUnit.length);
            int chunk = end - offset;
            int payloadLength = NX2025_HEADER_BYTES + chunk;
            ByteArrayOutputStream packet = new ByteArrayOutputStream(4 + payloadLength);
            packet.write(0x5a);
            packet.write(0xa5);
            packet.write((payloadLength >>> 8) & 0xff);
            packet.write(payloadLength & 0xff);
            packet.write(0x03);
            packet.write(0x05);
            writeInt(packet, timestamp);
            packet.write(0x4c);
            writeInt(packet, accessUnit.length);
            writeInt(packet, offset);
            packet.write(accessUnit, offset, chunk);
            packet.write(0x96);
            packets.add(packet.toByteArray());
        }
        return packets;
    }

    /** CRC-16/... from the official App: init 0xFFFF, reflected poly 0xE32A, no final XOR. */
    static int crc16(byte[] data) {
        int crc = 0xffff;
        for (byte value : data) {
            crc ^= value & 0xff;
            for (int bit = 0; bit < 8; bit++) {
                crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xe32a : crc >>> 1;
            }
        }
        return crc & 0xffff;
    }

    private static void writeInt(ByteArrayOutputStream out, int value) {
        out.write((value >>> 24) & 0xff);
        out.write((value >>> 16) & 0xff);
        out.write((value >>> 8) & 0xff);
        out.write(value & 0xff);
    }

    /** Typed diagnostics only; never carries raw reply bytes. */
    static final class InvalidHeaderException extends IOException {
        InvalidHeaderException() { super("NIU dashboard reply header is invalid"); }
    }

    static final class InvalidLengthException extends IOException {
        final int length;
        InvalidLengthException(int length) {
            super("NIU dashboard reply length is invalid: " + length);
            this.length = length;
        }
    }

    static final class InvalidTailException extends IOException {
        InvalidTailException() { super("NIU dashboard reply tail is invalid"); }
    }

    static final class IncompleteFrameException extends EOFException {
        final int received;
        final int expected;
        IncompleteFrameException(int received, int expected) {
            super("NIU dashboard reply is incomplete");
            this.received = received;
            this.expected = expected;
        }
    }

    /** Reads one whole {@code 5A A5} reply and returns its payload without the trailing 0x96. */
    static byte[] readReply(InputStream in) throws IOException {
        byte[] header = readHeader(in);
        int length = ((header[2] & 0xff) << 8) | (header[3] & 0xff);
        if (length <= 0 || length > MAX_FRAME_LENGTH) {
            throw new InvalidLengthException(length);
        }
        byte[] payload = new byte[length];
        readFully(in, payload);
        return payload;
    }

    /**
     * Reads and validates one complete reply frame. The returned payload excludes the
     * type/subtype/sequence prefix, the CRC and the trailing {@code 0x96}.
     *
     * <p>The shape (magic, length, tail) is always validated. The CRC is reported but
     * not enforced here because a few vendor dashboards use a request-derived CRC for
     * their 14-byte {@code 06 09} heartbeat; the strict session accepts that single
     * exception by shape and rejects every other invalid checksum.
     */
    static Reply readFrame(InputStream in) throws IOException {
        return readFrame(in, false);
    }

    static Reply readFrame(InputStream in, boolean phoneHotspot) throws IOException {
        byte[] header = readHeader(in);
        int length = ((header[2] & 0xff) << 8) | (header[3] & 0xff);
        if (length < (phoneHotspot ? 5 : 6) || length > MAX_FRAME_LENGTH) {
            throw new InvalidLengthException(length);
        }
        byte[] body = new byte[length];
        readFully(in, body);
        if ((body[length - 1] & 0xff) != 0x96) {
            throw new InvalidTailException();
        }
        int actual = ((body[length - 3] & 0xff) << 8) | (body[length - 2] & 0xff);
        byte[] checked = new byte[4 + length - 3];
        System.arraycopy(header, 0, checked, 0, 4);
        System.arraycopy(body, 0, checked, 4, length - 3);
        boolean checksumValid = crc16(checked) == actual;
        int type = body[0] & 0xff;
        int subtype = body[1] & 0xff;
        // Only a complete, CRC-checked phone start reply may omit sequence/status.
        if (length == 5 && (type != 6 || (subtype != 7 && subtype != 9))) throw new InvalidLengthException(length);
        int sequence = length == 5 ? 0 : body[2] & 0xff;
        byte[] payload = length == 5 ? new byte[0] : Arrays.copyOfRange(body, 3, length - 3);
        return new Reply(type, subtype, sequence, payload, checksumValid, true, 4 + length);
    }

    /**
     * Lenient parser for the legacy reader path. It keeps consuming the historical
     * body (including its trailer) without requiring CRC or a 0x96 tail, so older
     * dashboards and existing captured replies keep working by default.
     */
    static Reply parseReply(byte[] body) {
        if (body == null || body.length < 2) return new Reply(0, 0, 0, new byte[0], false, false, body == null ? 0 : 4 + body.length);
        int type = body[0] & 0xff;
        int subtype = body[1] & 0xff;
        int sequence = body.length >= 3 ? body[2] & 0xff : 0;
        int totalLength = 4 + body.length;
        byte[] payload = body.length >= 6
            ? Arrays.copyOfRange(body, 3, body.length - 3)
            : new byte[0];
        boolean tailValid = body.length >= 1 && (body[body.length - 1] & 0xff) == 0x96;
        boolean checksumValid = false;
        if (body.length >= 6 && tailValid) {
            int actual = ((body[body.length - 3] & 0xff) << 8) | (body[body.length - 2] & 0xff);
            byte[] checked = new byte[4 + body.length - 3];
            checked[0] = 0x5a;
            checked[1] = (byte) 0xa5;
            int length = body.length;
            checked[2] = (byte) ((length >>> 8) & 0xff);
            checked[3] = (byte) (length & 0xff);
            System.arraycopy(body, 0, checked, 4, length - 3);
            checksumValid = crc16(checked) == actual;
        }
        return new Reply(type, subtype, sequence, payload, checksumValid, tailValid, totalLength);
    }

    private static byte[] readHeader(InputStream in) throws IOException {
        byte[] header = new byte[4];
        readFully(in, header);
        if ((header[0] & 0xff) != 0x5a || (header[1] & 0xff) != 0xa5) {
            throw new InvalidHeaderException();
        }
        return header;
    }

    private static void readFully(InputStream in, byte[] target) throws IOException {
        int offset = 0;
        while (offset < target.length) {
            int read = in.read(target, offset, target.length - offset);
            if (read < 0) {
                if (offset == 0) throw new EOFException("NIU dashboard closed the connection");
                throw new IncompleteFrameException(offset, target.length);
            }
            offset += read;
        }
    }

    /** One parsed reply frame. Payload data is retained for validation only. */
    static final class Reply {
        final int type;
        final int subtype;
        final int sequence;
        final byte[] payload;
        final boolean checksumValid;
        final boolean tailValid;
        final int totalLength;

        Reply(int type, int subtype, int sequence, byte[] payload, boolean checksumValid,
              boolean tailValid, int totalLength) {
            this.type = type;
            this.subtype = subtype;
            this.sequence = sequence;
            this.payload = payload;
            this.checksumValid = checksumValid;
            this.tailValid = tailValid;
            this.totalLength = totalLength;
        }

        boolean isAck() { return type == 0x06 && subtype == 0x07 && sequence == 0; }

        boolean isStopReply() {
            return type == 0x06 && subtype == 0x08 && sequence == 0 && payload.length == 1
                && checksumValid && tailValid;
        }

        boolean isHeartbeat() { return type == 0x06 && subtype == 0x09 && sequence == 0; }

        /** Valid {@code 05 09 seq=0} handshake echo carrying {@code 00 00 00 01}. */
        boolean isHandshakeEcho() {
            return type == 0x05 && subtype == 0x09 && sequence == 0
                && payload.length == 4 && payload[0] == 0 && payload[1] == 0
                && payload[2] == 0 && payload[3] == 1;
        }

        /**
         * Some vendor dashboards derive the 14-byte heartbeat checksum from the request
         * instead of the response. Only this exact shape is allowed past CRC validation.
         */
        boolean isVendorHeartbeatException() {
            return tailValid && totalLength == 14 && type == 0x06 && subtype == 0x09 && sequence == 0;
        }
    }
}
