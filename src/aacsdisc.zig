//! The AACS keys of a disc (the disc-side half of aacs.zig): the AACS folder (found by content: the first
//! root folder holding MKBROM.AACS, the *_BAK mirrors behind), its title key files, and the volume unique
//! key (VUK) of each, looked up by disc ID in a KEYDB.cfg (libaacs's syntax and locations, or
//! --hddvd-keydb=<file>). The keys go to `vfs.Fs.setKeys`, which decrypts from then on.
//!
//! A disc without an AACS folder, or a decrypted copy that kept one, plays as it is. An encrypted disc
//! whose keys cannot be found is reported to the user (`report`), and does not open.
//!
//! The drive handshake's keys (the host certificate, the processing keys) are carried by the plugin itself
//! (embedded_keys.zig), so a physical disc needs no keys file: the volume ID is read and the VUK computed.

const std = @import("std");
const builtin = @import("builtin");
const vlc = @import("vlc");
const vfs = @import("vfs.zig");
const aacs = @import("aacs.zig");
const aacsdrive = @import("aacsdrive.zig");
const aacsdrv = @import("aacsdrv.zig");
const embedded_keys = @import("embedded_keys.zig");
const win32 = if (builtin.os.tag == .windows) @import("win32.zig") else struct {};

const gpa = std.heap.c_allocator;

extern fn hddvd_inherit_string(obj: *vlc.vlc_object_t, name: [*:0]const u8) ?[*:0]u8;
extern fn hddvd_free(p: ?*anyopaque) void;
extern fn hddvd_dialog_error(obj: *vlc.vlc_object_t, title: [*:0]const u8, text: [*:0]const u8) void;

fn log(obj: *vlc.vlc_object_t, prio: c_int, src: std.builtin.SourceLocation, comptime fmt: [*:0]const u8, args: anytype) void {
    @call(.auto, vlc.vlc_Log, .{ obj, prio, "hddvd", src.file, @as(c_uint, src.line), src.fn_name, fmt } ++ args);
}

/// Where the README explains how to play encrypted discs.
const help_url = "https://github.com/chubiduwa/vlc-hddvd#encrypted-discs";

/// Why an encrypted disc has no keys.
pub const Missing = union(enum) {
    /// No KEYDB.cfg was found.
    no_keydb,
    /// The KEYDB.cfg set in the preferences (--hddvd-keydb) cannot be read.
    unreadable_keydb,
    /// The database has no entry for the disc (its first title key file's disc ID).
    unknown_disc: [20]u8,
    /// The database's VUK for the disc does not open its title key file.
    wrong_key: [20]u8,
    /// A drive was set (--hddvd-aacs-drive) and could not supply the volume ID: see the log.
    drive,
    /// The drive refused the host certificate: its MKB revokes it.
    drive_revoked,
};

pub const Result = union(enum) {
    /// Nothing to decrypt: no AACS folder, or a copy whose content is already decrypted.
    none,
    /// The disc's keys (`gpa.create`d), for `vfs.Fs.setKeys`.
    keys: *aacs.Keys,
    /// The disc is encrypted and cannot be played.
    missing: Missing,
};

/// Probes the disc (read as stored: call it before `setKeys`).
pub fn load(obj: *vlc.vlc_object_t, fs: *vfs.Fs) Result {
    const dir = findDir(fs) orelse return .none;
    defer gpa.free(dir);

    const names = fs.listDir(gpa, dir) catch return .none;
    defer vfs.freeNames(gpa, names);

    const db = loadDbText(obj);
    const text = switch (db) {
        .text => |t| t,
        else => null,
    };
    defer if (text) |t| gpa.free(t);
    if (text) |t| log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: the key database has %u disc entries", .{@as(c_uint, @intCast(aacs.countDb(t)))});

    var keys: aacs.Keys = .{};
    var drive: DriveKeys = .{};
    var missing: ?Missing = switch (db) {
        .text => null,
        .none => .no_keydb,
        .unreadable => .unreadable_keydb,
    };
    for (names) |name| {
        if (!std.ascii.startsWithIgnoreCase(name, "VTKF") or !std.ascii.endsWithIgnoreCase(name, ".AACS")) continue;
        const rel = std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name }) catch continue;
        defer gpa.free(rel);
        const bytes = (fs.readFile(gpa, rel) catch null) orelse continue;
        defer gpa.free(bytes);
        if (bytes.len != aacs.tkf_len) continue;
        const tkf_bytes: *const [aacs.tkf_len]u8 = bytes[0..aacs.tkf_len];

        const id = aacs.discId(bytes);
        const from_db = if (text) |t| aacs.findVuk(t, id) else null;
        const vuk = from_db orelse drive.resolve(obj, fs, dir, text) orelse {
            // The drive's failures replace the "no key" message when the user named the drive, or when the
            // drive proved it is a real AACS one by revoking our certificate. A derived device can be anything
            // (it is found from where the disc lives), so its other failures stay in the log.
            const revoked = if (drive.failure) |f| f == error.Revoked else false;
            const loud = drive.attempted and (drive.explicit or revoked);
            if (loud) {
                missing = if (revoked) .drive_revoked else .drive;
            } else if (missing == null) {
                missing = .{ .unknown_disc = id };
            }
            continue;
        };
        const tkf = aacs.parseTkf(tkf_bytes, vuk) catch |err| {
            if (err == error.BadMac) missing = .{ .wrong_key = id };
            continue;
        };
        _ = keys.add(tkf, std.mem.sliceTo(tkf_bytes[0x10..][0..12], 0));
    }

    if (keys.n > 0) {
        log(obj, vlc.VLC_MSG_INFO, @src(), "AACS: %u title key file(s) known", .{@as(c_uint, @intCast(keys.n))});
        const k = gpa.create(aacs.Keys) catch return .{ .missing = .no_keydb };
        k.* = keys;
        return .{ .keys = k };
    }
    if (!contentEncrypted(fs)) {
        log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: the content is not encrypted (a decrypted copy)", .{});
        return .none;
    }
    return .{ .missing = missing orelse .no_keydb };
}

/// The keys files looked for, by the names the common AACS key tools use (plain hex lines, so the same parser
/// reads them). A single combined file is not a thing any tool writes: put extra keys in KEYDB.cfg instead,
/// whose `| HC |` / `| PK |` lines are read too, as libaacs does.
const key_file_names = [_][]const u8{ "HostKeyCertificate.txt", "ProcessingDeviceKeysSimple.txt" };

/// The folders keys files are looked for in, when --hddvd-aacs-keys is not set: the same configuration
/// folders as KEYDB.cfg, then the folder of --hddvd-keydb if that is set.
const key_dirs: []const struct { env: []const u8, rel: []const u8 } = switch (builtin.os.tag) {
    .windows => &.{.{ .env = "APPDATA", .rel = "\\aacs\\" }},
    .macos => &.{
        .{ .env = "HOME", .rel = "/Library/Preferences/aacs/" },
        .{ .env = "HOME", .rel = "/.config/aacs/" },
    },
    else => &.{
        .{ .env = "XDG_CONFIG_HOME", .rel = "/aacs/" },
        .{ .env = "HOME", .rel = "/.config/aacs/" },
    },
};

/// The AACS keys the drive handshake and the media key need, from --hddvd-aacs-keys (a comma-separated list
/// of files) or, when that is not set, from files of the names above in the usual folders, and last from the
/// keys the plugin carries itself (embedded_keys.zig). Nothing disc specific: the same keys serve every disc.
fn loadKeys(obj: *vlc.vlc_object_t) aacsdrive.Keys {
    var keys: aacsdrive.Keys = .{};

    if (hddvd_inherit_string(obj, "hddvd-aacs-keys")) |list| {
        defer hddvd_free(list);
        var it = std.mem.splitScalar(u8, std.mem.span(list), ',');
        var nbuf: [1024]u8 = undefined;
        while (it.next()) |item| {
            const path = std.mem.trim(u8, item, " \t");
            if (path.len == 0) continue;
            const z = std.fmt.bufPrintSentinel(&nbuf, "{s}", .{path}, 0) catch continue;
            if (readPath(path)) |t| {
                defer gpa.free(t);
                const k = aacsdrive.parseKeys(t);
                aacsdrive.merge(&keys, k);
                log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: keys file %s: host key %s, %u processing key(s)", .{
                    z.ptr,
                    @as([*:0]const u8, if (k.host != null) "yes" else "no"),
                    @as(c_uint, @intCast(k.n_processing)),
                });
            } else {
                log(obj, vlc.VLC_MSG_ERR, @src(), "AACS: cannot read the keys file %s", .{z.ptr});
            }
        }
        seedEmbedded(&keys);
        return keys;
    }

    var buf: [1024]u8 = undefined;
    for (key_dirs) |d| {
        const base = env(d.env) orelse continue;
        defer gpa.free(base);
        for (key_file_names) |name| {
            const path = std.fmt.bufPrintSentinel(&buf, "{s}{s}{s}", .{ base, d.rel, name }, 0) catch continue;
            if (readPath(path)) |t| {
                defer gpa.free(t);
                const k = aacsdrive.parseKeys(t);
                aacsdrive.merge(&keys, k);
                log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: keys file %s (%u keys)", .{ path.ptr, @as(c_uint, @intCast(k.n_processing)) });
            }
        }
    }
    if (keys.host == null) {
        // nothing found in the configuration folders: the folder of the key database, if one is set
        if (hddvd_inherit_string(obj, "hddvd-keydb")) |db| {
            defer hddvd_free(db);
            const dir = std.fs.path.dirname(std.mem.span(db)) orelse "";
            for (key_file_names) |name| {
                const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0) catch continue;
                if (readPath(path)) |t| {
                    defer gpa.free(t);
                    aacsdrive.merge(&keys, aacsdrive.parseKeys(t));
                    log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: keys file %s", .{path.ptr});
                }
            }
        }
    }
    seedEmbedded(&keys);
    return keys;
}

/// Seeds the keys the plugin carries itself (src/embedded_keys.zig: the host key and the processing keys,
/// base64 + salt encoded there; text0 is the host key certificate, text1 the processing keys). Merged
/// last, so files on disk win (merge: the first host key wins, processing keys accumulate): with no keys
/// file at all, a physical disc still gets its volume ID.
fn seedEmbedded(keys: *aacsdrive.Keys) void {
    var buf: [1024]u8 = undefined;
    if (embedded_keys.text0(&buf)) |t| {
        aacsdrive.merge(keys, aacsdrive.parseKeys(t));
    }
    if (embedded_keys.text1(&buf)) |t| {
        aacsdrive.merge(keys, aacsdrive.parseKeys(t));
    }
}

/// Keys from a drive. With --hddvd-aacs-drive and the keys above, the volume ID is read from the physical
/// disc in that drive (which must be the disc being played); with the disc's MKB and a processing key, that
/// gives the volume unique key when the key database has no entry for the disc.
///
/// The drive is queried once per disc: the answer is the volume's, so every title key file of the disc uses
/// the same key.
const DriveKeys = struct {
    done: bool = false,
    vuk: ?[16]u8 = null,
    /// Whether a drive was asked.
    attempted: bool = false,
    /// Whether the user named it (--hddvd-aacs-drive): only then is every failure worth a dialog.
    explicit: bool = false,
    /// Why the drive could not help, when it could not.
    failure: ?aacsdrv.Failure = null,

    fn resolve(self: *DriveKeys, obj: *vlc.vlc_object_t, fs: *vfs.Fs, dir: []const u8, db: ?[]const u8) ?[16]u8 {
        if (self.done) return self.vuk;
        self.done = true;

        // The drive: --hddvd-aacs-drive if set, else the one the disc is on (a mounted disc names it, so
        // changing discs or drives never needs a restart).
        var drv_path: ?[]u8 = null;
        defer if (drv_path) |p| gpa.free(p);
        if (hddvd_inherit_string(obj, "hddvd-aacs-drive")) |opt| {
            defer hddvd_free(opt);
            const t = std.mem.trim(u8, std.mem.span(opt), " \t");
            if (t.len > 0) {
                self.explicit = true;
                drv_path = gpa.dupe(u8, t) catch return null;
            }
        }
        if (drv_path == null) {
            const folder = fs.folder() orelse {
                log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: an image: no drive to ask for a volume ID", .{});
                return null;
            };
            drv_path = aacsdrv.deviceForDisc(folder);
            if (drv_path == null) {
                log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: the disc is not on a drive: no volume ID to read", .{});
                return null;
            }
        }
        self.attempted = true;
        const drv = drv_path.?;
        var dbuf: [256]u8 = undefined;
        const dz = std.fmt.bufPrintSentinel(&dbuf, "{s}", .{drv}, 0) catch return null;
        log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: asking %s for the volume ID", .{dz.ptr});
        var keys = loadKeys(obj);
        if (db) |t| aacsdrive.merge(&keys, aacsdrive.parseKeys(t));
        if (keys.host == null) {
            self.failure = error.NoHostKey;
            log(obj, vlc.VLC_MSG_ERR, @src(), "AACS: no usable host key (not the built-in one, not in %s, not in KEYDB.cfg, not in --hddvd-aacs-keys)", .{@as([*:0]const u8, default_hint)});
            return null;
        }
        log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: %u processing key(s) for the media key", .{@as(c_uint, @intCast(keys.n_processing))});

        var nonce: [20]u8 = undefined;
        newNonce(&nonce);
        var detail: [256]u8 = @splat(0);
        const vid = aacsdrv.readVid(drv, &keys, &nonce, &detail) catch |f| {
            self.failure = f;
            const more = std.mem.sliceTo(&detail, 0);
            var msg: [512]u8 = undefined;
            const m = std.fmt.bufPrintSentinel(&msg, "AACS: no volume ID from {s}: {s}", .{
                dz.ptr, failureText(f),
            }, 0) catch "AACS: no volume ID";
            if (more.len > 0) {
                log(obj, vlc.VLC_MSG_ERR, @src(), "%s (%s)", .{ m.ptr, more.ptr });
            } else {
                log(obj, vlc.VLC_MSG_ERR, @src(), "%s", .{m.ptr});
            }
            return null;
        };
        var vbuf: [33]u8 = undefined;
        log(obj, vlc.VLC_MSG_INFO, @src(), "AACS: volume ID %s (from %s; it is a secret, do not publish it)", .{
            hexZ(&vbuf, &vid.id), dz.ptr,
        });

        if (keys.n_processing == 0) {
            log(obj, vlc.VLC_MSG_ERR, @src(), "AACS: the keys file has no | PK | processing key, so no media key", .{});
            return null;
        }
        const rel = std.fmt.allocPrint(gpa, "{s}/MKBROM.AACS", .{dir}) catch return null;
        defer gpa.free(rel);
        const mkb: ?[]u8 = fs.readFile(gpa, rel) catch null;
        defer if (mkb) |m| gpa.free(m);
        const mkb_bytes = mkb orelse {
            log(obj, vlc.VLC_MSG_ERR, @src(), "AACS: cannot read the MKB of the disc", .{});
            return null;
        };

        const vuk = aacsdrv.volumeUniqueKey(mkb_bytes, &vid.id, &keys) orelse {
            log(obj, vlc.VLC_MSG_ERR, @src(), "AACS: no processing key matches the disc's MKB (a newer MKB needs a device key)", .{});
            return null;
        };
        self.vuk = vuk;
        log(obj, vlc.VLC_MSG_INFO, @src(), "AACS: volume unique key computed from the drive's volume ID", .{});
        return vuk;
    }
};

/// Why the drive could not supply the volume ID, for the log and the dialog.
fn failureText(f: aacsdrv.Failure) []const u8 {
    return switch (f) {
        error.NoHostKey => "no usable | HC | host key line (40 hex digits for the key, 184 for the certificate), in the built-in keys or in the files",
        error.Open => "the drive could not be opened",
        error.Revoked => "the drive has revoked the host certificate (its MKB is newer than the certificate)",
        error.AgidBusy => "all of the drive's AGIDs are in use (another program may have it open)",
        error.Refused => "the drive refused the exchange (is an AACS HD DVD in the drive?)",
        error.BadKey => "the host private key and certificate do not fit together",
        error.Unverified => "the volume ID the drive returned does not match its MAC",
        error.Unsupported => "this platform cannot send the AACS commands",
        error.Io => "the drive did not answer",
    };
}

/// A fresh challenge for the drive handshake (20 bytes, as AACS's nonces are).
fn newNonce(out: *[20]u8) void {
    if (builtin.os.tag == .windows) {
        if (!win32.randomBytes(out)) @panic("BCryptGenRandom failed");
        return;
    }
    var t: std.Io.Threaded = .init_single_threaded;
    t.io().randomSecure(out) catch t.io().random(out);
}

/// Hex into a NUL-terminated buffer (for the C log format).
fn hexZ(out: []u8, bytes: []const u8) [*:0]const u8 {
    const digits = "0123456789ABCDEF";
    var i: usize = 0;
    for (bytes) |b| {
        if (i + 2 >= out.len) break;
        out[i] = digits[b >> 4];
        out[i + 1] = digits[b & 15];
        i += 2;
    }
    out[i] = 0;
    return @ptrCast(out.ptr);
}

/// The AACS folder: the first root folder holding MKBROM.AACS, preferring those not named *_BAK.
fn findDir(fs: *vfs.Fs) ?[]u8 {
    const dirs = fs.listDir(gpa, "") catch return null;
    defer vfs.freeNames(gpa, dirs);
    for ([2]bool{ true, false }) |skip_bak| {
        for (dirs) |name| {
            if (skip_bak and std.ascii.endsWithIgnoreCase(name, "_BAK")) continue;
            const rel = std.fmt.allocPrint(gpa, "{s}/MKBROM.AACS", .{name}) catch return null;
            defer gpa.free(rel);
            if (fs.exists(rel)) return gpa.dupe(u8, name) catch null;
        }
    }
    return null;
}

/// Whether the disc's content is still encrypted: an Advanced Content playlist still wrapped, or
/// scrambled packs at the start of the first EVOBs (a decrypted copy keeps the AACS folder, but clears
/// both).
fn contentEncrypted(fs: *vfs.Fs) bool {
    if (fs.listDir(gpa, "ADV_OBJ")) |names| {
        defer vfs.freeNames(gpa, names);
        for (names) |name| {
            if (!std.ascii.endsWithIgnoreCase(name, ".XPL")) continue;
            const rel = std.fmt.allocPrint(gpa, "ADV_OBJ/{s}", .{name}) catch continue;
            defer gpa.free(rel);
            const d = (fs.readFile(gpa, rel) catch null) orelse continue;
            defer gpa.free(d);
            if (aacs.fileEncrypted(d)) return true;
        }
    } else |_| {}

    const names = fs.listDir(gpa, "HVDVD_TS") catch return false;
    defer vfs.freeNames(gpa, names);
    var evobs: usize = 0;
    for (names) |name| {
        if (!std.ascii.endsWithIgnoreCase(name, ".EVO")) continue;
        if (evobs == 4) break;
        evobs += 1;
        const rel = std.fmt.allocPrint(gpa, "HVDVD_TS/{s}", .{name}) catch continue;
        defer gpa.free(rel);
        var f = fs.openFile(rel) catch continue;
        defer f.close();
        var pack: [aacs.pack_len]u8 = undefined;
        for (0..512) |k| {
            if ((f.pread(k * aacs.pack_len, &pack) catch break) != pack.len) break;
            if (aacs.classifyPack(&pack) == .scrambled) return true;
        }
    }
    return false;
}

/// Tells the user why an encrypted disc cannot play (a VLC error dialog, and the log).
pub fn report(obj: *vlc.vlc_object_t, why: Missing) void {
    var buf: [1024]u8 = undefined;
    var hex: [40]u8 = undefined;
    const text = switch (why) {
        .no_keydb => std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS). Playing it needs a key database, KEYDB.cfg, with the disc's key, and none was found.
            \\
            \\Put KEYDB.cfg in {s}, or set its path in Preferences (All > Input / Codecs > Access modules > HD DVD).
            \\
            \\See {s}
        , .{ default_hint, help_url }, 0),
        .unreadable_keydb => std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS). Playing it needs a key database, KEYDB.cfg, with the disc's key, and the one set in Preferences cannot be read.
            \\
            \\Check its path (All > Input / Codecs > Access modules > HD DVD).
            \\
            \\See {s}
        , .{help_url}, 0),
        .unknown_disc => |id| std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS), and the key database has no key for it (disc ID {s}).
            \\
            \\Add the disc's entry to KEYDB.cfg.
            \\
            \\See {s}
        , .{ idHex(&hex, &id), help_url }, 0),
        .drive_revoked => std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS), and its drive has revoked the host certificate the plugin uses: the drive will not give out the disc's volume ID, so the plugin cannot compute its key.
            \\
            \\A drive revokes certificates when it is shown a newer AACS MKB, and a newer certificate cannot be made up. This disc needs its key in KEYDB.cfg instead.
            \\
            \\See {s}
        , .{help_url}, 0),
        .drive => std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS). The drive set in Preferences could not supply the disc's volume ID, and the key database has no key for it either.
            \\
            \\The log says why: the keys file, the drive path, the disc (it must be the one in the drive), or the drive no longer accepting the host certificate.
            \\
            \\See {s}
        , .{help_url}, 0),
        .wrong_key => |id| std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS), and the key database's key for it is wrong (disc ID {s}).
            \\
            \\Correct the disc's entry in KEYDB.cfg.
            \\
            \\See {s}
        , .{ idHex(&hex, &id), help_url }, 0),
    } catch return;
    log(obj, vlc.VLC_MSG_ERR, @src(), "%s", .{text.ptr});
    hddvd_dialog_error(obj, "Encrypted HD DVD", text.ptr);
}

fn idHex(buf: *[40]u8, id: *const [20]u8) []const u8 {
    const hex = "0123456789ABCDEF";
    for (id, 0..) |b, i| {
        buf[i * 2] = hex[b >> 4];
        buf[i * 2 + 1] = hex[b & 15];
    }
    return buf;
}

// ---- the key database ---------------------------------------------------------------------------------------

/// Where libaacs looks for KEYDB.cfg: its configuration folder under an environment variable.
const default_paths: []const struct { env: []const u8, rel: []const u8 } = switch (builtin.os.tag) {
    .windows => &.{.{ .env = "APPDATA", .rel = "\\aacs\\KEYDB.cfg" }},
    .macos => &.{
        .{ .env = "HOME", .rel = "/Library/Preferences/aacs/KEYDB.cfg" },
        .{ .env = "HOME", .rel = "/.config/aacs/KEYDB.cfg" },
    },
    else => &.{
        .{ .env = "XDG_CONFIG_HOME", .rel = "/aacs/KEYDB.cfg" },
        .{ .env = "HOME", .rel = "/.config/aacs/KEYDB.cfg" },
    },
};

/// The same, for the user.
const default_hint = switch (builtin.os.tag) {
    .windows => "%APPDATA%\\aacs\\",
    .macos => "~/Library/Preferences/aacs/ or ~/.config/aacs/",
    else => "~/.config/aacs/",
};

const DbText = union(enum) { text: []u8, none, unreadable };

/// The KEYDB.cfg text (owned): --hddvd-keydb=<file> if set, else the first of libaacs's locations that
/// exists.
fn loadDbText(obj: *vlc.vlc_object_t) DbText {
    if (hddvd_inherit_string(obj, "hddvd-keydb")) |s| {
        defer hddvd_free(s);
        if (readPath(std.mem.span(s))) |t| {
            log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: key database %s", .{s});
            return .{ .text = t };
        }
        log(obj, vlc.VLC_MSG_ERR, @src(), "AACS: cannot read the key database %s", .{s});
        return .unreadable;
    }
    for (default_paths) |d| {
        const base = env(d.env) orelse continue;
        defer gpa.free(base);
        const path = std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ base, d.rel }, 0) catch return .none;
        defer gpa.free(path);
        if (readPath(path)) |t| {
            log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: key database %s", .{path.ptr});
            return .{ .text = t };
        }
    }
    log(obj, vlc.VLC_MSG_DBG, @src(), "AACS: no key database", .{});
    return .none;
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

/// An environment variable (owned): from the process environment on Windows (UTF-16, so any user name
/// works), from the C library elsewhere (the same one VLC uses).
fn env(name: []const u8) ?[]u8 {
    if (builtin.os.tag == .windows) {
        const e: std.process.Environ = .{ .block = .global };
        return e.getAlloc(gpa, name) catch null;
    }
    var z: [64]u8 = undefined;
    const nz = std.fmt.bufPrintSentinel(&z, "{s}", .{name}, 0) catch return null;
    const v = getenv(nz.ptr) orelse return null;
    return gpa.dupe(u8, std.mem.span(v)) catch null;
}

/// Reads a local file straight from the OS. Not through VLC: a stream would run VLC's stream filters and
/// playlist probes over it. Zig's own file API uses no C runtime, so nothing crosses VLC's on Windows.
fn readPath(path: []const u8) ?[]u8 {
    if (builtin.os.tag == .windows)
        return win32.readFileAlloc(gpa, path, 64 << 20);
    var t: std.Io.Threaded = .init_single_threaded;
    return std.Io.Dir.cwd().readFileAlloc(t.io(), path, gpa, .limited(64 << 20)) catch null;
}
