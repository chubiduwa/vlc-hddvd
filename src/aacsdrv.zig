//! The real drive channel of `aacsdrive.zig`: `aacsdrv.c` opens the device with VLC's own file API and
//! sends the SCSI commands through the platform's passthrough. Also the last step those keys unlock: the
//! volume unique key, from the disc's MKB and the drive's volume ID.
//!
//! Nothing here is disc-specific, so no key material is per disc: one host key identifies the player, and a
//! processing key covers a whole MKB generation.

const std = @import("std");
const vlc = @import("vlc");
const aacs = @import("aacs.zig");
const aacsdrive = @import("aacsdrive.zig");

const gpa = std.heap.c_allocator;

extern fn hddvd_drv_open(path: [*:0]const u8, err: [*]u8, errlen: usize) c_int;
extern fn hddvd_drv_device_for_disc(path: [*:0]const u8, out: [*]u8, n: usize) c_int;
extern fn hddvd_drv_cmd(fd: c_int, cdb: *const [16]u8, buf: [*]u8, len: c_uint, dir: c_int) c_int;
extern fn hddvd_drv_close(fd: c_int) void;

fn log(obj: *vlc.vlc_object_t, prio: c_int, src: std.builtin.SourceLocation, comptime fmt: [*:0]const u8, args: anytype) void {
    @call(.auto, vlc.vlc_Log, .{ obj, prio, "hddvd", src.file, @as(c_uint, src.line), src.fn_name, fmt } ++ args);
}

/// One open drive, as a `aacsdrive.Device`.
const Channel = struct {
    fd: c_int,

    fn cmd(ctx: *anyopaque, cdb: *const [16]u8, buf: []u8, dir: aacsdrive.Dir) aacsdrive.Device.Error!void {
        const self: *Channel = @ptrCast(@alignCast(ctx));
        const rv = hddvd_drv_cmd(self.fd, cdb, buf.ptr, @intCast(buf.len), @intFromEnum(dir));
        return switch (rv) {
            0 => {},
            -3 => error.Unsupported,
            -2 => error.CheckCondition,
            else => error.Io,
        };
    }
};

const channel_vtable: aacsdrive.Device.VTable = .{ .cmd = Channel.cmd };

/// The drive behind a disc folder (a mounted disc), or null when the folder is not on an optical
/// filesystem: an image, or a copy of a disc on a hard disk, has no drive to ask.
pub fn deviceForDisc(folder: []const u8) ?[]u8 {
    const z = std.fmt.allocPrintSentinel(gpa, "{s}", .{folder}, 0) catch return null;
    defer gpa.free(z);

    var out: [256]u8 = @splat(0);
    if (hddvd_drv_device_for_disc(z.ptr, &out, out.len) != 0) return null;
    const dev = std.mem.sliceTo(&out, 0);
    if (dev.len == 0) return null;
    return gpa.dupe(u8, dev) catch null;
}

/// Why a volume ID could not be read. The caller turns it into a message and, for a revocation, a dialog.
pub const Failure = error{
    /// The keys file has no usable | HC | line.
    NoHostKey,
    /// The drive could not be opened (`detail` says why).
    Open,
    /// The drive revoked the host certificate: its own MKB is newer than the certificate.
    Revoked,
    /// All of the drive's AGIDs are in use (another program holds the drive, or an earlier run leaked them).
    AgidBusy,
    /// The drive refused another command of the exchange.
    Refused,
    /// The host private key and certificate do not fit.
    BadKey,
    /// The volume ID did not match its CMAC, so the exchange went wrong.
    Unverified,
    /// This platform's channel cannot send the AACS commands.
    Unsupported,
    /// The drive did not answer.
    Io,
};

/// Reads the volume ID of the disc in the drive behind `path`, using the host key of `keys`. `detail` gets a
/// reason where the OS has one (opening the device).
pub fn readVid(path: []const u8, keys: *const aacsdrive.Keys, nonce: *const [20]u8, detail: []u8) Failure!aacsdrive.Vid {
    const host = keys.host orelse return error.NoHostKey;

    const zpath = std.fmt.allocPrintSentinel(gpa, "{s}", .{path}, 0) catch return error.Open;
    defer gpa.free(zpath);

    var err: [256]u8 = @splat(0);
    const fd = hddvd_drv_open(zpath.ptr, &err, err.len);
    if (fd < 0) {
        copy(detail, std.mem.sliceTo(&err, 0));
        return error.Open;
    }
    defer hddvd_drv_close(fd);

    var ch: Channel = .{ .fd = fd };
    const dev: aacsdrive.Device = .{ .ctx = &ch, .vtable = &channel_vtable };
    return aacsdrive.readVid(dev, host, nonce) catch |e| switch (e) {
        error.Io => error.Io,
        error.Unsupported => error.Unsupported,
        error.Revoked => error.Revoked,
        error.AgidBusy => error.AgidBusy,
        error.Refused, error.CheckCondition => error.Refused,
        error.BadKey => error.BadKey,
        error.Unverified => error.Unverified,
    };
}

/// The volume unique key: VUK = AES-G(Km, IDv), with the media key from the disc's MKB.
pub fn volumeUniqueKey(mkb: []const u8, vid: *const [16]u8, keys: *const aacsdrive.Keys) ?[16]u8 {
    const km = aacsdrive.mediaKey(mkb, keys.processingKeys()) orelse return null;
    return aacs.aesG(km, vid.*);
}

fn copy(dst: []u8, s: []const u8) void {
    const n = @min(dst.len - 1, s.len);
    @memcpy(dst[0..n], s[0..n]);
    dst[n] = 0;
}
