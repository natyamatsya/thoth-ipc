#pragma once

#include <type_traits>
#include <new>
#include <utility>  // [[since C++14]]: std::exchange
#include <algorithm>
#include <atomic>
#include <tuple>
#include <thread>
#include <chrono>
#include <string>
#include <cassert>  // assert

#include "thoth-ipc/def.h"
#include "thoth-ipc/shm.h"
#include "thoth-ipc/rw_lock.h"

#include "thoth-ipc/imp/log.h"
#include "thoth-ipc/platform/detail.h"
#include "thoth-ipc/circ/elem_def.h"
#include "thoth-ipc/mem/resource.h"
#include "thoth-ipc/liveness.h"

namespace thoth {
namespace detail {

class queue_conn {
protected:
    circ::cc_t connected_ = 0;
    shm::handle elems_h_;

    template <typename Elems>
    Elems* open(char const * name) {
        THOTH_IPC_LOG();
        if (!is_valid_string(name)) {
            log.error("fail open waiter: name is empty!");
            return nullptr;
        }
        if (!elems_h_.acquire(name, sizeof(Elems))) {
            return nullptr;
        }
        auto elems = static_cast<Elems*>(elems_h_.get());
        if (elems == nullptr) {
            log.error("fail acquire elems: ", name);
            return nullptr;
        }
        elems->init();
        return elems;
    }

    void close() {
        elems_h_.release();
    }

public:
    queue_conn() = default;
    queue_conn(const queue_conn&) = delete;
    queue_conn& operator=(const queue_conn&) = delete;

    void clear() noexcept {
        elems_h_.clear();
    }

    static void clear_storage(char const *name) noexcept {
        shm::handle::clear_storage(name);
    }

    template <typename Elems>
    bool connected(Elems* elems) const noexcept {
        return elems->connected(connected_);
    }

    circ::cc_t connected_id() const noexcept {
        return connected_;
    }

    // `started(since, id)` runs right after the id is claimed, with the cursor
    // read just before claiming it (see receiver_cursor()).
    template <typename Elems, typename F>
    auto connect(Elems* elems, F&& started) noexcept
                         /*needs 'optional' here*/
     -> std::tuple<bool, bool, decltype(std::declval<Elems>().cursor())> {
        if (elems == nullptr) return {};
        // if it's already connected, just return
        if (connected(elems)) return {connected(elems), false, 0};
        // Read the cursor before claiming an id: whatever a writer pushes after
        // seeing the id is addressed to this receiver, and receiver_cursor()
        // starts it at the first such element.
        auto since = elems->cursor();
        connected_ = elems->connect_receiver();
        if (connected_ != 0) {
            std::forward<F>(started)(since, connected_);
            elems->release_stale(since, connected_);
        }
        return {connected(elems), true, elems->receiver_cursor(since, connected_)};
    }

    template <typename Elems>
    bool disconnect(Elems* elems) noexcept {
        if (elems == nullptr) return false;
        // if it's already disconnected, just return false
        if (!connected(elems)) return false;
        elems->disconnect_receiver(std::exchange(connected_, 0));
        return true;
    }
};

template <typename Elems>
class queue_base : public queue_conn {
    using base_t = queue_conn;

public:
    using elems_t  = Elems;
    using policy_t = typename elems_t::policy_t;

protected:
    elems_t * elems_ = nullptr;
    decltype(std::declval<elems_t>().cursor()) cursor_ = 0;
    bool sender_flag_ = false;
    thoth::detail::conn_liveness *liveness_ = nullptr; // dead-connection reaper (broadcast only)

public:
    using base_t::base_t;

    queue_base() = default;

    explicit queue_base(char const * name)
        : queue_base{} {
        elems_ = queue_conn::template open<elems_t>(name);
    }

    explicit queue_base(elems_t * elems) noexcept
        : queue_base{} {
        assert(elems != nullptr);
        elems_ = elems;
    }

    /* not virtual */ ~queue_base() {
        base_t::close();
    }

    bool open(char const * name) noexcept {
        base_t::close();
        elems_ = queue_conn::template open<elems_t>(name);
        return elems_ != nullptr;
    }

    void clear() noexcept {
        base_t::clear();
        elems_ = nullptr;
    }

    elems_t       * elems()       noexcept { return elems_; }
    elems_t const * elems() const noexcept { return elems_; }

    // Dead-connection reaper hook (RFC: context/dead-connection-reaper-rfc.md).
    // conn_info_head hands us the per-slot owner table so force_push can reap dead
    // readers instead of blanket-disconnecting live-but-slow ones. Null (and thus
    // inert) unless set for a broadcast channel.
    void set_liveness(thoth::detail::conn_liveness *lv) noexcept { liveness_ = lv; }

    // Reap the DEAD receivers among `candidates` (a subset of the current
    // connections), clearing their cc_ bits. Returns the new connections mask.
    // The notify FIFO of a reaped slot self-heals on the sender side; the connect
    // path does the explicit FIFO cleanup.
    circ::cc_t reap_dead(circ::cc_t candidates) noexcept {
        if (elems_ == nullptr) return 0;
        if (liveness_ != nullptr) {
            thoth::detail::reap_dead_receivers(
                liveness_, candidates,
                [this](circ::cc_t bit) { elems_->disconnect_receiver(bit); },
                [](circ::cc_t) {});
        }
        return elems_->connections(std::memory_order_relaxed);
    }

    bool ready_sending() noexcept {
        if (elems_ == nullptr) return false;
        return sender_flag_ || (sender_flag_ = elems_->connect_sender());
    }

    void shut_sending() noexcept {
        if (elems_ == nullptr) return;
        if (!sender_flag_) return;
        elems_->disconnect_sender();
    }

    bool connected() const noexcept {
        if (elems_ == nullptr) return false;
        return base_t::connected(elems_);
    }

    // Of the receivers `bits` that marked the element at `pos` as unread, those
    // that really still have to read it (a mark from before its receiver started
    // was left by a previous owner of the id).
    circ::cc_t live_marks(circ::cc_t bits, circ::u2_t pos) const noexcept {
        return thoth::detail::liveness_live_marks(liveness_, bits, pos);
    }

    bool connect() noexcept {
        auto tp = base_t::connect(elems_, [this](circ::u2_t since, circ::cc_t id) {
            thoth::detail::liveness_set_since(liveness_, id, since);
        });
        if (std::get<0>(tp) && std::get<1>(tp)) {
            cursor_ = std::get<2>(tp);
            return true;
        }
        return std::get<0>(tp);
    }

    bool disconnect() noexcept {
        return base_t::disconnect(elems_);
    }

    std::size_t conn_count() const noexcept {
        return (elems_ == nullptr) ? static_cast<std::size_t>(invalid_value) : elems_->conn_count();
    }

    bool valid() const noexcept {
        return elems_ != nullptr;
    }

    bool empty() const noexcept {
        return !valid() || (cursor_ == elems_->cursor());
    }

    template <typename T, typename F, typename... P>
    bool push(F&& prep, P&&... params) {
        if (elems_ == nullptr) return false;
        return elems_->push(this, [&](void* p) {
            if (prep(p)) ::new (p) T(std::forward<P>(params)...);
        });
    }

    template <typename T, typename F, typename... P>
    bool force_push(F&& prep, P&&... params) {
        if (elems_ == nullptr) return false;
        return elems_->force_push(this, [&](void* p) {
            if (prep(p)) ::new (p) T(std::forward<P>(params)...);
        });
    }

    template <typename T, typename F>
    bool pop(T& item, F&& out) {
        if (elems_ == nullptr) {
            return false;
        }
        return elems_->pop(this, &(this->cursor_), [&item](void* p) {
            ::new (&item) T(std::move(*static_cast<T*>(p)));
        }, std::forward<F>(out));
    }
};

} // namespace detail

template <typename T, typename Policy>
class queue final : public detail::queue_base<typename Policy::template elems_t<sizeof(T), alignof(T)>> {
    using base_t = detail::queue_base<typename Policy::template elems_t<sizeof(T), alignof(T)>>;

public:
    using value_t = T;

    using base_t::base_t;

    template <typename... P>
    bool push(P&&... params) {
        return base_t::template push<T>(std::forward<P>(params)...);
    }

    template <typename... P>
    bool force_push(P&&... params) {
        return base_t::template force_push<T>(std::forward<P>(params)...);
    }

    bool pop(T& item) {
        return base_t::pop(item, [](bool) {});
    }

    template <typename F>
    bool pop(T& item, F&& out) {
        return base_t::pop(item, std::forward<F>(out));
    }
};

} // namespace thoth
