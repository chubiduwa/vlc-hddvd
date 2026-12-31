//! HD DVD sub-picture units (SPUs): display control sequences, 2-bit and 8-bit run-length pixel data, and the
//! SPU's own colours (HD DVD Vol. 2 §5.5.3, §5.5.4). Pure logic, no VLC dependency; the VLC decoder
//! is spudec.zig.

const std = @import("std");
const hli = @import("hli.zig");

const gpa = std.heap.c_allocator;

pub const Error = error{ BadSpu, OutOfMemory };

fn be16(b: []const u8, off: usize) Error!u16 {
    if (off + 2 > b.len) return error.BadSpu;
    return std.mem.readInt(u16, b[off..][0..2], .big);
}

fn be32(b: []const u8, off: usize) Error!u32 {
    if (off + 4 > b.len) return error.BadSpu;
    return std.mem.readInt(u32, b[off..][0..4], .big);
}

fn slice(b: []const u8, off: usize, n: usize) Error![]const u8 {
    if (off + n > b.len) return error.BadSpu;
    return b[off..][0..n];
}

/// Total unit size from its first bytes (either header form), or null if not enough bytes yet.
pub fn unitSize(head: []const u8) ?usize {
    if (head.len < 2) return null;
    if (head[0] != 0 or head[1] != 0) return std.mem.readInt(u16, head[0..2], .big);
    if (head.len < 6) return null;
    return std.mem.readInt(u32, head[2..6], .big);
}

/// Display state after a display control sequence (DCSQ).
pub const State = struct {
    on: bool = false,
    forced: bool = false,
    depth8: bool = false,
    color: u16 = 0,
    contr: u16 = 0,
    color2: ?*const [768]u8 = null,
    contr2: ?*const [256]u8 = null,
    /// sx, ex, sy, ey (SET_DAREA).
    area: ?[4]u16 = null,
    /// Top and bottom field pixel data addresses (SET_DSPXA / SET_DSPXA2).
    pxa: ?[2]u32 = null,
    /// The PXCD of the active CHG_COLCON(2) effect (a slice of the unit), or null for none.
    colcon: ?[]const u8 = null,
};

pub const Event = struct {
    /// Delay after the unit's PTS, in microseconds.
    delay_us: i64,
    st: State,
};

pub const max_events = 32;

/// Runs the unit's DCSQs and returns the state after each one.
pub fn parse(s: []const u8, out: *[max_events]Event) Error![]Event {
    if (s.len < 4) return error.BadSpu;
    const long = s[0] == 0 and s[1] == 0;
    const dcsqt: usize = if (long) try be32(s, 6) else try be16(s, 2);
    const link_len: usize = if (long) 4 else 2;
    var st: State = .{};
    var n: usize = 0;
    var off = dcsqt;
    while (n < max_events) {
        const stm = try be16(s, off);
        const next: usize = if (long) try be32(s, off + 2) else try be16(s, off + 2);
        var q = off + 2 + link_len;
        while (true) {
            const c = (try slice(s, q, 1))[0];
            q += 1;
            switch (c) {
                0xff => break,
                0x00 => {
                    st.on = true;
                    st.forced = true;
                },
                0x01 => {
                    st.on = true;
                    st.forced = false;
                },
                0x02 => st.on = false,
                0x03 => {
                    st.color = try be16(s, q);
                    q += 2;
                },
                0x04 => {
                    st.contr = try be16(s, q);
                    q += 2;
                },
                0x05, 0x85 => {
                    const a = try slice(s, q, 6);
                    const v = std.mem.readInt(u48, a[0..6], .big);
                    st.area = .{
                        @intCast((v >> 36) & 0x7ff), @intCast((v >> 24) & 0x7ff),
                        @intCast((v >> 12) & 0x7ff), @intCast(v & 0x7ff),
                    };
                    if (c == 0x85) st.depth8 = true;
                    q += 6;
                },
                0x06 => {
                    st.pxa = .{ try be16(s, q), try be16(s, q + 2) };
                    q += 4;
                },
                0x86 => {
                    st.pxa = .{ try be32(s, q), try be32(s, q + 4) };
                    q += 8;
                },
                0x83 => {
                    st.color2 = (try slice(s, q, 768))[0..768];
                    st.depth8 = true;
                    q += 768;
                },
                0x84 => {
                    st.contr2 = (try slice(s, q, 256))[0..256];
                    st.depth8 = true;
                    q += 256;
                },
                0x07, 0x87 => {
                    const size: usize = try be16(s, q);
                    if (size < 2) return error.BadSpu;
                    const raw = try slice(s, q, size);
                    if (c == 0x87) st.depth8 = true;
                    // The size includes its own two bytes; the PXCD follows. It stays valid until the next
                    // CHG_COLCON(2) in a later DCSQ (5.5.3.4).
                    st.colcon = if (size > 2) raw[2..] else null;
                    q += size;
                },
                else => return error.BadSpu,
            }
        }
        // SP_DCSQ_STM is in units of 1024/90000 s.
        out[n] = .{ .delay_us = @divTrunc(@as(i64, stm) * 1024 * 1_000_000, 90_000), .st = st };
        n += 1;
        if (next == off or next < dcsqt or next >= s.len) break;
        off = next;
    }
    return out[0..n];
}

const Bits = struct {
    s: []const u8,
    pos: usize, // in bits

    fn get(b: *Bits, n: u4) u16 {
        var v: u16 = 0;
        for (0..n) |_| {
            const byte = if (b.pos >> 3 < b.s.len) b.s[b.pos >> 3] else 0;
            v = (v << 1) | ((byte >> @intCast(7 - (b.pos & 7))) & 1);
            b.pos += 1;
        }
        return v;
    }

    fn alignByte(b: *Bits) void {
        b.pos = (b.pos + 7) & ~@as(usize, 7);
    }
};

/// 2-bit run-length line (as DVD-Video): 4, 8, 12 or 16-bit codes `run << 2 | pixel`; run 0 = to end of line.
fn line2(b: *Bits, out: []u8) void {
    var x: usize = 0;
    while (x < out.len) {
        var code = b.get(4);
        if (code < 0x4) {
            code = (code << 4) | b.get(4);
            if (code < 0x10) {
                code = (code << 4) | b.get(4);
                if (code < 0x40) code = (code << 4) | b.get(4);
            }
        }
        const run: usize = if (code >> 2 == 0) out.len - x else @min(code >> 2, out.len - x);
        @memset(out[x..][0..run], @intCast(code & 3));
        x += run;
    }
    b.alignByte();
}

/// 8-bit run-length line (5.5.4.2): Comp(1), then 0+PIX(2) or 1+PIX(8), then if Comp: LEXT(1)=0 RUN(3)+2 or
/// LEXT(1)=1 RUN(7)+9 (RUN 0 = to end of line).
fn line8(b: *Bits, out: []u8) void {
    var x: usize = 0;
    while (x < out.len) {
        const comp = b.get(1) == 1;
        const px: u8 = @intCast(if (b.get(1) == 1) b.get(8) else b.get(2));
        var run: usize = 1;
        if (comp) {
            if (b.get(1) == 1) {
                const r = b.get(7);
                run = if (r == 0) out.len - x else r + 9;
            } else run = b.get(3) + 2;
        }
        run = @min(run, out.len - x);
        @memset(out[x..][0..run], px);
        x += run;
    }
    b.alignByte();
}

/// Pixel values of the display area, top-field lines from pxa[0], bottom-field lines from pxa[1].
pub const Bitmap = struct {
    refs: std.atomic.Value(u32) = .init(1),
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    px: []u8,

    pub fn decode(s: []const u8, st: State) Error!*Bitmap {
        const a = st.area orelse return error.BadSpu;
        const pxa = st.pxa orelse return error.BadSpu;
        if (a[1] < a[0] or a[3] < a[2]) return error.BadSpu;
        const w: usize = @as(usize, a[1]) - a[0] + 1;
        const h: usize = @as(usize, a[3]) - a[2] + 1;
        const px = try gpa.alloc(u8, w * h);
        errdefer gpa.free(px);
        var fields = [2]Bits{ .{ .s = s, .pos = @as(usize, pxa[0]) * 8 }, .{ .s = s, .pos = @as(usize, pxa[1]) * 8 } };
        for (0..h) |y| {
            const line = px[y * w ..][0..w];
            if (st.depth8) line8(&fields[y & 1], line) else line2(&fields[y & 1], line);
        }
        const bm = try gpa.create(Bitmap);
        bm.* = .{ .x = a[0], .y = a[2], .w = @intCast(w), .h = @intCast(h), .px = px };
        return bm;
    }

    pub fn ref(bm: *Bitmap) void {
        _ = bm.refs.fetchAdd(1, .monotonic);
    }

    pub fn unref(bm: *Bitmap) void {
        if (bm.refs.fetchSub(1, .acq_rel) != 1) return;
        gpa.free(bm.px);
        gpa.destroy(bm);
    }
};

/// A parsed PXCD of CHG_COLCON (2-bit) or CHG_COLCON2 (8-bit): line groups with up to eight pixel
/// change points each (5.5.3.4.1, 5.5.4.4.1). Line numbers and start pixel numbers are video display
/// coordinates, the same system as SET_DAREA.
pub const Colcon = struct {
    refs: std.atomic.Value(u32) = .init(1),
    depth8: bool,
    lines: []Line,
    /// Change-point LUTs: `l2` for 2-bit SPUs (4 entries each), `l8` for 8-bit SPUs (256 entries each).
    l2: [][4][4]u8 = &.{},
    l8: [][256][4]u8 = &.{},

    pub const Line = struct {
        start_line: u16,
        end_line: u16,
        first: u32,
        n: u8,
        pixels: [8]u16,
    };

    pub fn parse(pxcd: []const u8, depth8: bool, palette: *const [16]u32) Error!*Colcon {
        const step_size: usize = if (depth8) 1026 else 6;
        // First pass: validate and count.
        var pos: usize = 0;
        var n_lines: usize = 0;
        var n_steps: usize = 0;
        while (true) {
            if (pos + 4 > pxcd.len) return error.BadSpu;
            const word = try be32(pxcd, pos);
            pos += 4;
            if (word & 0x0fffffff == 0x0fffffff) break;
            const changes: usize = @intCast((word >> 12) & 0xf);
            const start_line: u16 = @intCast((word >> 16) & 0xfff);
            const end_line: u16 = @intCast(word & 0x7ff);
            if (changes == 0 or changes > 8 or start_line > end_line) return error.BadSpu;
            const need = changes * step_size;
            if (pos + need > pxcd.len) return error.BadSpu;
            pos += need;
            n_lines += 1;
            n_steps += changes;
        }
        const c = try gpa.create(Colcon);
        errdefer gpa.destroy(c);
        const lines = try gpa.alloc(Line, n_lines);
        errdefer gpa.free(lines);
        var l2: [][4][4]u8 = &.{};
        var l8: [][256][4]u8 = &.{};
        if (depth8) l8 = try gpa.alloc([256][4]u8, n_steps) else l2 = try gpa.alloc([4][4]u8, n_steps);
        errdefer if (depth8) gpa.free(l8) else gpa.free(l2);

        // Second pass: decode the LUTs.
        pos = 0;
        var si: usize = 0;
        for (lines) |*ln| {
            const word = try be32(pxcd, pos);
            pos += 4;
            const changes: usize = @intCast((word >> 12) & 0xf);
            ln.* = .{
                .start_line = @intCast((word >> 16) & 0xfff),
                .end_line = @intCast(word & 0x7ff),
                .first = @intCast(si),
                .n = @intCast(changes),
                .pixels = undefined,
            };
            for (0..changes) |k| {
                const rec = try slice(pxcd, pos, step_size);
                pos += step_size;
                if (depth8) {
                    ln.pixels[k] = (@as(u16, rec[0] & 7) << 8) | rec[1];
                    const colors = rec[2..770];
                    const contr = rec[770..1026];
                    for (0..256) |i| l8[si][i] = .{
                        colors[i * 3],
                        colors[i * 3 + 2],
                        colors[i * 3 + 1],
                        hli.alpha8(contr[i]),
                    };
                } else {
                    ln.pixels[k] = std.mem.readInt(u16, rec[0..2], .big) & 0x0fff;
                    const colors = std.mem.readInt(u16, rec[2..4], .big);
                    const contr = std.mem.readInt(u16, rec[4..6], .big);
                    for (0..4) |px| {
                        const shift: u4 = @intCast(px * 4);
                        const yuv = palette[(colors >> shift) & 0xf];
                        l2[si][px] = .{
                            @truncate(yuv >> 16),
                            @truncate(yuv),
                            @truncate(yuv >> 8),
                            hli.alpha2(@intCast((contr >> shift) & 0xf)),
                        };
                    }
                }
                si += 1;
            }
        }
        c.* = .{ .depth8 = depth8, .lines = lines, .l2 = l2, .l8 = l8 };
        return c;
    }

    pub fn ref(c: *Colcon) void {
        _ = c.refs.fetchAdd(1, .monotonic);
    }

    pub fn unref(c: *Colcon) void {
        if (c.refs.fetchSub(1, .acq_rel) != 1) return;
        if (c.depth8) gpa.free(c.l8) else gpa.free(c.l2);
        gpa.free(c.lines);
        gpa.destroy(c);
    }

    pub fn count(c: *const Colcon) usize {
        return c.l2.len + c.l8.len;
    }

    pub fn lineAt(c: *const Colcon, y: u16) ?*const Line {
        var lo: usize = 0;
        var hi: usize = c.lines.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const ln = &c.lines[mid];
            if (y < ln.start_line) {
                hi = mid;
            } else if (y > ln.end_line) {
                lo = mid + 1;
            } else return ln;
        }
        return null;
    }

    /// The colour/contrast of pixel value `v` at video coordinate (x, y) after CHG_COLCON(2), or null
    /// when that position uses the SPU's own SET_COLOR/SET_CONTR colours.
    pub fn colorAt(c: *const Colcon, x: u16, y: u16, v: u8) ?[4]u8 {
        const ln = c.lineAt(y) orelse return null;
        var idx: ?u32 = null;
        for (0..ln.n) |i| {
            if (x >= ln.pixels[i]) idx = ln.first + @as(u32, @intCast(i)) else break;
        }
        const at = idx orelse return null;
        return if (c.depth8) c.l8[at][v] else c.l2[at][v & 3];
    }
};

pub const Lut = [256][4]u8;

/// The SPU's own colours, as {Y, Cb, Cr, A} per pixel value. 2-bit: SET_COLOR / SET_CONTR nibbles (most
/// significant = emphasis 2, least = background) into the PGC palette; 8-bit: SET_COLOR2 / SET_CONTR2.
pub fn ownColors(st: State, palette: *const [16]u32) Lut {
    var lut: Lut = @splat(.{ 16, 128, 128, 0 });
    if (st.depth8) {
        const c = st.color2 orelse return lut;
        const k = st.contr2 orelse return lut;
        for (&lut, 0..) |*e, i| e.* = .{ c[i * 3], c[i * 3 + 2], c[i * 3 + 1], hli.alpha8(k[i]) };
    } else {
        for (lut[0..4], 0..) |*e, px| {
            const shift: u4 = @intCast(px * 4);
            const yuv = palette[(st.color >> shift) & 0xf];
            e.* = .{ @truncate(yuv >> 16), @truncate(yuv), @truncate(yuv >> 8), hli.alpha2(@intCast((st.contr >> shift) & 0xf)) };
        }
    }
    return lut;
}

// ---- tests ------------------------------------------------------------------------------------------------

const testing = std.testing;

/// SET_DAREA operand: sx, ex, sy, ey packed into 6 bytes.
fn testArea(sx: u48, ex: u48, sy: u48, ey: u48) [6]u8 {
    var a: [6]u8 = undefined;
    std.mem.writeInt(u48, &a, sx << 36 | ex << 24 | sy << 12 | ey, .big);
    return a;
}

/// A 4x2 2-bit unit with the long header: top line 1,1,2,3 and bottom line 0,0,0,0 at (10,20). DCSQ 0 starts a
/// forced display; DCSQ 1, 10 ticks later, stops it.
fn testLongUnit() [52]u8 {
    var u: [52]u8 = @splat(0);
    std.mem.writeInt(u32, u[2..6], 52, .big); // SPU_SZ
    std.mem.writeInt(u32, u[6..10], 14, .big); // SP_DCSQT_SA
    u[10..14].* = .{ 0x96, 0x70, 0x00, 0x00 }; // top: run 2 of 1, 1 of 2, 1 of 3; bottom: rest of line in 0
    std.mem.writeInt(u32, u[16..20], 44, .big); // DCSQ 0: STM 0, next at 44
    u[20] = 0x00; // FSTA_DSP
    u[21..24].* = .{ 0x03, 0x32, 0x10 }; // SET_COLOR: e2 3, e1 2, pattern 1, background 0
    u[24..27].* = .{ 0x04, 0xff, 0x00 }; // SET_CONTR: emphasis opaque, pattern and background transparent
    u[27] = 0x05; // SET_DAREA
    u[28..34].* = testArea(10, 13, 20, 21);
    u[34] = 0x86; // SET_DSPXA2
    std.mem.writeInt(u32, u[35..39], 10, .big);
    std.mem.writeInt(u32, u[39..43], 12, .big);
    u[43] = 0xff;
    std.mem.writeInt(u16, u[44..46], 10, .big); // DCSQ 1: STM 10, last (points to itself)
    std.mem.writeInt(u32, u[46..50], 44, .big);
    u[50..52].* = .{ 0x02, 0xff }; // STP_DSP
    return u;
}

/// The same picture as a DVD-style unit (2-byte header), with a single non-forced DCSQ.
fn testShortUnit() [32]u8 {
    var u: [32]u8 = @splat(0);
    std.mem.writeInt(u16, u[0..2], 32, .big);
    std.mem.writeInt(u16, u[2..4], 8, .big);
    u[4..8].* = .{ 0x96, 0x70, 0x00, 0x00 };
    std.mem.writeInt(u16, u[10..12], 8, .big); // DCSQ 0: STM 0, last
    u[12] = 0x01; // STA_DSP
    u[13..16].* = .{ 0x03, 0x32, 0x10 };
    u[16..19].* = .{ 0x04, 0xff, 0x00 };
    u[19] = 0x05;
    u[20..26].* = testArea(10, 13, 20, 21);
    u[26] = 0x06; // SET_DSPXA
    std.mem.writeInt(u16, u[27..29], 4, .big);
    std.mem.writeInt(u16, u[29..31], 6, .big);
    u[31] = 0xff;
    return u;
}

test "unit size from either header" {
    try testing.expectEqual(0x1234, unitSize(&.{ 0x12, 0x34 }));
    try testing.expectEqual(52, unitSize(&.{ 0, 0, 0, 0, 0, 52 }));
    try testing.expectEqual(null, unitSize(&.{0}));
    try testing.expectEqual(null, unitSize(&.{ 0, 0, 0, 0 }));
}

test "long header: display control sequences and their timing" {
    const u = testLongUnit();
    var buf: [max_events]Event = undefined;
    const evs = try parse(&u, &buf);
    try testing.expectEqual(2, evs.len);

    const st = evs[0].st;
    try testing.expectEqual(0, evs[0].delay_us);
    try testing.expect(st.on and st.forced and !st.depth8);
    try testing.expectEqual(0x3210, st.color);
    try testing.expectEqual(0xff00, st.contr);
    try testing.expectEqual([4]u16{ 10, 13, 20, 21 }, st.area.?);
    try testing.expectEqual([2]u32{ 10, 12 }, st.pxa.?);

    // SP_DCSQ_STM is in units of 1024/90000 s.
    try testing.expectEqual(@divTrunc(10 * 1024 * 1_000_000, 90_000), evs[1].delay_us);
    try testing.expect(!evs[1].st.on);
}

test "fields: top lines from one address, bottom lines from the other" {
    const u = testLongUnit();
    var buf: [max_events]Event = undefined;
    const evs = try parse(&u, &buf);
    const bm = try Bitmap.decode(&u, evs[0].st);
    defer bm.unref();
    try testing.expectEqual(.{ 10, 20, 4, 2 }, .{ bm.x, bm.y, bm.w, bm.h });
    try testing.expectEqualSlices(u8, &.{ 1, 1, 2, 3, 0, 0, 0, 0 }, bm.px);
}

test "short (DVD-style) header" {
    const u = testShortUnit();
    var buf: [max_events]Event = undefined;
    const evs = try parse(&u, &buf);
    try testing.expectEqual(1, evs.len);
    try testing.expect(evs[0].st.on and !evs[0].st.forced);
    const bm = try Bitmap.decode(&u, evs[0].st);
    defer bm.unref();
    try testing.expectEqualSlices(u8, &.{ 1, 1, 2, 3, 0, 0, 0, 0 }, bm.px);
}

test "2-bit run lengths of every code size" {
    // 4-bit run 2 of 3; 8-bit run 5 of 1; 12-bit run 20 of 2; 16-bit run 70 of 0; then rest of line in 3.
    const data = [_]u8{ 0xb1, 0x50, 0x52, 0x01, 0x18, 0x00, 0x03 };
    var b: Bits = .{ .s = &data, .pos = 0 };
    var out: [100]u8 = undefined;
    line2(&b, &out);
    var want: [100]u8 = undefined;
    @memset(want[0..2], 3);
    @memset(want[2..7], 1);
    @memset(want[7..27], 2);
    @memset(want[27..97], 0);
    @memset(want[97..], 3);
    try testing.expectEqualSlices(u8, &want, &out);
    try testing.expectEqual(data.len * 8, b.pos); // byte-aligned at the end of the line
}

test "8-bit run lengths" {
    // Pixel 2 once (4 bits), then pixel 200 five times (Comp, 8-bit, LEXT 0, RUN 3 → 3 + 2).
    const data = [_]u8{ 0x2f, 0x20, 0xc0 };
    var b: Bits = .{ .s = &data, .pos = 0 };
    var out: [6]u8 = undefined;
    line8(&b, &out);
    try testing.expectEqualSlices(u8, &.{ 2, 200, 200, 200, 200, 200 }, &out);

    // Comp, 2-bit pixel 1, LEXT 1, RUN 0: to the end of the line.
    const rest = [_]u8{ 0x98, 0x00 };
    b = .{ .s = &rest, .pos = 0 };
    var out2: [7]u8 = undefined;
    line8(&b, &out2);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 1, 1, 1 }, &out2);
}

test "own colours: 2-bit nibbles into the palette, 8-bit tables" {
    var pal: [16]u32 = undefined;
    for (&pal, 0..) |*e, i| e.* = @intCast((i * 16) << 16 | (0x80 + i) << 8 | (0x40 + i));
    const st: State = .{ .color = 0x3210, .contr = 0xf800 };
    const lut = ownColors(st, &pal);
    try testing.expectEqual([4]u8{ 0, 0x40, 0x80, 0 }, lut[0]);
    try testing.expectEqual([4]u8{ 16, 0x41, 0x81, 0 }, lut[1]);
    try testing.expectEqual([4]u8{ 32, 0x42, 0x82, 144 }, lut[2]); // contrast 8 → 9/16
    try testing.expectEqual([4]u8{ 48, 0x43, 0x83, 255 }, lut[3]);

    var color2: [768]u8 = @splat(0);
    var contr2: [256]u8 = @splat(0xff);
    color2[5 * 3 ..][0..3].* = .{ 0x50, 0x60, 0x70 }; // Y, Cr, Cb
    contr2[5] = 0;
    const lut8 = ownColors(.{ .depth8 = true, .color2 = &color2, .contr2 = &contr2 }, &pal);
    try testing.expectEqual([4]u8{ 0x50, 0x70, 0x60, 255 }, lut8[5]);
    try testing.expectEqual(0, lut8[6][3]);
}

test "malformed units are rejected" {
    const u = testLongUnit();
    var buf: [max_events]Event = undefined;
    try testing.expectError(error.BadSpu, parse(u[0..30], &buf)); // commands run past the end
    var bad = u;
    bad[21] = 0x99; // unknown command
    try testing.expectError(error.BadSpu, parse(&bad, &buf));
    try testing.expectError(error.BadSpu, Bitmap.decode(&u, .{ .on = true })); // no display area
}
fn testPal16() [16]u32 {
    var p: [16]u32 = undefined;
    for (&p, 0..) |*e, i| e.* = @intCast((i << 16) | ((0x80 + i) << 8) | (0x40 + i));
    return p;
}

fn testLineCtl(start_line: u16, changes: u8, end_line: u16) u32 {
    return (@as(u32, start_line) << 16) | (@as(u32, changes) << 12) | end_line;
}

fn testPxCtl2(buf: *[6]u8, pixel: u16, colors: u16, contr: u16) void {
    std.mem.writeInt(u16, buf[0..2], pixel & 0x0fff, .big);
    std.mem.writeInt(u16, buf[2..4], colors, .big);
    std.mem.writeInt(u16, buf[4..6], contr, .big);
}

test "CHG_COLCON 2-bit: line groups and pixel change points" {
    const pal = testPal16();
    var pxcd: [4 + 6 + 6 + 4]u8 = undefined;
    std.mem.writeInt(u32, pxcd[0..4], testLineCtl(20, 2, 21), .big);
    testPxCtl2(pxcd[4..10], 10, 0x0123, 0xf00f);
    testPxCtl2(pxcd[10..16], 14, 0x3210, 0x1234);
    std.mem.writeInt(u32, pxcd[16..20], 0x0fffffff, .big);
    const c = try Colcon.parse(&pxcd, false, &pal);
    defer c.unref();
    try testing.expectEqual(1, c.lines.len);
    try testing.expectEqual(2, c.count());
    const ln = c.lines[0];
    try testing.expectEqual(.{ 20, 21, 2 }, .{ ln.start_line, ln.end_line, ln.n });
    try testing.expectEqual(.{ 10, 14 }, .{ ln.pixels[0], ln.pixels[1] });
    // Before the first change, and outside the line range: own colours.
    try testing.expectEqual(null, c.colorAt(9, 20, 0));
    try testing.expectEqual(null, c.colorAt(10, 19, 0));
    try testing.expectEqual(null, c.colorAt(10, 22, 0));
    // First change at x = 10: colours 0x0123 (e2=0, e1=1, pattern=2, bg=3), contrasts 0xf00f.
    // Palette entry i = Y i, Cr 0x80+i, Cb 0x40+i; the LUT stores Y, Cb, Cr, A.
    try testing.expectEqual([4]u8{ 3, 0x43, 0x83, 255 }, c.colorAt(10, 20, 0).?); // bg 3, contrast 15
    try testing.expectEqual([4]u8{ 2, 0x42, 0x82, 0 }, c.colorAt(10, 20, 1).?); // pattern 2, contrast 0
    try testing.expectEqual([4]u8{ 1, 0x41, 0x81, 0 }, c.colorAt(13, 20, 2).?); // e1 1, contrast 0
    try testing.expectEqual([4]u8{ 0, 0x40, 0x80, 255 }, c.colorAt(13, 20, 3).?); // e2 0, contrast 15
    // Second change at x = 14: colours 0x3210, contrasts 0x1234.
    try testing.expectEqual([4]u8{ 0, 0x40, 0x80, 80 }, c.colorAt(14, 20, 0).?); // bg 0, contrast 4 -> 5/16
    try testing.expectEqual([4]u8{ 1, 0x41, 0x81, 64 }, c.colorAt(100, 21, 1).?); // pattern 1, contrast 3 -> 4/16
    try testing.expectEqual([4]u8{ 2, 0x42, 0x82, 48 }, c.colorAt(14, 21, 2).?); // e1 2, contrast 2 -> 3/16
    try testing.expectEqual([4]u8{ 3, 0x43, 0x83, 32 }, c.colorAt(14, 21, 3).?); // e2 3, contrast 1 -> 2/16
}

test "CHG_COLCON2 8-bit: a full colour and contrast LUT per change point" {
    const pal = testPal16();
    var pxcd: [4 + 1026 + 4]u8 = @splat(0);
    std.mem.writeInt(u32, pxcd[0..4], testLineCtl(100, 1, 101), .big);
    const rec = pxcd[4..1030];
    rec[0] = 1; // pixel 0x0123 = 291
    rec[1] = 0x23;
    for (0..256) |i| rec[770 + i] = 0xff; // transparent
    rec[2 + 5 * 3 ..][0..3].* = .{ 0x50, 0x60, 0x70 }; // pixel 5: Y, Cr, Cb
    rec[770 + 5] = 0x10; // contrast 16 -> alpha 239
    std.mem.writeInt(u32, pxcd[1030..1034], 0x0fffffff, .big);
    const c = try Colcon.parse(&pxcd, true, &pal);
    defer c.unref();
    try testing.expectEqual(1, c.count());
    try testing.expectEqual(null, c.colorAt(290, 100, 5));
    try testing.expectEqual([4]u8{ 0x50, 0x70, 0x60, 0xef }, c.colorAt(291, 100, 5).?);
    try testing.expectEqual([4]u8{ 0x50, 0x70, 0x60, 0xef }, c.colorAt(291, 101, 5).?);
    try testing.expectEqual(null, c.colorAt(291, 102, 5));
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, c.colorAt(291, 100, 6).?); // contrast 0xff: transparent
}

test "CHG_COLCON malformed PXCD is rejected" {
    const pal = testPal16();
    var no_term: [4 + 6]u8 = undefined;
    std.mem.writeInt(u32, no_term[0..4], testLineCtl(2, 1, 3), .big);
    testPxCtl2(no_term[4..10], 0, 0x3210, 0);
    try testing.expectError(error.BadSpu, Colcon.parse(&no_term, false, &pal));
    try testing.expectError(error.BadSpu, Colcon.parse(&.{ 0, 0, 0, 0 }, false, &pal));
}

/// A long-header SPU with three DCSQs: CHG_COLCON at #0, no CHG at #1 (so it persists), and a termination-only
/// CHG_COLCON at #2 (so the effect ends). The picture is the same 4x2 as testLongUnit.
fn testColconUnit() [128]u8 {
    var u: [128]u8 = @splat(0);
    std.mem.writeInt(u32, u[2..6], 128, .big); // SPU_SZ
    std.mem.writeInt(u32, u[6..10], 20, .big); // SP_DCSQT_SA
    u[10..14].* = .{ 0x96, 0x70, 0x00, 0x00 };
    // DCSQ 0 at 20: starts the display, sets the base colours, applies CHG_COLCON, next at 68.
    std.mem.writeInt(u16, u[20..22], 0, .big);
    std.mem.writeInt(u32, u[22..26], 68, .big);
    var q: usize = 26;
    u[q] = 0x00; // FSTA_DSP
    q += 1;
    u[q..][0..3].* = .{ 0x03, 0x32, 0x10 };
    q += 3;
    u[q..][0..3].* = .{ 0x04, 0xff, 0x00 };
    q += 3;
    u[q] = 0x05;
    q += 1;
    u[q..][0..6].* = testArea(10, 13, 20, 21);
    q += 6;
    u[q] = 0x86;
    q += 1;
    std.mem.writeInt(u32, u[q..][0..4], 10, .big);
    std.mem.writeInt(u32, u[q + 4 ..][0..4], 12, .big);
    q += 8;
    u[q] = 0x07;
    q += 1;
    std.mem.writeInt(u16, u[q..][0..2], 16, .big); // size: 2 + 4 + 6 + 4
    q += 2;
    std.mem.writeInt(u32, u[q..][0..4], testLineCtl(20, 1, 20), .big);
    q += 4;
    testPxCtl2(u[q..][0..6], 10, 0x3210, 0xf000);
    q += 6;
    std.mem.writeInt(u32, u[q..][0..4], 0x0fffffff, .big);
    q += 4;
    u[q] = 0xff;
    q += 1;
    if (q > 68) unreachable;
    // DCSQ 1 at 68: STA_DSP only, next at 76. The CHG_COLCON effect must persist.
    std.mem.writeInt(u16, u[68..70], 10, .big);
    std.mem.writeInt(u32, u[70..74], 76, .big);
    u[74] = 0x01;
    u[75] = 0xff;
    // DCSQ 2 at 76: a CHG_COLCON whose PXCD is only the termination code, then STP_DSP.
    std.mem.writeInt(u16, u[76..78], 20, .big);
    std.mem.writeInt(u32, u[78..82], 76, .big);
    u[82] = 0x07;
    std.mem.writeInt(u16, u[83..85], 6, .big);
    std.mem.writeInt(u32, u[85..89], 0x0fffffff, .big);
    u[89] = 0x02;
    u[90] = 0xff;
    return u;
}

test "CHG_COLCON persists across DCSQs and ends with a termination-only PXCD" {
    const u = testColconUnit();
    var buf: [max_events]Event = undefined;
    const evs = try parse(&u, &buf);
    try testing.expectEqual(3, evs.len);
    try testing.expect(evs[0].st.colcon != null);
    const first = evs[0].st.colcon.?;
    try testing.expectEqualSlices(u8, first, evs[1].st.colcon.?);
    const palette = testPal16();
    const c0 = try Colcon.parse(first, false, &palette);
    defer c0.unref();
    try testing.expectEqual(1, c0.count());
    try testing.expectEqual([4]u8{ 0, 0x40, 0x80, 0 }, c0.colorAt(10, 20, 0).?); // background contrast 0 → transparent
    try testing.expectEqual([4]u8{ 3, 0x43, 0x83, 255 }, c0.colorAt(10, 20, 3).?); // emphasis-2 contrast 15
    // The termination-only PXCD ends the effect: no line changes remain.
    const c2 = try Colcon.parse(evs[2].st.colcon.?, false, &palette);
    defer c2.unref();
    try testing.expectEqual(0, c2.count());
    try testing.expectEqual(null, c2.colorAt(10, 20, 0));
}

