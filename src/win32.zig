//! Windows helpers that do not go through std.Io.Threaded (whose Windows implementation uses Windows 7/8
//! NTDLL calls) or through a Windows 8-only API, so the plugin can run on Windows Vista and later.

const std = @import("std");
const windows = std.os.windows;

const PathError = error{ OutOfMemory, NotFound };

const OPEN_EXISTING = 3;
const FILE_ATTRIBUTE_NORMAL = 0x80;
const FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
const FILE_SHARE_READ = 0x1;
const FILE_SHARE_WRITE = 0x2;
const FILE_SHARE_DELETE = 0x4;
const GENERIC_READ = 0x80000000;
const BCRYPT_USE_SYSTEM_PREFERRED_RNG = 0x00000002;

extern "kernel32" fn CreateFileW(
    lpFileName: windows.LPCWSTR,
    dwDesiredAccess: windows.DWORD,
    dwShareMode: windows.DWORD,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: windows.DWORD,
    dwFlagsAndAttributes: windows.DWORD,
    hTemplateFile: ?windows.HANDLE,
) callconv(.winapi) windows.HANDLE;

extern "kernel32" fn CloseHandle(hObject: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn ReadFile(
    hFile: windows.HANDLE,
    lpBuffer: [*]u8,
    nNumberOfBytesToRead: windows.DWORD,
    lpNumberOfBytesRead: *windows.DWORD,
    lpOverlapped: ?*anyopaque,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetFinalPathNameByHandleW(
    hFile: windows.HANDLE,
    lpszFilePath: [*]u16,
    cchFilePath: windows.DWORD,
    dwFlags: windows.DWORD,
) callconv(.winapi) windows.DWORD;

extern "kernel32" fn GetFullPathNameW(
    lpFileName: windows.LPCWSTR,
    nBufferLength: windows.DWORD,
    lpBuffer: [*]u16,
    lpFilePart: ?*?[*]u16,
) callconv(.winapi) windows.DWORD;

extern "kernel32" fn GetFileAttributesW(lpFileName: windows.LPCWSTR) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetSystemTimeAsFileTime(lpSystemTimeAsFileTime: *windows.FILETIME) callconv(.winapi) void;

extern "bcrypt" fn BCryptGenRandom(
    hAlgorithm: ?*anyopaque,
    pbBuffer: [*]u8,
    cbBuffer: u32,
    dwFlags: u32,
) callconv(.winapi) i32;

fn widePath(gpa: std.mem.Allocator, path: []const u8) PathError![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidUtf8 => error.NotFound,
    };
}

fn stripExtendedPrefix(gpa: std.mem.Allocator, path: []u8) ![]u8 {
    const unc_prefix = "\\\\?\\UNC\\";
    const prefix = "\\\\?\\";
    if (std.mem.startsWith(u8, path, unc_prefix)) {
        const tail = path[unc_prefix.len..];
        const out = try gpa.alloc(u8, tail.len + 2);
        out[0] = '\\';
        out[1] = '\\';
        @memcpy(out[2..], tail);
        gpa.free(path);
        return out;
    }
    if (std.mem.startsWith(u8, path, prefix)) {
        const out = try gpa.dupe(u8, path[prefix.len..]);
        gpa.free(path);
        return out;
    }
    return path;
}

fn utf16Path(gpa: std.mem.Allocator, buf: []const u16) PathError![]u8 {
    return std.unicode.utf16LeToUtf8Alloc(gpa, buf) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotFound,
    };
}

/// Absolute path with symlinks resolved (Vista+: GetFinalPathNameByHandleW), like realpath(3).
pub fn realPath(gpa: std.mem.Allocator, path: []const u8) PathError![]u8 {
    const wide = try widePath(gpa, path);
    defer gpa.free(wide);

    const handle = CreateFileW(wide.ptr, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, null);
    if (handle != windows.INVALID_HANDLE_VALUE) {
        defer _ = CloseHandle(handle);
        var stack: [1024]u16 = undefined;
        var n = GetFinalPathNameByHandleW(handle, &stack, stack.len, 0);
        if (n != 0) {
            if (n < stack.len) {
                return stripExtendedPrefix(gpa, try utf16Path(gpa, stack[0..n]));
            }
            const buf = try gpa.alloc(u16, n + 1);
            defer gpa.free(buf);
            n = GetFinalPathNameByHandleW(handle, buf.ptr, @intCast(buf.len), 0);
            if (n != 0 and n < buf.len)
                return stripExtendedPrefix(gpa, try utf16Path(gpa, buf[0..n]));
        }
    }

    // Fall back to lexical normalization for paths that cannot be opened.
    var stack: [1024]u16 = undefined;
    var n = GetFullPathNameW(wide.ptr, stack.len, &stack, null);
    if (n == 0) return error.NotFound;
    if (n >= stack.len) {
        const buf = try gpa.alloc(u16, n + 1);
        defer gpa.free(buf);
        n = GetFullPathNameW(wide.ptr, @intCast(buf.len), buf.ptr, null);
        if (n == 0 or n >= buf.len) return error.NotFound;
        if (GetFileAttributesW(@ptrCast(buf.ptr)) == windows.INVALID_FILE_ATTRIBUTES) return error.NotFound;
        return utf16Path(gpa, buf[0..n]);
    }
    if (GetFileAttributesW(@ptrCast(&stack)) == windows.INVALID_FILE_ATTRIBUTES) return error.NotFound;
    return utf16Path(gpa, stack[0..n]);
}

/// A local file read straight from the OS, like Zig's file API without its std.Io.Threaded machinery.
/// Returns null if the file cannot be opened or read, is larger than `max`, or allocation fails.
pub fn readFileAlloc(gpa: std.mem.Allocator, path: []const u8, max: usize) ?[]u8 {
    const wide = widePath(gpa, path) catch return null;
    defer gpa.free(wide);
    const handle = CreateFileW(wide.ptr, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
    if (handle == windows.INVALID_HANDLE_VALUE) return null;
    defer _ = CloseHandle(handle);

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        var got: windows.DWORD = 0;
        if (!ReadFile(handle, &chunk, chunk.len, &got, null).toBool()) return null;
        if (got == 0) break;
        if (list.items.len + got > max) return null;
        list.appendSlice(gpa, chunk[0..got]) catch return null;
    }
    return list.toOwnedSlice(gpa) catch null;
}

/// Milliseconds since the Unix epoch (GetSystemTimeAsFileTime: 100 ns units since 1601, Vista-compatible).
pub fn wallMs() i64 {
    var ft: windows.FILETIME = undefined;
    GetSystemTimeAsFileTime(&ft);
    const t: u64 = (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    return @divTrunc(@as(i64, @bitCast(t)), 10_000) - 11_644_473_600_000;
}

pub fn randomBytes(buf: []u8) bool {
    if (buf.len == 0) return true;
    return BCryptGenRandom(null, buf.ptr, @intCast(buf.len), BCRYPT_USE_SYSTEM_PREFERRED_RNG) >= 0;
}
