// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception OR MIT
// SPDX-FileCopyrightText: 2025-2026 natyamatsya and thoth-ipc contributors
//
// Port of cpp-ipc/src/libipc/platform/posix/shm_name.h — produces POSIX
// shm-safe names byte-identical to the C++, Rust and Swift implementations.
// See context/xlang-channel-abi.md §1.

const std = @import("std");
const builtin = @import("builtin");
const layout = @import("../transport/layout.zig");
const abi = @import("../abi_generated.zig");

/// macOS PSHMNAMLEN is 31; Linux allows up to ~255. 0 = no truncation.
pub const shm_name_max: usize = if (builtin.os.tag == .macos) 31 else 0;

/// Size of the buffers the logical object names are built in.
const name_buf_len = 256;

/// Whether `makeShmName` can turn the logical `name` into a POSIX one.
pub fn fits(name: []const u8) bool {
    return name.len < if (shm_name_max == 0) name_buf_len else 512;
}

/// Whether the names of all objects of channel `name` fit their buffers, going
/// by the longest one: the guard sidecar of a waiter's condition. A channel
/// whose name does not fit cannot be opened.
pub fn channelNameFits(prefix: []const u8, name: []const u8) bool {
    const suffix_len = @max(abi.sync_abi_suffix_mutex.len, abi.sync_abi_suffix_condition.len);
    const longest = "__THOTH_SHM__" ++ "RD_CONN__" ++ "_WAITER_COND_";
    return prefix.len + name.len + longest.len + suffix_len < name_buf_len;
}

/// FNV-1a 64-bit — identical to C++ fnv1a_64() and Rust fnv1a_64().
pub fn fnv1a64(data: []const u8) u64 {
    var hash: u64 = 0xcbf2_9ce4_8422_2325;
    for (data) |byte| {
        hash ^= @as(u64, byte);
        hash = hash *% 0x0000_0100_0000_01b3;
    }
    return hash;
}

/// Fixed-width 16-char lowercase hex, MSB-first (mirrors Swift toHex16 / Rust to_hex).
fn toHex16(val: u64, out: *[16]u8) void {
    const digits = "0123456789abcdef";
    var v = val;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        out[i] = digits[@intCast(v & 0xf)];
        v >>= 4;
    }
}

/// Produce a POSIX shm-safe name (with leading '/') into `buf`, returning the
/// used slice. When `shm_name_max > 0`, names whose POSIX form would exceed the
/// limit are shortened to `/<first-13-chars>_<16-hex-FNV-1a>`. Byte-identical to
/// the C++ make_shm_name() and the Swift/Rust ports.
pub fn makeShmName(buf: []u8, name: []const u8) []const u8 {
    // Build the '/'-prefixed form first.
    var tmp_buf: [512]u8 = undefined;
    var full: []const u8 = undefined;
    if (name.len > 0 and name[0] == '/') {
        full = name;
    } else {
        tmp_buf[0] = '/';
        @memcpy(tmp_buf[1 .. 1 + name.len], name);
        full = tmp_buf[0 .. 1 + name.len];
    }

    if (shm_name_max == 0 or full.len <= shm_name_max) {
        @memcpy(buf[0..full.len], full);
        return buf[0..full.len];
    }

    // 1 (underscore) + 16 (hex) = 17-byte suffix; keep up to prefix_len body bytes.
    const hash_suffix_len: usize = 17;
    const prefix_len: usize = if (shm_name_max > hash_suffix_len + 1)
        shm_name_max - hash_suffix_len - 1
    else
        0;

    var hex: [16]u8 = undefined;
    toHex16(fnv1a64(full), &hex);

    var n: usize = 0;
    buf[n] = '/';
    n += 1;
    if (prefix_len > 0) {
        const body = full[1..]; // drop leading '/'
        const take = @min(prefix_len, body.len);
        @memcpy(buf[n .. n + take], body[0..take]);
        n += take;
    }
    buf[n] = '_';
    n += 1;
    @memcpy(buf[n .. n + 16], &hex);
    n += 16;
    return buf[0..n];
}

// --- Byte-exact logical object names (C++ make_public_abi_prefix) ----------------------
// make_public_abi_prefix(prefix, TAG, name) = prefix + "__THOTH_SHM__" + TAG + name.
// The default channel prefix is "" (see Swift Route.connect / Rust).

/// Ring: __THOTH_SHM__QU_CONN__<name>__<DataSize>__<AlignSize>.
pub fn ringName(buf: []u8, prefix: []const u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}__THOTH_SHM__QU_CONN__{s}__{d}__{d}", .{
        prefix, name, layout.data_length, layout.align_size,
    }) catch unreachable;
}

/// cc_id endpoint-identity counter: __THOTH_SHM__CA_CONN__ — PREFIX-GLOBAL (no
/// channel name), matching C++ cc_acc. A per-channel counter makes a C++ sender
/// and a Zig receiver collide on cc_id and the receiver silently drops messages.
pub fn ccIdName(buf: []u8, prefix: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}__THOTH_SHM__CA_CONN__", .{prefix}) catch unreachable;
}

/// Multi-writer channel message-id counter: __THOTH_SHM__AC_CONN__<name> — shared
/// per-channel (C++ AC_CONN__), so two concurrent writers never collide in a
/// receiver's reassembly cache. Cleared by clearStorage (unlike CA_CONN__).
pub fn acConnName(buf: []u8, prefix: []const u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}__THOTH_SHM__AC_CONN__{s}", .{ prefix, name }) catch unreachable;
}

/// Chunk storage: __THOTH_SHM__CHUNK_INFO__<chunk_size> — prefix-global.
pub fn chunkShmName(buf: []u8, prefix: []const u8, chunk_size: usize) []const u8 {
    return std.fmt.bufPrint(buf, "{s}__THOTH_SHM__CHUNK_INFO__{d}", .{ prefix, chunk_size }) catch unreachable;
}

test "fnv1a64 golden (notify hash input)" {
    // Golden from context/xlang-channel-abi.md §8: ("","xchan") notify hash.
    const h = fnv1a64("__THOTH_SHM__NOTIFY__xchan");
    try std.testing.expectEqual(@as(u64, 0x098e889ce378ae04), h);
}

test "makeShmName passthrough short" {
    var buf: [256]u8 = undefined;
    const out = makeShmName(&buf, "short");
    try std.testing.expectEqualStrings("/short", out);
}

test "makeShmName shortens over 31 on macOS" {
    if (shm_name_max == 0) return;
    var buf: [256]u8 = undefined;
    const long = "__THOTH_SHM__QU_CONN__mychannel__64__8"; // > 31 with leading '/'
    const out = makeShmName(&buf, long);
    try std.testing.expect(out.len <= shm_name_max);
    try std.testing.expect(out[0] == '/');
    try std.testing.expect(out[out.len - 17] == '_');
}

test "shm-name goldens — byte-exact with abi/abi.json names[]" {
    const liveness = @import("../transport/liveness.zig");
    var buf: [128]u8 = undefined;
    // Each build writes `buf`, compared before the next overwrites it.
    try std.testing.expectEqualStrings(abi.name_golden_ring, ringName(&buf, "", "xchan"));
    try std.testing.expectEqualStrings(abi.name_golden_cc_id, ccIdName(&buf, ""));
    try std.testing.expectEqualStrings(abi.name_golden_msg_id, acConnName(&buf, "", "xchan"));
    try std.testing.expectEqualStrings(abi.name_golden_chunk, chunkShmName(&buf, "", 1024));
    try std.testing.expectEqualStrings(abi.name_golden_liveness, liveness.livenessName(&buf, "", "xchan"));
    // POSIX shortening: the 35-char ring name shortens on macOS (shm_name_max=31).
    var buf2: [128]u8 = undefined;
    try std.testing.expectEqualStrings(abi.name_golden_ring_posix, makeShmName(&buf2, abi.name_golden_ring));
}
