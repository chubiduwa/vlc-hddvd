//! Text the plugin carries itself, from two files: each file's text is XORed with the salt below and
//! base64-encoded, so the plain text does not appear in the source.

const std = @import("std");

const Entry = struct {
    salt: [8]u8,
    data: []const u8,
};

const entry_0 = Entry{
    .salt = .{ 0xef, 0x11, 0xdf, 0x28, 0x9b, 0xfd, 0x68, 0x61 },
    .data = "11LnHq/KLiTdUOgY3rtYUtcpmmmiuFxSqSXsGti+XFXeUulqqs1QIuUh7RirzVhUrFeZbt3NWFHfIe9p3s1YUd8l7hypvF1V3iCZGd7LWyfeKeodo8wrWdgnnRGoxC4j2yGdHanOKifZKJwYq8krINkomhivyl5R2VSaHarFWyLfUJ1t3cwtVqsh62vZyy1X2iPpGK3KXyTYU+8drM4sUddU6RiiyF9Y3CTqGKi4LFbXV+htqcoqUNYhnRzayisgqVKdad27XCDdKewer8hbJKxX6BreyVFX2Smbad3MLCPWGw==",
};

const entry_1 = Entry{
    .salt = .{ 0xd6, 0x6a, 0xe2, 0x8e, 0x4a, 0x73, 0xde, 0xf7 },
    .data = "5lOkt3tC7sXvLtW6D0DrtZJS1r9/RZ3C4FnXuHJLncf2UcL4e3nqwuMsp796R+zFlSvQtwlH58TlLNu7ekbsteFT0M8IQf7M9hzRhAxC58eXW6e2e0Tms+5a1Lp5R+fD5VPWyHJD7caSU6G2akj+geJg1c9/Nea25lOktnlAmMDkWNPMDkfvsZdc1s1zMOnO5VnCtWoF6NruYKG2fUHnw5Uv2roMSp20kyjXt3JHnMLiXafLCULms+BcwrVqBef94l/QyHw26sflKabIe0PpxuIv1r8ONZ+25F/VynlC7bH2UcL4e0PU",
};

/// Decodes the first entry's text into `out` (the file verbatim, comments included). Null when `out` is
/// too small.
pub fn text0(out: []u8) ?[]const u8 {
    return decode(&entry_0, out);
}

/// Decodes the second entry's text into `out` (the file verbatim, comments included). Null when `out` is
/// too small.
pub fn text1(out: []u8) ?[]const u8 {
    return decode(&entry_1, out);
}

fn decode(entry: anytype, out: []u8) ?[]const u8 {
    const n = std.base64.standard.Decoder.calcSizeForSlice(entry.data) catch return null;
    if (out.len < n) return null;
    std.base64.standard.Decoder.decode(out[0..n], entry.data) catch return null;
    for (out[0..n], 0..) |*b, i| b.* ^= entry.salt[i % entry.salt.len];
    return out[0..n];
}

test "the texts decode" {
    const testing = std.testing;
    var buf: [1024]u8 = undefined;
    try testing.expect(text0(&buf).?.len > 0);
    try testing.expect(text1(&buf).?.len > 0);
    var small: [4]u8 = undefined;
    try testing.expect(text0(&small) == null);
    try testing.expect(text1(&small) == null);
}
