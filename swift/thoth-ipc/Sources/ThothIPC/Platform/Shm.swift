// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception OR MIT
// SPDX-FileCopyrightText: 2025-2026 natyamatsya and thoth-ipc contributors
//
// Port of cpp-ipc/src/libipc/platform/posix/shm_posix.cpp
// POSIX shared memory handle — binary-compatible with thoth::shm::handle.

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Atomics
import ThothIPCShim

// MARK: - Open mode

/// Open mode for shared memory segments.
/// Mirrors `thoth::shm::create` / `thoth::shm::open` from the C++ library.
public enum ShmOpenMode: Sendable {
    /// Create exclusively — fail if already exists.
    case create
    /// Open existing — fail if it does not exist.
    case open
    /// Create if missing, open if already exists.
    case createOrOpen
}

// MARK: - Layout helpers

/// Alignment of the trailing `atomic<int32_t>` ref-counter — matches C++ `calc_size()`.
private let refCountAlign = MemoryLayout<Int32>.alignment  // 4

/// Total mapped size including the trailing ref-counter.
/// Mirrors C++ `calc_size(user_size)`.
func calcSize(_ userSize: Int) -> Int {
    let aligned = ((userSize &- 1) / refCountAlign + 1) * refCountAlign
    return aligned + MemoryLayout<Int32>.size
}

// MARK: - ShmHandle

/// A named, inter-process shared memory region.
///
/// Binary-compatible with `thoth::shm::handle` from the C++ libipc library.
/// The mapped region ends with a trailing `atomic<int32_t>` reference counter
/// shared between all processes mapping the same segment.
///
/// `ShmHandle` is `~Copyable`: ownership is explicit and the mapping is
/// released in `deinit`.
public struct ShmHandle: ~Copyable, @unchecked Sendable {
    // @unchecked Sendable: the shm region is process-shared by design;
    // callers are responsible for synchronisation of the mapped memory.

    let mem: UnsafeMutableRawPointer
    let totalSize: Int
    let userSize_: Int
    let posixName: String
    /// Ref count *before* our own increment — 0 means we were first.
    let prevRef: Int32

    // MARK: Acquire

    /// Acquire a named shared memory region of `size` bytes.
    public static func acquire(name: String, size: Int, mode: ShmOpenMode) throws(IpcError) -> ShmHandle {
        guard !name.isEmpty else { throw .invalidArgument("name is empty") }
        guard size > 0 else { throw .invalidArgument("size must be > 0") }

        let posixName = makeShmName(name)
        let total = calcSize(size)
        let perms: mode_t = 0o666

        let (fd, needTruncate): (Int32, Bool)
        switch mode {
        case .create:
            let f = posixName.withCString { thoth_ipc_shm_open_create($0, perms) }
            guard f != -1 else { throw .osError(errno) }
            (fd, needTruncate) = (f, true)

        case .open:
            let f = posixName.withCString { thoth_ipc_shm_open_open($0, perms) }
            guard f != -1 else { throw .osError(errno) }
            (fd, needTruncate) = (f, false)

        case .createOrOpen:
            var f: Int32
            var created = false
            while true {
                f = posixName.withCString { thoth_ipc_shm_open_create($0, perms) }
                if f != -1 { created = true; break }
                guard errno == EEXIST else { throw .osError(errno) }
                f = posixName.withCString { thoth_ipc_shm_open_open($0, perms) }
                if f != -1 { break }
                // Its last owner unlinked it between the two calls: the name is
                // free again, so start over (C++ opens or creates in one atomic
                // call and never sees this).
                guard errno == ENOENT else { throw .osError(errno) }
            }
            (fd, needTruncate) = (f, created)
        }

        fchmod(fd, perms)

        // Sizing contract (as in C++, Rust and Zig): XNU sizes a shm object exactly once, so
        // only the exclusive creator sizes it, and an opener waits until that size shows.
        // Mapped before it, the zero-length object failed: macOS refuses the mapping (EINVAL),
        // and on Linux the ref-count increment below wrote past its end (SIGBUS).
        do {
            if needTruncate {
                try truncate(fd, to: total)
            } else if mode == .createOrOpen, !waitUntilSized(fd, total) {
                // Still undersized: the creator died between shm_open and its ftruncate,
                // leaving a zero-length husk. Size it ourselves.
                try truncate(fd, to: total)
            }
        } catch {
            close(fd)
            throw error
        }

        let raw = mmap(nil, total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        close(fd)
        guard raw != MAP_FAILED, let mem = raw else { throw .osError(errno) }

        // Increment the trailing ref-counter (mirrors C++ get_mem).
        let prev = withRefCount(mem, total) { $0.loadThenWrappingIncrement(ordering: .acquiringAndReleasing) }

        return ShmHandle(
            mem: mem,
            totalSize: total,
            userSize_: size,
            posixName: posixName,
            prevRef: prev
        )
    }

    // MARK: Accessors

    /// Pointer to the user-visible region.
    public var ptr: UnsafeMutableRawPointer { mem }

    /// User-requested size (the usable portion).
    public var userSize: Int { userSize_ }

    /// Total mapped size (including the trailing ref-counter).
    public var mappedSize: Int { totalSize }

    /// POSIX name (with leading '/').
    public var name: String { posixName }

    /// Ref count *before* our own increment during acquire (0 = we were first).
    public var previousRefCount: Int32 { prevRef }

    /// Current reference count.
    public var refCount: Int32 {
        withRefCount(mem, totalSize) { $0.load(ordering: .acquiring) }
    }

    // MARK: Unlink

    /// Force-remove the backing file. Does NOT release the mapping.
    public func unlink() {
        unlinkPosixShmNameIfExists(posixName)
    }

    /// Remove a named shm segment by name without needing an open handle.
    public static func unlink(name: String) {
        unlinkPosixShmNameIfExists(makeShmName(name))
    }

    /// Remove the backing storage for a named shm segment.
    public static func clearStorage(name: String) {
        unlink(name: name)
    }

    // MARK: Deinit

    deinit {
        let prev = withRefCount(mem, totalSize) { $0.loadThenWrappingDecrement(ordering: .acquiringAndReleasing) }
        munmap(mem, totalSize)
        if prev <= 1 { unlink() }
    }
}

// MARK: - Sizing helpers

/// How long an opener waits for the creator to size a segment it just created before
/// taking the creator for dead. The creator's window is one syscall; this is a liveness
/// backstop (Rust SHM_SIZE_WAIT_TIMEOUT, Zig size_wait_timeout_ns).
private let sizeWaitTimeout: Duration = .seconds(2)

/// `ftruncate(fd, total)`, accepting XNU's EINVAL for an object a peer already sized to at
/// least `total` bytes.
private func truncate(_ fd: Int32, to total: Int) throws(IpcError) {
    if ftruncate(fd, off_t(total)) == 0 { return }
    let err = errno
    if err == EINVAL, thoth_ipc_shm_size(fd) >= Int64(total) { return }
    throw .osError(err)
}

/// Waits until the object behind `fd` is at least `total` bytes: its creator has sized it.
/// False when the deadline passes first.
private func waitUntilSized(_ fd: Int32, _ total: Int) -> Bool {
    let deadline = ContinuousClock.now + sizeWaitTimeout
    var k = 0
    while thoth_ipc_shm_size(fd) < Int64(total) {
        if ContinuousClock.now >= deadline { return false }
        if k < 128 { k += 1; sched_yield() } else { usleep(100) }
    }
    return true
}

// MARK: - Ref-counter helper

/// Calls `body` with an `UnsafeAtomic<Int32>` view of the trailing ref-counter
/// in a mapped region. The `UnsafeAtomic` is destroyed after the call.
///
/// - Safety: `mem` must point to a valid mapped region of at least `totalSize` bytes.
private func withRefCount<R>(
    _ mem: UnsafeMutableRawPointer,
    _ totalSize: Int,
    _ body: (UnsafeAtomic<Int32>) -> R
) -> R {
    let offset = totalSize - MemoryLayout<Int32>.size
    // UnsafeAtomic.init(at:) requires a pointer to AtomicStorage.
    // On all supported platforms Int32.AtomicStorage == Int32, so we
    // rebind through a raw pointer to avoid the type-system mismatch.
    let rawPtr = mem.advanced(by: offset)
    let storagePtr = rawPtr.bindMemory(to: UnsafeAtomic<Int32>.Storage.self, capacity: 1)
    let atomic = UnsafeAtomic<Int32>(at: storagePtr)
    return body(atomic)
    // Note: UnsafeAtomic.destroy() must NOT be called here — we do not own
    // the storage (it lives in the shm region).
}

@discardableResult
private func unlinkPosixShmNameIfExists(_ posixName: String) -> Bool {
    let (ret, err): (Int32, Int32) = posixName.withCString {
        errno = 0
        let unlinkRet = shm_unlink($0)
        return (unlinkRet, errno)
    }
    if ret == 0 {
        return true
    }

    // ENOENT means the segment is already gone, which is equivalent to
    // successful cleanup.
    if err == ENOENT {
        return true
    }
    return false
}
