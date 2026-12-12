//! The elliptic curve AACS uses for drive authentication (Common Cryptographic Elements book §4.3): a
//! 160-bit curve over a prime field, with AACS's own p, a, b, generator and order — not a NIST curve, so
//! `std.crypto.ecc` cannot be used. Point coordinates are big-endian 20-byte integers on the wire.
//!
//! Only what reading a volume ID needs: the host signs `nonce || host key point` with its private key, and
//! the bus key is the low 128 bits of the x coordinate of `host key · drive key point`. Verifying the drive's
//! certificate is left out (the volume ID's CMAC under the bus key is the end-to-end check, and it does not
//! depend on the drive's certificate), but `verify` is here for the tests.
//!
//! Field and scalar arithmetic go through Zig's arbitrary-width integers (`u320` products reduced modulo the
//! 160-bit prime/order): one handshake is a few hundred point operations, i.e. milliseconds, once per disc.
//!
//! Pure logic, no VLC dependency.

const std = @import("std");

/// The field prime, the curve's `a` (-3) and `b` (y² = x³ + ax + b), all from the AACS books.
pub const p: u160 = 0x9dc9d81355ecceb560bdb09ef9eae7c479a7d7df;
const a: u160 = p - 3;
const b: u160 = 0x402dad3ec1cbcd165248d68e1245e0c4daacb1d8;

/// The generator and the order of the group it generates (cofactor 1).
const gx: u160 = 0x2e64fc22578351e6f4cca7eb81d0a4bdc54ccec6;
const gy: u160 = 0x914a25dd05442889db455c7f23c9a0707f5cbb9;
pub const order: u160 = 0x9dc9d81355ecceb560bdc44f54817b2c7f5ab017;

const base: ?Point = .{ .x = gx, .y = gy };

/// A point in affine coordinates. `null` is the point at infinity.
pub const Point = struct { x: u160, y: u160 };

// ---- field arithmetic (mod p) -----------------------------------------------------------------------------

fn fmul(x: u160, y: u160) u160 {
    const prod: u320 = @as(u320, x) * @as(u320, y);
    return @intCast(prod % @as(u320, p));
}

fn fadd(x: u160, y: u160) u160 {
    return @intCast((@as(u320, x) + @as(u320, y)) % @as(u320, p));
}

fn fsub(x: u160, y: u160) u160 {
    const d: u320 = if (x >= y) @as(u320, x) - y else @as(u320, x) + p - y;
    return @intCast(d % @as(u320, p));
}

fn fpow(x: u160, e: u160) u160 {
    var r: u160 = 1;
    var bs = x;
    var n = e;
    while (n != 0) : (n >>= 1) {
        if (n & 1 != 0) r = fmul(r, bs);
        bs = fmul(bs, bs);
    }
    return r;
}

/// x⁻¹ (Fermat: x^(p-2)); 0 for 0.
fn finv(x: u160) u160 {
    return fpow(x, p - 2);
}

// ---- point arithmetic -------------------------------------------------------------------------------------

pub fn onCurve(q: Point) bool {
    // y² == x³ - 3x + b
    const lhs = fmul(q.y, q.y);
    const x2 = fmul(q.x, q.x);
    const rhs = fadd(fsub(fmul(x2, q.x), fmul(3, q.x)), b);
    return lhs == rhs;
}

pub fn padd(x: ?Point, y: ?Point) ?Point {
    const P = x orelse return y;
    const Q = y orelse return P;

    if (P.x == Q.x) {
        // Same x: either the same point (and adding is a doubling), or opposites (infinity).
        if ((@as(u320, P.y) + @as(u320, Q.y)) % @as(u320, p) == 0) return null;
        return pdbl(P);
    }
    // λ = (yQ - yP) / (xQ - xP)
    const l = fmul(fsub(Q.y, P.y), finv(fsub(Q.x, P.x)));
    const x3 = fsub(fsub(fmul(l, l), P.x), Q.x);
    return .{ .x = x3, .y = fsub(fmul(l, fsub(P.x, x3)), P.y) };
}

pub fn pdbl(q: ?Point) ?Point {
    const P = q orelse return null;
    if (P.y == 0) return null;
    // λ = (3x² + a) / 2y
    const num = fadd(fmul(3, fmul(P.x, P.x)), a);
    const den = fmul(2, P.y);
    const l = fmul(num, finv(den));
    const x3 = fsub(fsub(fmul(l, l), P.x), P.x);
    return .{ .x = x3, .y = fsub(fmul(l, fsub(P.x, x3)), P.y) };
}

/// k·P by double-and-add, most significant bit first.
pub fn pmul(k: u160, q: ?Point) ?Point {
    const P = q orelse return null;
    if (k == 0) return null;

    var bit: u160 = 1; // the highest power of two <= k
    while (bit <= k / 2) bit <<= 1;

    var r: ?Point = null;
    while (true) {
        r = pdbl(r);
        if (k & bit != 0) r = padd(r, P);
        if (bit == 1) break;
        bit >>= 1;
    }
    return r;
}

// ---- scalars (mod order) ----------------------------------------------------------------------------------

fn smul(x: u160, y: u160) u160 {
    const prod: u320 = @as(u320, x) * @as(u320, y);
    return @intCast(prod % @as(u320, order));
}

fn sadd(x: u160, y: u160) u160 {
    return @intCast((@as(u320, x) + @as(u320, y)) % @as(u320, order));
}

fn spow(x: u160, e: u160) u160 {
    var r: u160 = 1;
    var bs = x;
    var n = e;
    while (n != 0) : (n >>= 1) {
        if (n & 1 != 0) r = smul(r, bs);
        bs = smul(bs, bs);
    }
    return r;
}

fn sinv(x: u160) u160 {
    return spow(x, order - 2);
}

// ---- wire format ------------------------------------------------------------------------------------------

pub fn readScalar(bytes: *const [20]u8) u160 {
    return std.mem.readInt(u160, bytes, .big);
}

pub fn writeScalar(out: *[20]u8, v: u160) void {
    std.mem.writeInt(u160, out, v, .big);
}

/// A point as AACS sends it: x then y, 20 bytes each, big-endian.
pub fn encodePoint(q: Point) [40]u8 {
    var out: [40]u8 = undefined;
    writeScalar(out[0..20], q.x);
    writeScalar(out[20..40], q.y);
    return out;
}

/// Decodes and validates a 40-byte point (in range and on the curve); `null` otherwise.
pub fn decodePoint(bytes: *const [40]u8) ?Point {
    const q: Point = .{ .x = readScalar(bytes[0..20]), .y = readScalar(bytes[20..40]) };
    if (q.x >= p or q.y >= p) return null;
    if (!onCurve(q)) return null;
    return q;
}

/// The public key point (host key point, 40 bytes) of a private key.
pub fn publicKey(priv: *const [20]u8) ?[40]u8 {
    const d = readScalar(priv);
    if (d == 0 or d >= order) return null;
    const q = pmul(d, base) orelse return null;
    return encodePoint(q);
}

/// The AACS bus key: the low 128 bits of the x coordinate of `host key · drive key point`.
pub fn busKey(priv: *const [20]u8, drive_key_point: *const [40]u8) ?[16]u8 {
    const d = readScalar(priv);
    if (d == 0 or d >= order) return null;
    const q = decodePoint(drive_key_point) orelse return null;
    const shared = pmul(d, q) orelse return null;
    const x = encodePoint(shared)[0..20];
    return x[4..20].*;
}

// ---- ECDSA ------------------------------------------------------------------------------------------------

fn digest(msg: []const []const u8) [20]u8 {
    var hh = std.crypto.hash.Sha1.init(.{});
    for (msg) |part| hh.update(part);
    var out: [20]u8 = undefined;
    hh.final(&out);
    return out;
}

fn scalarFrom(bytes: *const [20]u8, mod: u160) u160 {
    if (mod == 0) return 0;
    return @intCast(@as(u320, readScalar(bytes)) % @as(u320, mod));
}

/// ECDSA over SHA-1, signing `msg` (the drive's nonce followed by our host key point) as raw r‖s, 20
/// bytes each. `k` is derived from the private key and the message (deterministic, so a repeated nonce —
/// which would leak the key — cannot happen), retried with a counter if r or s comes out 0.
pub fn sign(priv: *const [20]u8, msg: *const [20]u8) ?[40]u8 {
    const d = readScalar(priv);
    if (d == 0 or d >= order) return null;
    const e = scalarFrom(msg, order);

    var counter: u8 = 0;
    while (true) : (counter += 1) {
        var hh = std.crypto.hash.Sha1.init(.{});
        hh.update(priv);
        hh.update(msg);
        hh.update(&.{counter});
        var kb: [20]u8 = undefined;
        hh.final(&kb);
        const k = scalarFrom(&kb, order - 1) + 1;

        const R = pmul(k, base) orelse continue;
        const r: u160 = @intCast(@as(u320, R.x) % @as(u320, order));
        if (r == 0) continue;
        const s = smul(sinv(k), sadd(e, smul(r, d)));
        if (s == 0) continue;

        var out: [40]u8 = undefined;
        writeScalar(out[0..20], r);
        writeScalar(out[20..40], s);
        return out;
    }
}

/// Verifies an r‖s signature over `msg` against a public key point (tests, and the mock drive).
pub fn verify(pub_point: *const [40]u8, msg: *const [20]u8, sig: *const [40]u8) bool {
    const Q = decodePoint(pub_point) orelse return false;
    const r = readScalar(sig[0..20]);
    const s = readScalar(sig[20..40]);
    if (r == 0 or r >= order or s == 0 or s >= order) return false;

    const e = scalarFrom(msg, order);
    const w = sinv(s);
    const s1 = smul(e, w);
    const s2 = smul(r, w);
    const R = padd(pmul(s1, base), pmul(s2, Q)) orelse return false;
    return @as(u320, R.x) % @as(u320, order) == r;
}

// ---- tests ------------------------------------------------------------------------------------------------

const testing = std.testing;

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

// Reference values from an independent big-integer implementation (the same equations, in Python).
const kv = [_]struct { k: u160, x: u160, y: u160 }{
    .{ .k = 1, .x = gx, .y = gy },
    .{ .k = 2, .x = 0x536e9c02259b6c862f3d2bef747bd2cdfac38735, .y = 0x72b8e4124de32c82e3f8c1c67dc76d3169d69464 },
    .{ .k = 3, .x = 0x3b3d79afab1d9361ebca829a68efd2da7763645c, .y = 0x30aed77b5ae346fcddf79e89564e53332d00be0d },
    .{ .k = 5, .x = 0x87fa2b5550d3649593ea55b9dc5651a32a92c3c3, .y = 0x8a0dc13e5357dc8d8b4dc7f18b0219a304e2061 },
    .{ .k = 0x1234567890abcdef, .x = 0x02e2997015c942482c7ea555d24cd3a2ff714b16, .y = 0x192d6bf14c75312526c0df0324bc7ed7a150b433 },
};

test "AACS curve: parameters, order and reference multiples" {
    try testing.expect(onCurve(base.?));
    // A prime order, and the generator really has it: this exercises the whole field/point stack at once.
    try testing.expect(pmul(order, base) == null);
    try testing.expect(padd(pmul(order - 1, base), base) == null);
    for (kv) |v| {
        const q = pmul(v.k, base).?;
        try testing.expectEqual(v.x, q.x);
        try testing.expectEqual(v.y, q.y);
    }
    // Infinity and negation behave.
    try testing.expectEqual(base, padd(null, base));
    try testing.expectEqual(base, padd(base, null));
    try testing.expect(padd(base, .{ .x = gx, .y = p - gy }) == null);
}

test "AACS curve: point encoding" {
    const q = pmul(0x1234567890abcdef, base).?;
    const enc = encodePoint(q);
    try testing.expectEqual(@as(u8, 0x02), enc[0]); // x has a leading zero nibble: fixed width matters
    try testing.expectEqual(q.x, decodePoint(&enc).?.x);
    var bad = enc;
    bad[39] ^= 1;
    try testing.expect(decodePoint(&bad) == null);
}

test "AACS curve: bus key is symmetric and matches the reference" {
    const hk = h("0000000000000000000000001234567890ABCDEF");
    const dk = h("000000000000000000000000FEDCBA0987654321");
    const drive_point = encodePoint(pmul(readScalar(&dk), base).?);

    const bk = busKey(&hk, &drive_point).?;
    // Reference value from the Python implementation.
    const want = h16("0AF17F0D23A0400A9B9B134D16E9607A");
    try testing.expectEqualSlices(u8, &want, &bk);

    // The bus key the drive computes must be the same one (the x of the same shared point).
    const host_point = encodePoint(pmul(readScalar(&hk), base).?);
    const bk2 = busKey(&dk, &host_point).?;
    try testing.expectEqualSlices(u8, &bk, &bk2);
}

test "AACS curve: ECDSA sign and verify" {
    const priv = h("112233445566778899AABBCCDDEEFF0011223344");
    const pub_point = publicKey(&priv).?;
    const msg = h("00112233445566778899AABBCCDDEEFF00112233");

    const sig = sign(&priv, &msg).?;
    try testing.expect(verify(&pub_point, &msg, &sig));

    // Deterministic: the same input signs the same.
    const again = sign(&priv, &msg).?;
    try testing.expectEqualSlices(u8, &sig, &again);

    // A different message, and a flipped bit, do not verify.
    var other = msg;
    other[19] ^= 1;
    try testing.expect(!verify(&pub_point, &other, &sig));
    var bad = sig;
    bad[30] ^= 1;
    try testing.expect(!verify(&pub_point, &msg, &bad));
    // A point that is not on the curve is not a key.
    var off = pub_point;
    off[39] ^= 1;
    try testing.expect(!verify(&off, &msg, &sig));
}
