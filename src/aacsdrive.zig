//! Reading the volume ID (IDv) off a drive: the AACS drive-authentication handshake and `READ DISC
//! STRUCTURE` format 0x80 (AACS Common Cryptographic Elements book §4.3, "Bus Encryption"; aacskeys and
//! libaacs implement the same six commands).
//!
//!     AGID                        REPORT KEY  fmt 0
//!     host certificate + nonce    SEND KEY    fmt 1
//!     drive certificate + nonce   REPORT KEY  fmt 1
//!     drive key point             REPORT KEY  fmt 2
//!     host key point + signature  SEND KEY    fmt 2   (ECDSA over SHA-1(drive nonce ‖ host key point))
//!     volume ID + CMAC            READ DISC STRUCTURE fmt 0x80
//!     AGID invalidated            REPORT KEY  fmt 0x3F
//!
//! The bus key is the low 128 bits of the x coordinate of host key · drive key point; the drive's CMAC of
//! the volume ID under it is checked, which is what proves the volume ID (and the whole exchange).
//!
//! Also here: the media key from the disc's MKB (with a processing key), and the keys text file. Those are
//! the other half of a volume unique key: VUK = AES-G(media key, volume ID).
//!
//! Pure logic: the device is any `Device` (the real one is `aacsdrv.zig`), so the protocol is tested
//! against a simulated drive.

const std = @import("std");
const aacs = @import("aacs.zig");
const ec = @import("aacs_ec.zig");

const cmac = std.crypto.auth.cmac;
const Sha1 = std.crypto.hash.Sha1;
const testing = std.testing;

// ---- the device --------------------------------------------------------------------------------------------

/// The direction of the data of one command (the values aacsdrv.h uses).
pub const Dir = enum(c_int) { in = 0, out = 1, none = 2 };

/// One SCSI/MMC channel. `aacsdrv.zig` wraps the real drive; the tests use a simulated one.
pub const Device = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Sends one 16-byte CDB. `buf` holds `dir == .out`'s payload, and receives `dir == .in`'s.
        cmd: *const fn (ctx: *anyopaque, cdb: *const [16]u8, buf: []u8, dir: Dir) Error!void,
    };

    pub const Error = error{
        /// The command could not be sent (the device went away, no permission, …).
        Io,
        /// The drive answered CHECK CONDITION: a command failed, e.g. it refused a revoked certificate.
        CheckCondition,
        /// The command is not one this channel can carry (macOS only carries the three AACS ones).
        Unsupported,
    };
};

/// A host private key and certificate (the AACS host certificate, 92 bytes), from the keys file.
pub const Host = struct {
    private_key: [20]u8,
    certificate: [92]u8,
};

pub const Vid = struct {
    id: [16]u8,
    /// The bus key the exchange established (seen in the log; nothing above needs it).
    bus_key: [16]u8,
};

pub const Err = Device.Error || error{
    /// The drive refused our host certificate: its MKB revokes it. No other command will work either.
    Revoked,
    /// Every AGID is in use (another program has the drive open, or an earlier run leaked them all).
    AgidBusy,
    /// The drive refused another command of the exchange (not AACS, wrong media, bad state).
    Refused,
    /// The private key and the certificate do not go together.
    BadKey,
    /// The volume ID did not match its CMAC under the bus key.
    Unverified,
};

fn reportKeyCdb(format: u8, agid: u8, address: u32, block_count: u8, len: usize) [16]u8 {
    var c: [16]u8 = @splat(0);
    c[0] = 0xA4; // REPORT KEY
    c[2] = @truncate(address >> 24);
    c[3] = @truncate(address >> 16);
    c[4] = @truncate(address >> 8);
    c[5] = @truncate(address);
    c[6] = block_count;
    c[7] = 0x02; // key class: AACS
    c[8] = @truncate(len >> 8);
    c[9] = @truncate(len);
    c[10] = (agid << 6) | (format & 0x3F);
    return c;
}

fn sendKeyCdb(format: u8, agid: u8, len: usize) [16]u8 {
    var c: [16]u8 = @splat(0);
    c[0] = 0xA3; // SEND KEY
    c[7] = 0x02; // key class: AACS
    c[8] = @truncate(len >> 8);
    c[9] = @truncate(len);
    c[10] = (agid << 6) | (format & 0x3F);
    return c;
}

fn readDiscStructureCdb(format: u8, agid: u8, len: usize) [16]u8 {
    var c: [16]u8 = @splat(0);
    c[0] = 0xAD; // READ DISC STRUCTURE
    c[1] = 0x00; // media type: HD DVD (a DVD). Blu-ray would be 1.
    c[7] = format;
    c[8] = @truncate(len >> 8);
    c[9] = @truncate(len);
    c[10] = agid << 6;
    return c;
}

/// The drive's answer to REPORT KEY format 0: byte 7's top two bits.
fn agidOf(buf: *const [8]u8) u8 {
    return (buf[7] >> 6) & 0x03;
}

pub fn invalidate(dev: Device, agid: u8) Device.Error!void {
    var buf: [2]u8 = @splat(0);
    try dev.vtable.cmd(dev.ctx, &reportKeyCdb(0x3F, agid, 0, 0, buf.len), &buf, .in);
}

/// The volume ID, and the bus key the handshake established (the drive's CMAC under it is verified).
pub fn readVid(dev: Device, host: Host, nonce: *const [20]u8) Err!Vid {
    // An AGID to attach the exchange to. Four exist per drive; a leaked one (a crashed run) is cleared by
    // invalidating all four before asking for one (aacskeys calls this pre-invalidation).
    invalidate(dev, 0) catch {};
    invalidate(dev, 1) catch {};
    invalidate(dev, 2) catch {};
    invalidate(dev, 3) catch {};

    var agid_buf: [8]u8 = @splat(0);
    dev.vtable.cmd(dev.ctx, &reportKeyCdb(0x00, 0, 0, 0, agid_buf.len), &agid_buf, .in) catch |e| switch (e) {
        error.CheckCondition => return error.AgidBusy,
        else => return e,
    };
    const agid = agidOf(&agid_buf);
    defer invalidate(dev, agid) catch {}; // every exit path, including errors

    // 1. Our certificate and challenge.
    var chal: [116]u8 = @splat(0);
    chal[1] = 0x72;
    @memcpy(chal[4..24], nonce);
    @memcpy(chal[24..116], &host.certificate);
    // The drive checks our certificate here against its own MKB (its P-MKB): a CHECK CONDITION is a
    // revocation, and nothing further will be accepted.
    dev.vtable.cmd(dev.ctx, &sendKeyCdb(0x01, agid, chal.len), &chal, .out) catch |e| switch (e) {
        error.CheckCondition => return error.Revoked,
        else => return e,
    };

    // 2. The drive's certificate and its own challenge.
    var drive_cert: [116]u8 = @splat(0);
    dev.vtable.cmd(dev.ctx, &reportKeyCdb(0x01, agid, 0, 0, drive_cert.len), &drive_cert, .in) catch |e| switch (e) {
        error.CheckCondition => return error.Refused,
        else => return e,
    };
    const drive_nonce = drive_cert[4..24];

    // 3. The drive's key point (and its signature, which the volume ID's CMAC makes unnecessary to check).
    var drive_key: [84]u8 = @splat(0);
    dev.vtable.cmd(dev.ctx, &reportKeyCdb(0x02, agid, 0, 0, drive_key.len), &drive_key, .in) catch |e| switch (e) {
        error.CheckCondition => return error.Refused,
        else => return e,
    };
    const drive_point: *const [40]u8 = drive_key[4..44];

    // 4. Our key point, signed with the drive's challenge (AACS signs the challenge followed by the point).
    const host_point = ec.publicKey(&host.private_key) orelse return error.BadKey;
    const reply = signReply(host.private_key, drive_nonce, &host_point) orelse return error.BadKey;
    var send: [84]u8 = @splat(0);
    @memcpy(send[4..44], &host_point);
    @memcpy(send[44..84], &reply);
    dev.vtable.cmd(dev.ctx, &sendKeyCdb(0x02, agid, send.len), &send, .out) catch |e| switch (e) {
        error.CheckCondition => return error.Refused,
        else => return e,
    };

    // 5. The bus key, and the volume ID it protects.
    const bus_key = ec.busKey(&host.private_key, drive_point) orelse return error.BadKey;

    var rs: [36]u8 = @splat(0);
    dev.vtable.cmd(dev.ctx, &readDiscStructureCdb(0x80, agid, rs.len), &rs, .in) catch |e| switch (e) {
        error.CheckCondition => return error.Refused,
        else => return e,
    };
    const id: [16]u8 = rs[4..20].*;

    var want: [16]u8 = undefined;
    cmac.CmacAes128.create(&want, &id, &bus_key);
    if (!std.mem.eql(u8, &want, rs[20..36])) return error.Unverified;

    return .{ .id = id, .bus_key = bus_key };
}

/// ECDSA over SHA-1(drive nonce ‖ host key point), as raw r‖s.
fn signReply(priv: [20]u8, drive_nonce: []const u8, host_point: *const [40]u8) ?[40]u8 {
    var msg: [20]u8 = undefined;
    var hasher = Sha1.init(.{});
    hasher.update(drive_nonce);
    hasher.update(host_point);
    hasher.final(&msg);
    return ec.sign(&priv, &msg);
}

// ---- media key from the MKB --------------------------------------------------------------------------------

/// The "Media Key Data Verification" value (MKB record 0x81): the media key decrypts it into this.
pub const mkb_magic = [8]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF };

/// One MKB record's bytes (`type`, 3-byte big-endian length, payload), or null.
fn record(mkb: []const u8, ty: u8) ?[]const u8 {
    var pos: usize = 0;
    while (pos + 4 <= mkb.len) {
        const len = (@as(usize, mkb[pos + 1]) << 16) | (@as(usize, mkb[pos + 2]) << 8) | mkb[pos + 3];
        if (len < 4 or pos + len > mkb.len) return null; // broken record
        if (mkb[pos] == ty) return mkb[pos..][0..len];
        pos += len;
    }
    return null;
}

/// The media key (Km) of the disc whose MKB is `mkb`, from any of the processing keys: each C-value
/// (record 0x05) is decrypted under a key whose last 4 bytes are then XORed with the entry's uv (record
/// 0x04), and the result must decrypt the verification value (record 0x81). Media keys are shared by every
/// disc of one MKB generation, so a handful of published processing keys covers every HD DVD.
///
/// Device keys (the subset-difference tree walk) are not handled: HD DVDs stop at MKBv ~10, which the
/// processing keys released for those generations cover.
pub fn mediaKey(mkb: []const u8, processing_keys: []const [16]u8) ?[16]u8 {
    const esd = record(mkb, 0x04) orelse return null; // Explicit Subset-Difference: u_mask_number + uv per entry
    const cvs = record(mkb, 0x05) orelse return null; // the C-values
    const mkdv = record(mkb, 0x81) orelse return null; // the verification value
    if (esd.len < 4 or cvs.len < 4 or mkdv.len < 20) return null;

    const n = @min((esd.len - 4) / 5, (cvs.len - 4) / 16);
    const check = mkdv[4..20].*;

    for (processing_keys) |pk| {
        for (0..n) |j| {
            const uv = esd[4 + j * 5 + 1 ..][0..4];
            var km = aacs.aesD(pk, cvs[4 + j * 16 ..][0..16].*);
            for (0..4) |i| km[12 + i] ^= uv[i];
            const v = aacs.aesD(km, check);
            if (std.mem.eql(u8, v[0..8], &mkb_magic)) return km;
        }
    }
    return null;
}

// ---- the keys file -----------------------------------------------------------------------------------------

/// What a keys file may hold. Neither is a disc key: the media key above is generation-wide and the host
/// keys identify a player, so the same two kinds of line serve every disc.
pub const Keys = struct {
    host: ?Host = null,
    processing: [16][16]u8 = undefined,
    n_processing: usize = 0,

    pub fn processingKeys(k: *const Keys) []const [16]u8 {
        return k.processing[0..k.n_processing];
    }
};

fn stripHexPrefix(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) return s[2..];
    return s;
}

fn hexField(s_in: []const u8, out: []u8) bool {
    // "NAME = 0x…" (libaacs's style) or just "0x…"
    var s = s_in;
    if (std.mem.indexOfScalar(u8, s, '=')) |eq| s = s[eq + 1 ..];
    const t = stripHexPrefix(std.mem.trim(u8, s, " \t"));
    if (t.len != out.len * 2) return false;
    _ = std.fmt.hexToBytes(out, t) catch return false;
    return true;
}

/// Parses a keys file, libaacs's KEYDB syntax for these lines (no disc ID: they are not per disc):
///
///     | HC | HOST_PRIV_KEY = 0x…40 hex… | HOST_CERT = 0x…184 hex…
///     | PK | 0x…32 hex…
///
/// `;` and `#` start a comment; unknown lines are ignored.
pub fn parseKeys(text: []const u8) Keys {
    var k: Keys = .{};
    var priv: ?[20]u8 = null;
    var cert: ?[92]u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const l = std.mem.trim(u8, line, " \t\r");
        if (l.len == 0 or l[0] == ';' or l[0] == '#') continue;

        // A bare hex line: the plain two-file form (private key, then certificate; one key per line). The
        // length says which is which, so one parser reads every file a key tool writes.
        if (std.mem.indexOfScalar(u8, l, '|') == null) {
            // A plain line, possibly with a trailing comment ("… ; v3"): the hex is what comes first.
            var t = l;
            if (std.mem.indexOfScalar(u8, t, ';')) |c| t = t[0..c];
            t = std.mem.trim(u8, t, " \t");
            const hex = stripHexPrefix(t);
            switch (hex.len) {
                40 => {
                    var v: [20]u8 = undefined;
                    if (hexField(hex, &v)) priv = v;
                },
                184 => {
                    var v: [92]u8 = undefined;
                    if (hexField(hex, &v)) cert = v;
                },
                32 => {
                    if (k.n_processing == k.processing.len) continue;
                    if (!hexField(hex, &k.processing[k.n_processing])) continue;
                    k.n_processing += 1;
                },
                else => {},
            }
            continue;
        }

        var fields: [4][]const u8 = undefined;
        var nf: usize = 0;
        var it = std.mem.splitScalar(u8, l, '|');
        while (it.next()) |tok| {
            const t = std.mem.trim(u8, tok, " \t");
            if (t.len == 0) continue;
            if (nf == fields.len) break;
            fields[nf] = t;
            nf += 1;
        }
        if (nf == 0) continue;

        if (std.ascii.eqlIgnoreCase(fields[0], "HC")) {
            if (nf < 3) continue;
            var v: [20]u8 = undefined;
            var c: [92]u8 = undefined;
            if (!hexField(fields[1], &v) or !hexField(fields[2], &c)) continue;
            priv = v;
            cert = c;
        } else if (std.ascii.eqlIgnoreCase(fields[0], "PK")) {
            if (nf < 2 or k.n_processing == k.processing.len) continue;
            if (!hexField(fields[1], &k.processing[k.n_processing])) continue;
            k.n_processing += 1;
        }
    }
    if (priv != null and cert != null) k.host = .{ .private_key = priv.?, .certificate = cert.? };
    return k;
}

/// Adds `src`'s keys to `dst` (the first host key wins, processing keys accumulate). Later files of a
/// search fill in what earlier ones lack.
pub fn merge(dst: *Keys, src: Keys) void {
    if (dst.host == null) dst.host = src.host;
    for (src.processingKeys()) |pk| {
        if (dst.n_processing == dst.processing.len) return;
        dst.processing[dst.n_processing] = pk;
        dst.n_processing += 1;
    }
}

// ---- tests -------------------------------------------------------------------------------------------------

fn h(s: []const u8) [20]u8 {
    var out: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

fn h16(s: []const u8) [16]u8 {
    var out: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

fn h92(s: u8) [92]u8 {
    return @splat(s);
}

/// AES-128 in the encryption direction (only the tests need it, to build an MKB).
fn aesE(key: [16]u8, d: [16]u8) [16]u8 {
    const Aes = std.crypto.core.aes.Aes128;
    var out: [16]u8 = undefined;
    Aes.initEnc(key).encrypt(&out, &d);
    return out;
}

/// A host certificate for a private key: the fields the drive (and the mock below) reads.
fn certFor(priv: *const [20]u8) [92]u8 {
    var c: [92]u8 = @splat(0);
    c[0] = 0x02;
    c[1] = 0x00;
    c[3] = 0x5C; // 92: the certificate's length
    const point = ec.publicKey(priv).?;
    @memcpy(c[12..32], point[0..20]);
    @memcpy(c[32..52], point[20..40]);
    return c;
}

/// A drive that speaks the six commands, with its own key pair, so the exchange (and our ECDSA signature)
/// is checked without hardware.
const Mock = struct {
    drive_priv: [20]u8,
    drive_nonce: [20]u8,
    vid: [16]u8,
    bad_mac: bool = false,
    /// The drive's MKB has revoked the host certificate (it refuses SEND KEY, format 1).
    revoke: bool = false,
    /// Every AGID is in use (REPORT KEY, format 0, fails).
    agid_busy: bool = false,

    host_nonce: [20]u8 = @splat(0),
    host_cert: [92]u8 = @splat(0),
    bus_key: ?[16]u8 = null,
    agid_valid: bool = false,
    agid: u8 = 0,

    fn cmd(ctx: *anyopaque, cdb: *const [16]u8, buf: []u8, dir: Dir) Device.Error!void {
        const m: *Mock = @ptrCast(@alignCast(ctx));
        _ = dir;
        switch (cdb[0]) {
            0xA4 => switch (cdb[10] & 0x3F) {
                0x00 => { // report AGID
                    if (m.agid_busy) return error.CheckCondition;
                    if (buf.len < 8) return error.Io;
                    m.agid_valid = true;
                    m.agid = 2; // like a drive with 3 AGIDs
                    @memset(buf, 0);
                    buf[7] = m.agid << 6;
                },
                0x01 => { // drive certificate + challenge
                    if (buf.len < 116) return error.Io;
                    @memset(buf, 0);
                    @memcpy(buf[4..24], &m.drive_nonce);
                    @memcpy(buf[24..116], &h92(0x11));
                },
                0x02 => { // drive key point (+ signature; this side does not check it)
                    if (buf.len < 84) return error.Io;
                    @memset(buf, 0);
                    const point = ec.publicKey(&m.drive_priv).?;
                    @memcpy(buf[4..44], &point);
                },
                0x3F => {
                    if (m.agid_valid and (cdb[10] >> 6) & 3 == m.agid) m.agid_valid = false;
                },
                else => return error.Unsupported,
            },
            0xA3 => switch (cdb[10] & 0x3F) {
                0x01 => { // host certificate + challenge
                    if (m.revoke) return error.CheckCondition; // the drive's P-MKB revokes it
                    if (buf.len < 116) return error.Io;
                    if (!m.agid_valid) return error.CheckCondition;
                    @memcpy(&m.host_nonce, buf[4..24]);
                    @memcpy(&m.host_cert, buf[24..116]);
                },
                0x02 => { // host key point + signature: the drive verifies it
                    if (buf.len < 84) return error.Io;
                    if (!m.agid_valid or (cdb[10] >> 6) & 3 != m.agid) return error.CheckCondition;

                    var msg: [20]u8 = undefined;
                    var s = Sha1.init(.{});
                    s.update(&m.drive_nonce);
                    s.update(buf[4..44]);
                    s.final(&msg);

                    var host_point: [40]u8 = undefined;
                    @memcpy(host_point[0..20], m.host_cert[12..32]);
                    @memcpy(host_point[20..40], m.host_cert[32..52]);
                    const sig: *const [40]u8 = buf[44..84];
                    if (!ec.verify(&host_point, &msg, sig)) return error.CheckCondition;

                    m.bus_key = ec.busKey(&m.drive_priv, &host_point) orelse return error.CheckCondition;
                },
                else => return error.Unsupported,
            },
            0xAD => { // volume ID + its CMAC under the bus key
                if (cdb[7] != 0x80 or buf.len < 36) return error.Unsupported;
                const bus = m.bus_key orelse return error.CheckCondition;
                @memset(buf, 0);
                @memcpy(buf[4..20], &m.vid);
                cmac.CmacAes128.create(buf[20..36], &m.vid, &bus);
                if (m.bad_mac) buf[20] ^= 1;
            },
            else => return error.Unsupported,
        }
    }

    fn device(m: *Mock) Device {
        return .{ .ctx = m, .vtable = &.{ .cmd = cmd } };
    }
};

test "drive authentication: reads the volume ID, and the CMAC proves it" {
    const host_priv = h("112233445566778899AABBCCDDEEFF0011223344");
    const host: Host = .{ .private_key = host_priv, .certificate = certFor(&host_priv) };
    var mock: Mock = .{
        .drive_priv = h("000000000000000000000000FEDCBA0987654321"),
        .drive_nonce = h("FEDCBA98765432100123456789ABCDEF01234567"),
        .vid = h16("00112233445566778899AABBCCDDEEFF"),
    };

    const nonce = h("0123456789ABCDEF0123456789ABCDEF01234567");
    const got = try readVid(mock.device(), host, &nonce);

    try testing.expectEqualSlices(u8, &mock.vid, &got.id);
    // Both sides computed the same bus key, from opposite ends of the same exchange.
    try testing.expect(mock.bus_key != null);
    try testing.expectEqualSlices(u8, &mock.bus_key.?, &got.bus_key);
    // The drive saw our nonce, and the exchange is over: the AGID is invalidated.
    try testing.expectEqualSlices(u8, &nonce, &mock.host_nonce);
    try testing.expect(!mock.agid_valid);
}

test "drive authentication: a volume ID that does not match its CMAC is rejected" {
    const host_priv = h("112233445566778899AABBCCDDEEFF0011223344");
    const host: Host = .{ .private_key = host_priv, .certificate = certFor(&host_priv) };
    var mock: Mock = .{
        .drive_priv = h("000000000000000000000000FEDCBA0987654321"),
        .drive_nonce = h("FEDCBA98765432100123456789ABCDEF01234567"),
        .vid = h16("00112233445566778899AABBCCDDEEFF"),
        .bad_mac = true,
    };

    const nonce: [20]u8 = @splat(7);
    try testing.expectError(error.Unverified, readVid(mock.device(), host, &nonce));
    try testing.expect(!mock.agid_valid); // still cleaned up
}

test "drive authentication: a revoked host certificate is reported as such" {
    const host_priv = h("112233445566778899AABBCCDDEEFF0011223344");
    const host: Host = .{ .private_key = host_priv, .certificate = certFor(&host_priv) };
    var mock: Mock = .{
        .drive_priv = h("000000000000000000000000FEDCBA0987654321"),
        .drive_nonce = @splat(0),
        .vid = h16("00112233445566778899AABBCCDDEEFF"),
        .revoke = true,
    };
    const nonce: [20]u8 = @splat(1);
    try testing.expectError(error.Revoked, readVid(mock.device(), host, &nonce));
    try testing.expect(!mock.agid_valid); // the AGID is still given back
}

test "drive authentication: no free AGID is its own failure" {
    const host_priv = h("112233445566778899AABBCCDDEEFF0011223344");
    const host: Host = .{ .private_key = host_priv, .certificate = certFor(&host_priv) };
    var mock: Mock = .{
        .drive_priv = h("000000000000000000000000FEDCBA0987654321"),
        .drive_nonce = @splat(0),
        .vid = h16("00112233445566778899AABBCCDDEEFF"),
        .agid_busy = true,
    };
    const nonce: [20]u8 = @splat(1);
    try testing.expectError(error.AgidBusy, readVid(mock.device(), host, &nonce));
}

test "media key: a synthetic MKB, and the generation's processing key" {
    // A one-entry MKB: pick a media key and a uv, encrypt the verification value under the media key, and
    // the C-value under the processing key.
    const pk = h16("09F911029D74E35BD84156C5635688C0");
    const km = h16("00112233445566778899AABBCCDDEEFF");
    const uv = [4]u8{ 0x00, 0x00, 0x00, 0x49 };

    // C = AES-128E(pk, Km with its last 4 bytes XORed with uv); the reader undoes exactly that.
    var kmc = km;
    for (0..4) |i| kmc[12 + i] ^= uv[i];
    const c = aesE(pk, kmc);

    // The verification value: what the media key decrypts into the magic.
    var plain: [16]u8 = @splat(0);
    @memcpy(plain[0..8], &mkb_magic);
    const check = aesE(km, plain);

    var mkb: [4 + 5 + (4 + 16) + (4 + 16)]u8 = undefined;
    var pos: usize = 0;
    // record 0x04: uv list (u_mask_number, uv)
    mkb[pos..][0..4].* = .{ 0x04, 0x00, 0x00, 4 + 5 };
    mkb[pos + 4] = 0x02;
    @memcpy(mkb[pos + 5 ..][0..4], &uv);
    pos += 4 + 5;
    // record 0x05: the C-values
    mkb[pos..][0..4].* = .{ 0x05, 0x00, 0x00, 4 + 16 };
    @memcpy(mkb[pos + 4 ..][0..16], &c);
    pos += 4 + 16;
    // record 0x81: the verification value
    mkb[pos..][0..4].* = .{ 0x81, 0x00, 0x00, 4 + 16 };
    @memcpy(mkb[pos + 4 ..][0..16], &check);

    try testing.expectEqualSlices(u8, &km, &mediaKey(&mkb, &.{pk}).?);
    // A key of another generation finds nothing.
    try testing.expect(mediaKey(&mkb, &.{h16("455FE10422CA29C4933F95052B792AB2")}) == null);
}

test "keys file: the plain two-line form (a key per line) and merging files" {
    // What a key tool writes: the private key and certificate as bare hex lines, and one key per line.
    const text =
        "; plain form\n" ++
        "1122334455667788990011223344556677889900" ++ "\n" ++
        "0200005C00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" ++ "\n" ++
        "455FE10422CA29C4933F95052B792AB2" ++ "\n";
    const k = parseKeys(text);
    try testing.expect(k.host != null);
    try testing.expectEqual(@as(u8, 0x11), k.host.?.private_key[0]);
    try testing.expectEqual(@as(u8, 0x5C), k.host.?.certificate[3]);
    try testing.expectEqual(@as(usize, 1), k.n_processing);

    // A second file's keys accumulate; the first host key stays.
    var merged = k;
    merge(&merged, parseKeys("| PK | 0x09F911029D74E35BD84156C5635688C0\n"));
    try testing.expectEqual(@as(usize, 2), merged.n_processing);
    try testing.expectEqual(@as(u8, 0x11), merged.host.?.private_key[0]);
}

test "keys file: host key and processing keys" {
    const text =
        \\; not a disc key
        \\| HC | HOST_PRIV_KEY = 0x11223344556677889900AABBCCDDEEFF00112233 | HOST_CERT = 0x0200005C00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000
        \\| PK | 0x09F911029D74E35BD84156C5635688C0
        \\| PK | 455FE10422CA29C4933F95052B792AB2
        \\| XX | ignored
        \\
    ;
    const k = parseKeys(text);
    try testing.expect(k.host != null);
    try testing.expectEqual(@as(u8, 0x11), k.host.?.private_key[0]);
    try testing.expectEqual(@as(usize, 2), k.n_processing);
    try testing.expectEqual(@as(u8, 0x45), k.processingKeys()[1][0]);
}
