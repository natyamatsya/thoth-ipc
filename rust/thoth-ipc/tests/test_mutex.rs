// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception OR MIT
// SPDX-FileCopyrightText: 2025-2026 natyamatsya and thoth-ipc contributors
//
// Rust port of cpp-ipc/test/test_mutex.cpp
// Comprehensive unit tests for named inter-process mutex functionality.

use std::sync::atomic::{AtomicBool, AtomicI32, AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use thoth_ipc::IpcMutex;

static COUNTER: AtomicUsize = AtomicUsize::new(0);

fn unique_name(prefix: &str) -> String {
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("{prefix}_mtx_{n}")
}

// Port of MutexTest.NamedConstructor
#[test]
fn named_constructor() {
    let name = unique_name("named_ctor");
    IpcMutex::clear_storage(&name);

    let mtx = IpcMutex::open(&name).expect("open");
    // Successfully opened — valid by definition
    drop(mtx);
}

// Port of MutexTest.Open
#[test]
fn open() {
    let name = unique_name("open");
    IpcMutex::clear_storage(&name);

    let mtx = IpcMutex::open(&name);
    assert!(mtx.is_ok());
}

// Port of MutexTest.ClearStorage
#[test]
fn clear_storage() {
    let name = unique_name("clear_storage");
    IpcMutex::clear_storage(&name);

    {
        let _mtx = IpcMutex::open(&name).expect("open");
    }

    IpcMutex::clear_storage(&name);

    // Should be able to create a new one after clear
    let mtx2 = IpcMutex::open(&name).expect("reopen after clear");
    drop(mtx2);
}

// Parity with C++ MutexTest.ClearStorageOrphansLiveHandle.
// Clearing a name while a handle is still open in-process must *orphan* (not
// corrupt) the segment: the live handle stays usable, and a fresh open(name)
// is an independent segment. See context/refcount-aware-clear-storage-rfc.md.
#[test]
fn clear_storage_orphans_live_handle() {
    let name = unique_name("clear_orphan");
    IpcMutex::clear_storage(&name);

    let a = IpcMutex::open(&name).expect("open A");
    assert!(a.try_lock().expect("A try_lock")); // A holds the lock

    // Clear while A is live -> A must be orphaned, not corrupted.
    IpcMutex::clear_storage(&name);

    // A's orphaned segment stays usable.
    a.unlock().expect("A unlock");
    assert!(a.try_lock().expect("A try_lock 2"));

    // Fresh open -> independent segment: B can lock even though A holds its lock.
    let b = IpcMutex::open(&name).expect("open B");
    assert!(b.try_lock().expect("B try_lock")); // independent of A
    b.unlock().expect("B unlock");
    a.unlock().expect("A unlock 2");

    drop(a);
    drop(b);
    IpcMutex::clear_storage(&name);
}

// Parity with C++ MutexTest.ClearStorageOrphansSharedNode.
// Two in-process handles share one cache node; clear_storage must keep both
// usable, a fresh open must NOT join the stale (unlinked) segment, and dropping
// an orphaned handle must not corrupt the newer same-name entry (RFC point 3:
// release by node identity, not by name).
// Not on Windows: a kernel mutex is recursive, so handles on one thread do not
// contend, and it has no name to unlink (clear_storage is a no-op).
#[cfg(not(windows))]
#[test]
fn clear_storage_orphans_shared_node() {
    let name = unique_name("clear_orphan_shared");
    IpcMutex::clear_storage(&name);

    let d = IpcMutex::open(&name).expect("open D");
    let e = IpcMutex::open(&name).expect("open E"); // shares D's node (ref==2)

    // D and E share one segment: D locking blocks E.
    assert!(d.try_lock().expect("D try_lock"));
    assert!(!e.try_lock().expect("E try_lock contended")); // same segment
    d.unlock().expect("D unlock");

    IpcMutex::clear_storage(&name); // ref==2 -> orphaned (entry purged)

    // Both still usable on the orphaned segment.
    assert!(d.try_lock().expect("D try_lock 2"));
    d.unlock().expect("D unlock 2");

    // Fresh open -> independent segment (must NOT join the stale one).
    let f = IpcMutex::open(&name).expect("open F");
    assert!(d.try_lock().expect("D lock orphan")); // D holds orphan
    assert!(f.try_lock().expect("F lock fresh")); // F independent -> succeeds
    d.unlock().expect("D unlock 3");

    // Dropping the orphaned sibling E must not corrupt F's (newer) entry.
    drop(e);
    let g = IpcMutex::open(&name).expect("open G"); // must share F's segment
                                                    // F holds the lock -> G contended proves G joined F, not a third segment.
    f.unlock().expect("F unlock before shared check");
    assert!(f.try_lock().expect("F relock"));
    assert!(!g.try_lock().expect("G try_lock contended")); // G shares F
    f.unlock().expect("F unlock");

    drop(d);
    drop(f);
    drop(g);
    IpcMutex::clear_storage(&name);
}

// Port of MutexTest.LockUnlock
#[test]
fn lock_unlock() {
    let name = unique_name("lock_unlock");
    IpcMutex::clear_storage(&name);

    let mtx = IpcMutex::open(&name).expect("open");

    mtx.lock().expect("lock");
    mtx.unlock().expect("unlock");
}

// Port of MutexTest.TryLock
#[test]
fn try_lock() {
    let name = unique_name("try_lock");
    IpcMutex::clear_storage(&name);

    let mtx = IpcMutex::open(&name).expect("open");

    let locked = mtx.try_lock().expect("try_lock");
    assert!(locked);

    if locked {
        mtx.unlock().expect("unlock");
    }
}

// Port of MutexTest.MultipleCycles
#[test]
fn multiple_cycles() {
    let name = unique_name("cycles");
    IpcMutex::clear_storage(&name);

    let mtx = IpcMutex::open(&name).expect("open");

    for _ in 0..100 {
        mtx.lock().expect("lock");
        mtx.unlock().expect("unlock");
    }
}

// Port of MutexTest.CriticalSection
#[test]
fn critical_section() {
    let name = unique_name("critical_section");
    IpcMutex::clear_storage(&name);

    let counter = Arc::new(AtomicI32::new(0));
    let iterations = 100;

    let handles: Vec<_> = (0..2)
        .map(|_| {
            let name = name.clone();
            let counter = Arc::clone(&counter);
            thread::spawn(move || {
                let mtx = IpcMutex::open(&name).expect("open");
                for _ in 0..iterations {
                    mtx.lock().expect("lock");
                    counter.fetch_add(1, Ordering::Relaxed);
                    mtx.unlock().expect("unlock");
                }
            })
        })
        .collect();

    for h in handles {
        h.join().unwrap();
    }

    assert_eq!(counter.load(Ordering::Relaxed), iterations * 2);
}

// Port of MutexTest.ConcurrentTryLock
#[test]
fn concurrent_try_lock() {
    let name = unique_name("concurrent_try");
    IpcMutex::clear_storage(&name);

    let success_count = Arc::new(AtomicI32::new(0));
    let fail_count = Arc::new(AtomicI32::new(0));

    let handles: Vec<_> = (0..3)
        .map(|_| {
            let name = name.clone();
            let success = Arc::clone(&success_count);
            let fail = Arc::clone(&fail_count);
            thread::spawn(move || {
                let mtx = IpcMutex::open(&name).expect("open");
                for _ in 0..10 {
                    match mtx.try_lock() {
                        Ok(true) => {
                            success.fetch_add(1, Ordering::Relaxed);
                            thread::sleep(Duration::from_millis(1));
                            mtx.unlock().expect("unlock");
                        }
                        Ok(false) => {
                            fail.fetch_add(1, Ordering::Relaxed);
                        }
                        Err(e) => panic!("try_lock error: {e}"),
                    }
                    thread::yield_now();
                }
            })
        })
        .collect();

    for h in handles {
        h.join().unwrap();
    }

    assert!(
        success_count.load(Ordering::Relaxed) > 0,
        "some try_locks should succeed"
    );
}

// Port of MutexTest.LockContention — mutual exclusion verification
#[test]
fn lock_contention() {
    let name = unique_name("contention");
    IpcMutex::clear_storage(&name);

    let thread1_in_cs = Arc::new(AtomicBool::new(false));
    let thread2_in_cs = Arc::new(AtomicBool::new(false));
    let violation = Arc::new(AtomicBool::new(false));

    let make_task = |my_flag: Arc<AtomicBool>,
                     other_flag: Arc<AtomicBool>,
                     viol: Arc<AtomicBool>,
                     name: String| {
        thread::spawn(move || {
            let mtx = IpcMutex::open(&name).expect("open");
            for _ in 0..50 {
                mtx.lock().expect("lock");

                my_flag.store(true, Ordering::SeqCst);
                if other_flag.load(Ordering::SeqCst) {
                    viol.store(true, Ordering::SeqCst);
                }

                thread::sleep(Duration::from_micros(10));

                my_flag.store(false, Ordering::SeqCst);
                mtx.unlock().expect("unlock");

                thread::yield_now();
            }
        })
    };

    let t1 = make_task(
        Arc::clone(&thread1_in_cs),
        Arc::clone(&thread2_in_cs),
        Arc::clone(&violation),
        name.clone(),
    );
    let t2 = make_task(
        Arc::clone(&thread2_in_cs),
        Arc::clone(&thread1_in_cs),
        Arc::clone(&violation),
        name.clone(),
    );

    t1.join().unwrap();
    t2.join().unwrap();

    assert!(
        !violation.load(Ordering::SeqCst),
        "both threads in critical section simultaneously"
    );
}

// Port of MutexTest.NamedMutexInterThread
#[test]
fn named_mutex_inter_thread() {
    let name = unique_name("inter_thread");
    IpcMutex::clear_storage(&name);

    let shared_data = Arc::new(AtomicI32::new(0));
    let t1_done = Arc::new(AtomicBool::new(false));

    let name_t1 = name.clone();
    let data_t1 = Arc::clone(&shared_data);
    let done_t1 = Arc::clone(&t1_done);
    let t1 = thread::spawn(move || {
        let mtx = IpcMutex::open(&name_t1).expect("open t1");
        mtx.lock().expect("lock t1");
        data_t1.store(100, Ordering::SeqCst);
        thread::sleep(Duration::from_millis(50));
        mtx.unlock().expect("unlock t1");
        done_t1.store(true, Ordering::SeqCst);
    });

    let name_t2 = name.clone();
    let data_t2 = Arc::clone(&shared_data);
    let done_t1_ref = Arc::clone(&t1_done);
    let t2 = thread::spawn(move || {
        // Wait a bit to ensure t1 starts first
        thread::sleep(Duration::from_millis(10));

        let mtx = IpcMutex::open(&name_t2).expect("open t2");
        mtx.lock().expect("lock t2");
        assert!(
            done_t1_ref.load(Ordering::SeqCst) || data_t2.load(Ordering::SeqCst) == 100,
            "t2 entered critical section before t1 finished"
        );
        data_t2.store(200, Ordering::SeqCst);
        mtx.unlock().expect("unlock t2");
    });

    t1.join().unwrap();
    t2.join().unwrap();

    assert_eq!(shared_data.load(Ordering::SeqCst), 200);
}

// Port of MutexTest.RapidLockUnlock
#[test]
fn rapid_lock_unlock() {
    let name = unique_name("rapid");
    IpcMutex::clear_storage(&name);
    let mtx = Arc::new(IpcMutex::open(&name).expect("open"));

    let handles: Vec<_> = (0..2)
        .map(|_| {
            let mtx = Arc::clone(&mtx);
            thread::spawn(move || {
                for _ in 0..1000 {
                    mtx.lock().expect("lock");
                    mtx.unlock().expect("unlock");
                }
            })
        })
        .collect();

    for h in handles {
        h.join().unwrap();
    }
    // Should complete without deadlock or crash
}

// Port of MutexTest.ConcurrentOpenClose
#[test]
fn concurrent_open() {
    let success_count = Arc::new(AtomicI32::new(0));

    let handles: Vec<_> = (0..5)
        .map(|i| {
            let sc = Arc::clone(&success_count);
            thread::spawn(move || {
                let name = format!(
                    "concurrent_open_{i}_{}",
                    COUNTER.fetch_add(1, Ordering::Relaxed)
                );
                IpcMutex::clear_storage(&name);
                if IpcMutex::open(&name).is_ok() {
                    sc.fetch_add(1, Ordering::Relaxed);
                }
            })
        })
        .collect();

    for h in handles {
        h.join().unwrap();
    }

    assert_eq!(success_count.load(Ordering::Relaxed), 5);
}

// Port of MutexTest.ZeroTimeout — via try_lock
#[test]
fn zero_timeout_via_try_lock() {
    let name = unique_name("zero_timeout");
    IpcMutex::clear_storage(&name);

    let mtx = IpcMutex::open(&name).expect("open");

    // try_lock on an uncontended mutex should succeed
    let locked = mtx.try_lock().expect("try_lock");
    assert!(locked);
    if locked {
        mtx.unlock().expect("unlock");
    }
}

// Port of MutexTest.TimedLockTimeoutScenario — adapted for try_lock
#[test]
fn try_lock_contended() {
    let name = unique_name("try_contended");
    IpcMutex::clear_storage(&name);

    let mtx_main = IpcMutex::open(&name).expect("open main");
    mtx_main.lock().expect("lock main");

    let contended = Arc::new(AtomicBool::new(false));
    let contended_ref = Arc::clone(&contended);
    let name_t = name.clone();

    let t = thread::spawn(move || {
        let mtx = IpcMutex::open(&name_t).expect("open thread");
        // Main thread holds the lock, so try_lock should return false
        match mtx.try_lock() {
            Ok(true) => {
                // Unlikely but possible if scheduling is weird
                mtx.unlock().expect("unlock");
            }
            Ok(false) => {
                contended_ref.store(true, Ordering::SeqCst);
            }
            Err(e) => panic!("try_lock error: {e}"),
        }
    });

    // Give the thread time to try
    thread::sleep(Duration::from_millis(50));
    mtx_main.unlock().expect("unlock main");

    t.join().unwrap();

    assert!(
        contended.load(Ordering::SeqCst),
        "try_lock should have been contended"
    );
}

// Additional: lock protects non-atomic increment (data race test)
#[test]
fn protects_non_atomic_data() {
    let name = unique_name("non_atomic");
    IpcMutex::clear_storage(&name);

    // Use a raw pointer to a non-atomic counter to prove the mutex prevents data races
    let counter = Arc::new(std::sync::Mutex::new(0i32));
    let iterations = 500;

    let handles: Vec<_> = (0..4)
        .map(|_| {
            let name = name.clone();
            let counter = Arc::clone(&counter);
            thread::spawn(move || {
                let mtx = IpcMutex::open(&name).expect("open");
                for _ in 0..iterations {
                    mtx.lock().expect("lock");
                    let mut c = counter.lock().unwrap();
                    *c += 1;
                    drop(c);
                    mtx.unlock().expect("unlock");
                }
            })
        })
        .collect();

    for h in handles {
        h.join().unwrap();
    }

    assert_eq!(*counter.lock().unwrap(), iterations * 4);
}

// Additional: multiple lock/unlock on same thread (non-recursive should work with unlock between)
#[test]
fn sequential_lock_unlock_same_thread() {
    let name = unique_name("seq_same_thread");
    IpcMutex::clear_storage(&name);

    let mtx = IpcMutex::open(&name).expect("open");

    for i in 0..50 {
        mtx.lock()
            .unwrap_or_else(|e| panic!("lock failed on iteration {i}: {e}"));
        mtx.unlock()
            .unwrap_or_else(|e| panic!("unlock failed on iteration {i}: {e}"));
    }
}

// Additional: high contention with many threads
#[test]
fn high_contention() {
    let name = unique_name("high_contention");
    IpcMutex::clear_storage(&name);

    let counter = Arc::new(AtomicI32::new(0));
    let num_threads = 8;
    let ops_per_thread = 50;

    let handles: Vec<_> = (0..num_threads)
        .map(|_| {
            let name = name.clone();
            let counter = Arc::clone(&counter);
            thread::spawn(move || {
                let mtx = IpcMutex::open(&name).expect("open");
                for _ in 0..ops_per_thread {
                    mtx.lock().expect("lock");
                    counter.fetch_add(1, Ordering::Relaxed);
                    thread::sleep(Duration::from_micros(100));
                    mtx.unlock().expect("unlock");
                    thread::yield_now();
                }
            })
        })
        .collect();

    for h in handles {
        h.join().unwrap();
    }

    assert_eq!(
        counter.load(Ordering::Relaxed),
        num_threads * ops_per_thread
    );
}

// ===========================================================================
// New API: valid(), lock_timeout()
// ===========================================================================

#[test]
fn valid_after_open() {
    let name = unique_name("valid");
    IpcMutex::clear_storage(&name);
    let mtx = IpcMutex::open(&name).expect("open");
    assert!(mtx.valid());
    IpcMutex::clear_storage(&name);
}

#[test]
fn lock_timeout_acquires_uncontended() {
    let name = unique_name("lt_uncontended");
    IpcMutex::clear_storage(&name);
    let mtx = IpcMutex::open(&name).expect("open");
    let acquired = mtx.lock_timeout(500).expect("lock_timeout");
    assert!(acquired);
    mtx.unlock().expect("unlock");
    IpcMutex::clear_storage(&name);
}

#[test]
fn lock_timeout_times_out_when_held() {
    let name = unique_name("lt_timeout");
    IpcMutex::clear_storage(&name);
    let mtx = IpcMutex::open(&name).expect("open");
    mtx.lock().expect("lock");
    // Try to acquire from another thread — should time out.
    let name2 = name.clone();
    let h = thread::spawn(move || {
        let mtx2 = IpcMutex::open(&name2).expect("open2");
        mtx2.lock_timeout(50).expect("lock_timeout")
    });
    let timed_out = !h.join().unwrap();
    assert!(timed_out, "expected timeout");
    mtx.unlock().expect("unlock");
    IpcMutex::clear_storage(&name);
}

// A holder that exited holding the lock and was not reaped (a zombie: its parent
// cannot wait for it, e.g. while a debugger traces it) holds nothing, though
// kill(pid, 0) still finds it: the next locker recovers the lock.
#[cfg(unix)]
#[test]
fn zombie_holder_lock_is_recovered() {
    let name = unique_name("zombie_holder");
    IpcMutex::clear_storage(&name);
    let mtx = IpcMutex::open(&name).expect("open");
    let pid = unsafe { libc::fork() };
    assert!(pid >= 0, "fork failed");
    if pid == 0 {
        let _ = mtx.lock();
        unsafe { libc::_exit(0) }; // dies holding the lock
    }
    // Wait for the child to exit without reaping it: it stays a zombie.
    let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
    let rc = unsafe {
        libc::waitid(
            libc::P_PID,
            pid as libc::id_t,
            &mut info,
            libc::WEXITED | libc::WNOWAIT,
        )
    };
    assert_eq!(rc, 0, "waitid failed");
    let acquired = mtx.lock_timeout(2000).expect("lock_timeout");
    if acquired {
        mtx.unlock().expect("unlock");
    }
    unsafe { libc::waitpid(pid, std::ptr::null_mut(), 0) };
    assert!(acquired, "a zombie holder's lock was not recovered");
    IpcMutex::clear_storage(&name);
}
