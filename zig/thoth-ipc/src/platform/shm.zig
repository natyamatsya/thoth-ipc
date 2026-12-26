// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception OR MIT
// SPDX-FileCopyrightText: 2025-2026 natyamatsya and thoth-ipc contributors
//
// Port of cpp-ipc/src/libipc/platform/posix/shm_posix.cpp — a named,
// inter-process shared memory handle binary-compatible with thoth::shm::handle.
// The mapped region ends with a trailing atomic<int32> reference counter shared
// between all processes mapping the same segment (C++ calc_size/get_mem).
//
// Uses std.posix for mmap/munmap and std.c for the POSIX shm-specific calls
// (shm_open/shm_unlink have no std.posix wrapper). No hand-rolled externs.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const c = std.c;
const shmname = @import("shmname.zig");
const layout = @import("../transport/layout.zig");

const perms: c.mode_t = 0o666;

/// How long an opener waits for the creator of a fresh object to size it
/// before assuming the creator died and sizing it itself (Rust
/// `SHM_SIZE_WAIT_TIMEOUT`). The real wait is one syscall on the creator's
/// side; this is a liveness backstop.
const size_wait_timeout_ns: i128 = 2 * std.time.ns_per_s;
const o_create: c_int = @bitCast(c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true });
const o_open: c_int = @bitCast(c.O{ .ACCMODE = .RDWR });

pub const ShmError = error{ InvalidArgument, OsError };

pub const OpenMode = enum { create, open, create_or_open };

/// Total mapped size including the trailing atomic<int32> ref-counter.
/// Mirrors C++ calc_size(user_size): align(user_size,4) + sizeof(int32).
pub fn calcSize(user_size: usize) usize {
    const a = ((user_size - 1) / 4 + 1) * 4;
    return a + 4;
}

pub const ShmHandle = struct {
    mem: []align(std.heap.page_size_min) u8,
    user_size: usize,
    posix_name_buf: [256]u8,
    posix_name_len: usize,

    /// Acquire a named shared memory region of `size` user bytes.
    pub fn acquire(name: []const u8, size: usize, mode: OpenMode) ShmError!ShmHandle {
        if (name.len == 0 or !shmname.fits(name)) return ShmError.InvalidArgument;
        if (size == 0) return ShmError.InvalidArgument;

        var self: ShmHandle = undefined;
        self.user_size = size;
        const total = calcSize(size);

        const posix_name = shmname.makeShmName(&self.posix_name_buf, name);
        self.posix_name_len = posix_name.len;
        var cbuf: [257]u8 = undefined;
        @memcpy(cbuf[0..posix_name.len], posix_name);
        cbuf[posix_name.len] = 0;
        const cname: [*:0]const u8 = @ptrCast(&cbuf);

        var fd: c_int = -1;
        var need_truncate = false;
        switch (mode) {
            .create => {
                fd = c.shm_open(cname, o_create, perms);
                if (fd == -1) return ShmError.OsError;
                need_truncate = true;
            },
            .open => {
                fd = c.shm_open(cname, o_open, perms);
                if (fd == -1) return ShmError.OsError;
            },
            .create_or_open => {
                while (true) {
                    fd = c.shm_open(cname, o_create, perms);
                    if (fd != -1) {
                        need_truncate = true;
                        break;
                    }
                    if (posix.errno(fd) != .EXIST) return ShmError.OsError;
                    fd = c.shm_open(cname, o_open, perms);
                    if (fd != -1) break;
                    // Its last owner unlinked it between the two calls: the name
                    // is free again, so start over (C++ opens or creates in one
                    // atomic call and never sees this).
                    if (posix.errno(fd) != .NOENT) return ShmError.OsError;
                }
            },
        }
        defer _ = c.close(fd);

        _ = c.fchmod(fd, perms);

        // Only the exclusive creator sizes the object: XNU accepts exactly one
        // sizing ftruncate per shm object. Everyone else waits for that size to
        // become visible — mapping (and touching) it earlier is a SIGBUS.
        if (need_truncate) {
            try truncate(fd, total);
        } else if (mode == .create_or_open and !waitUntilSized(fd, total)) {
            // Still undersized: the creator crashed between shm_open(O_EXCL)
            // and its ftruncate, leaving a zero-length husk. Size it ourselves.
            try truncate(fd, total);
        }

        self.mem = posix.mmap(
            null,
            total,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        ) catch return ShmError.OsError;

        // Increment the trailing ref-counter (mirrors C++ get_mem).
        _ = @atomicRmw(i32, self.refCountPtr(), .Add, 1, .acq_rel);
        return self;
    }

    pub inline fn ptr(self: *const ShmHandle) [*]u8 {
        return self.mem.ptr;
    }

    /// Current value of the trailing acc_ ref-counter (mirrors C++ handle::ref()
    /// / Rust ShmHandle::ref_count). After acquire, the first opener sees 1.
    pub fn refCount(self: *const ShmHandle) i32 {
        return @atomicLoad(i32, self.refCountPtr(), .acquire);
    }

    fn refCountPtr(self: *const ShmHandle) *i32 {
        return @ptrCast(@alignCast(self.mem.ptr + self.mem.len - 4));
    }

    fn posixName(self: *const ShmHandle) []const u8 {
        return self.posix_name_buf[0..self.posix_name_len];
    }

    /// Decrement the ref-counter, unmap, and unlink when we were the last.
    pub fn release(self: *ShmHandle) void {
        _ = self.releaseRef();
    }

    /// `release`, returning the ref count from before it (C++ `shm::release`):
    /// 1 means this was the last handle and the segment is gone.
    pub fn releaseRef(self: *ShmHandle) i32 {
        const prev = @atomicRmw(i32, self.refCountPtr(), .Sub, 1, .acq_rel);
        posix.munmap(self.mem);
        if (prev <= 1) unlinkName(self.posixName());
        return prev;
    }

    /// Remove the backing storage for a named shm segment without a handle.
    pub fn clearStorage(name: []const u8) void {
        if (!shmname.fits(name)) return; // no such segment: acquire refuses it
        var buf: [256]u8 = undefined;
        unlinkName(shmname.makeShmName(&buf, name));
    }
};

/// Current size of the shm object behind `fd`, 0 if it can't be read.
/// XNU shm fds aren't seekable (lseek fails with ESPIPE), so Darwin asks
/// fstat, which reports the size rounded up to a page, as C++ and Rust do.
/// std.c has no fstat on Linux, where lseek on the tmpfs fd works.
fn objectSize(fd: c_int) usize {
    if (comptime builtin.os.tag.isDarwin()) {
        var st: c.Stat = undefined;
        if (c.fstat(fd, &st) != 0 or st.size < 0) return 0;
        return @intCast(st.size);
    }
    const end = c.lseek(fd, 0, c.SEEK.END);
    return if (end < 0) 0 else @intCast(end);
}

/// ftruncate to `total`, tolerating the EINVAL XNU returns when a peer already
/// sized the object, as long as it ended up at least that large.
fn truncate(fd: c_int, total: usize) ShmError!void {
    if (c.ftruncate(fd, @intCast(total)) == 0) return;
    if (posix.errno(-1) == .INVAL and objectSize(fd) >= total) return;
    return ShmError.OsError;
}

/// Wait for the creator to size the object to at least `total` bytes. False
/// if the deadline passes first, which means the creator died mid-create.
fn waitUntilSized(fd: c_int, total: usize) bool {
    const deadline = layout.nowNs() + size_wait_timeout_ns;
    var k: u32 = 0;
    while (objectSize(fd) < total) {
        if (layout.nowNs() >= deadline) return false;
        layout.adaptiveYield(&k);
    }
    return true;
}

fn unlinkName(posix_name: []const u8) void {
    var cbuf: [257]u8 = undefined;
    @memcpy(cbuf[0..posix_name.len], posix_name);
    cbuf[posix_name.len] = 0;
    _ = c.shm_unlink(@ptrCast(&cbuf));
}

test "calcSize matches C++ calc_size" {
    try std.testing.expectEqual(@as(usize, 22788), calcSize(22784));
    try std.testing.expectEqual(@as(usize, 8), calcSize(4));
    try std.testing.expectEqual(@as(usize, 8), calcSize(1));
}

test "an opener maps a segment another handle already sized" {
    // The opener path waits for the creator's size via objectSize(); on macOS
    // that once read 0 forever (lseek ESPIPE), failing after the 2 s backstop.
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "zig_shm_opener_{d}", .{std.c.getpid()});
    ShmHandle.clearStorage(name);
    defer ShmHandle.clearStorage(name);

    var creator = try ShmHandle.acquire(name, 64, .create);
    defer creator.release();

    const start = layout.nowNs();
    var opener = try ShmHandle.acquire(name, 64, .create_or_open);
    defer opener.release();
    try std.testing.expect(layout.nowNs() - start < size_wait_timeout_ns);
    try std.testing.expectEqual(@as(i32, 2), opener.refCount());

    opener.ptr()[0] = 0x5a;
    try std.testing.expectEqual(@as(u8, 0x5a), creator.ptr()[0]);
}

test "acquire survives the last owner unlinking the name meanwhile" {
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "zig_shm_churn_{d}", .{std.c.getpid()});
    ShmHandle.clearStorage(name);
    defer ShmHandle.clearStorage(name);

    const Churn = struct {
        fn run(n: []const u8, failures: *u32) void {
            for (0..20_000) |_| {
                var h = ShmHandle.acquire(n, 64, .create_or_open) catch {
                    failures.* += 1;
                    continue;
                };
                h.release();
            }
        }
    };
    var failures = [_]u32{ 0, 0 };
    const other = try std.Thread.spawn(.{}, Churn.run, .{ name, &failures[0] });
    Churn.run(name, &failures[1]);
    other.join();
    try std.testing.expectEqual([_]u32{ 0, 0 }, failures);
}
