#include "napi/native_api.h"
#include <hilog/log.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <string>
#include <unistd.h>
#include <vector>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3200
#define LOG_TAG "FlClashConcordNapi"

#ifdef HAVE_CONCORD
extern "C" {
typedef bool (*ConcordProtectFn)(void *context, int32_t fd);
typedef void (*ConcordReleaseFn)(void *context);
typedef bool (*ConcordDeliverFn)(void *context, const uint8_t *data, size_t len);

struct ConcordOhosHost {
    void *context;
    ConcordProtectFn protect;
    ConcordReleaseFn release;
};

int32_t concord_start(void);
int32_t concord_set_platform_host(const ConcordOhosHost *host);
int32_t concord_listen(const char *path, const char *token);
void concord_listen_stop(void);
uint64_t concord_adopt_fd(int32_t fd);
uint64_t concord_open_callback(ConcordDeliverFn deliver, void *context, ConcordReleaseFn release);
int32_t concord_send(uint64_t session, const uint8_t *data, size_t len);
void concord_close(uint64_t session);
}
#endif

namespace {

#ifdef HAVE_CONCORD
constexpr auto kProtectTimeout = std::chrono::milliseconds(1500);
#endif

bool ReadStringUtf8(napi_env env, napi_value value, std::string &out) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok) {
        return false;
    }
    out.resize(len);
    if (len == 0) {
        return true;
    }
    size_t written = 0;
    return napi_get_value_string_utf8(env, value, &out[0], len + 1, &written) == napi_ok;
}

napi_value MakeBool(napi_env env, bool value) {
    napi_value result = nullptr;
    napi_get_boolean(env, value, &result);
    return result;
}

napi_value MakeInt32(napi_env env, int32_t value) {
    napi_value result = nullptr;
    napi_create_int32(env, value, &result);
    return result;
}

napi_value MakeInt64AsNumber(napi_env env, uint64_t value) {
    napi_value result = nullptr;
    napi_create_double(env, static_cast<double>(value), &result);
    return result;
}

#ifdef HAVE_CONCORD

// ---------------------------------------------------------------------------
// Platform host (per-fd protect fallback with bounded wait & zero UAF)
// ---------------------------------------------------------------------------

struct ProtectWaiter {
    int32_t fd = -1;
    std::mutex mu;
    std::condition_variable cv;
    bool completed = false;
    bool allowed = false;
};

struct ProtectHolder {
    std::shared_ptr<ProtectWaiter> waiter;
    bool resolve_value = true;
};

void CompleteProtect(const std::shared_ptr<ProtectWaiter> &waiter, bool allowed) {
    if (!waiter) {
        return;
    }
    {
        std::lock_guard<std::mutex> lock(waiter->mu);
        if (waiter->completed) {
            return;
        }
        waiter->allowed = allowed;
        waiter->completed = true;
    }
    waiter->cv.notify_one();
}

void FinalizeProtectHolder(napi_env /*env*/, void *finalize_data, void * /*hint*/) {
    delete static_cast<ProtectHolder *>(finalize_data);
}

napi_value OnProtectPromiseSettled(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    void *raw = nullptr;
    napi_get_cb_info(env, info, &argc, args, nullptr, &raw);
    auto *holder = static_cast<ProtectHolder *>(raw);
    if (!holder) {
        return nullptr;
    }
    bool allowed = holder->resolve_value;
    if (allowed && argc >= 1 && args[0] != nullptr) {
        napi_valuetype type = napi_undefined;
        if (napi_typeof(env, args[0], &type) == napi_ok && type == napi_boolean) {
            napi_get_value_bool(env, args[0], &allowed);
        }
    }
    CompleteProtect(holder->waiter, allowed);
    // Release waiter immediately; ProtectHolder itself is freed by FinalizeProtectHolder
    // so the untaken branch of then(resolve, reject) never leaks.
    holder->waiter.reset();
    return nullptr;
}

void ProtectCallJs(napi_env env, napi_value js_cb, void * /*context*/, void *data) {
    auto *waiter_ptr = static_cast<std::shared_ptr<ProtectWaiter> *>(data);
    if (!waiter_ptr) {
        return;
    }
    std::shared_ptr<ProtectWaiter> waiter = std::move(*waiter_ptr);
    delete waiter_ptr;

    if (env == nullptr || js_cb == nullptr) {
        CompleteProtect(waiter, false);
        return;
    }

    napi_value global = nullptr;
    napi_get_global(env, &global);
    napi_value fd_arg = MakeInt32(env, waiter->fd);
    napi_value ret = nullptr;
    if (napi_call_function(env, global, js_cb, 1, &fd_arg, &ret) != napi_ok || ret == nullptr) {
        bool pending = false;
        if (napi_is_exception_pending(env, &pending) == napi_ok && pending) {
            napi_value ignored = nullptr;
            napi_get_and_clear_last_exception(env, &ignored);
        }
        CompleteProtect(waiter, false);
        return;
    }

    napi_valuetype ret_type = napi_undefined;
    if (napi_typeof(env, ret, &ret_type) != napi_ok) {
        CompleteProtect(waiter, false);
        return;
    }
    if (ret_type == napi_boolean) {
        bool allowed = false;
        napi_get_value_bool(env, ret, &allowed);
        CompleteProtect(waiter, allowed);
        return;
    }

    bool is_promise = false;
    if (ret_type == napi_object && napi_is_promise(env, ret, &is_promise) == napi_ok && is_promise) {
        napi_value then_fn = nullptr;
        if (napi_get_named_property(env, ret, "then", &then_fn) == napi_ok) {
            auto *resolve_holder = new ProtectHolder{waiter, true};
            auto *reject_holder = new ProtectHolder{waiter, false};
            napi_value on_resolve = nullptr;
            napi_value on_reject = nullptr;
            bool resolve_owned = false;
            bool reject_owned = false;
            if (napi_create_function(env, "onProtectResolve", NAPI_AUTO_LENGTH, OnProtectPromiseSettled, resolve_holder, &on_resolve) == napi_ok &&
                napi_add_finalizer(env, on_resolve, resolve_holder, FinalizeProtectHolder, nullptr, nullptr) == napi_ok) {
                resolve_owned = true;
            }
            if (resolve_owned &&
                napi_create_function(env, "onProtectReject", NAPI_AUTO_LENGTH, OnProtectPromiseSettled, reject_holder, &on_reject) == napi_ok &&
                napi_add_finalizer(env, on_reject, reject_holder, FinalizeProtectHolder, nullptr, nullptr) == napi_ok) {
                reject_owned = true;
            }
            if (resolve_owned && reject_owned) {
                napi_value then_args[2] = {on_resolve, on_reject};
                napi_value then_ret = nullptr;
                if (napi_call_function(env, ret, then_fn, 2, then_args, &then_ret) == napi_ok) {
                    return;
                }
            }
            if (!resolve_owned) {
                delete resolve_holder;
            }
            if (!reject_owned) {
                delete reject_holder;
            }
        }
        CompleteProtect(waiter, false);
        return;
    }

    CompleteProtect(waiter, false);
}

struct ProtectHostContext {
    std::atomic<bool> closed{false};
    napi_threadsafe_function tsfn = nullptr;
};

void ProtectHostFinalize(napi_env /*env*/, void *finalize_data, void * /*hint*/) {
    delete static_cast<ProtectHostContext *>(finalize_data);
}

bool OnConcordProtect(void *context, int32_t fd) {
    auto *ctx = static_cast<ProtectHostContext *>(context);
    if (!ctx || ctx->closed.load(std::memory_order_acquire) || ctx->tsfn == nullptr) {
        return false;
    }
    auto waiter = std::make_shared<ProtectWaiter>();
    waiter->fd = fd;
    auto *queued = new std::shared_ptr<ProtectWaiter>(waiter);
    napi_status st = napi_call_threadsafe_function(ctx->tsfn, queued, napi_tsfn_nonblocking);
    if (st != napi_ok) {
        delete queued;
        return false;
    }
    std::unique_lock<std::mutex> lock(waiter->mu);
    bool finished = waiter->cv.wait_for(lock, kProtectTimeout, [&]() { return waiter->completed; });
    if (!finished) {
        OH_LOG_WARN(LOG_APP, "protect(fd=%{public}d) timed out after 1500ms", fd);
        return false;
    }
    return waiter->allowed;
}

void OnConcordHostRelease(void *context) {
    auto *ctx = static_cast<ProtectHostContext *>(context);
    if (!ctx) {
        return;
    }
    ctx->closed.store(true, std::memory_order_release);
    if (ctx->tsfn != nullptr) {
        napi_release_threadsafe_function(ctx->tsfn, napi_tsfn_abort);
    }
}

// ---------------------------------------------------------------------------
// Local in-process JSON-RPC callback session (for VpnExtAbility control calls)
// ---------------------------------------------------------------------------

struct LocalSessionContext {
    std::atomic<bool> closed{false};
    std::atomic<int> refs{0};
    napi_threadsafe_function on_frame = nullptr;
    napi_threadsafe_function on_closed = nullptr;
};

void ReleaseSessionRef(LocalSessionContext *ctx) {
    if (ctx && ctx->refs.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        delete ctx;
    }
}

void SessionTsfnFinalize(napi_env /*env*/, void *finalize_data, void * /*hint*/) {
    ReleaseSessionRef(static_cast<LocalSessionContext *>(finalize_data));
}

void DeliverFrameJs(napi_env env, napi_value js_cb, void * /*context*/, void *data) {
    auto *bytes = static_cast<std::vector<uint8_t> *>(data);
    if (!bytes) {
        return;
    }
    std::unique_ptr<std::vector<uint8_t>> owned(bytes);
    if (env == nullptr || js_cb == nullptr) {
        return;
    }

    void *ab_data = nullptr;
    napi_value array_buffer = nullptr;
    if (napi_create_arraybuffer(env, owned->size(), &ab_data, &array_buffer) != napi_ok) {
        return;
    }
    if (!owned->empty() && ab_data != nullptr) {
        std::memcpy(ab_data, owned->data(), owned->size());
    }

    napi_value global = nullptr;
    napi_get_global(env, &global);
    napi_value ret = nullptr;
    if (napi_call_function(env, global, js_cb, 1, &array_buffer, &ret) != napi_ok) {
        bool pending = false;
        if (napi_is_exception_pending(env, &pending) == napi_ok && pending) {
            napi_value ignored = nullptr;
            napi_get_and_clear_last_exception(env, &ignored);
        }
    }
}

void DeliverClosedJs(napi_env env, napi_value js_cb, void * /*context*/, void * /*data*/) {
    if (env == nullptr || js_cb == nullptr) {
        return;
    }
    napi_value global = nullptr;
    napi_get_global(env, &global);
    napi_value ret = nullptr;
    if (napi_call_function(env, global, js_cb, 0, nullptr, &ret) != napi_ok) {
        bool pending = false;
        if (napi_is_exception_pending(env, &pending) == napi_ok && pending) {
            napi_value ignored = nullptr;
            napi_get_and_clear_last_exception(env, &ignored);
        }
    }
}

bool OnConcordDeliver(void *context, const uint8_t *data, size_t len) {
    auto *ctx = static_cast<LocalSessionContext *>(context);
    if (!ctx || ctx->closed.load(std::memory_order_acquire) || ctx->on_frame == nullptr) {
        return false;
    }
    auto *copy = new std::vector<uint8_t>();
    if (len > 0 && data != nullptr) {
        copy->assign(data, data + len);
    }
    napi_status st = napi_call_threadsafe_function(ctx->on_frame, copy, napi_tsfn_nonblocking);
    if (st != napi_ok) {
        delete copy;
        return false;
    }
    return true;
}

void OnConcordSessionRelease(void *context) {
    auto *ctx = static_cast<LocalSessionContext *>(context);
    if (!ctx) {
        return;
    }
    ctx->closed.store(true, std::memory_order_release);
    if (ctx->on_closed != nullptr) {
        napi_call_threadsafe_function(ctx->on_closed, nullptr, napi_tsfn_nonblocking);
        napi_release_threadsafe_function(ctx->on_closed, napi_tsfn_release);
    }
    if (ctx->on_frame != nullptr) {
        napi_release_threadsafe_function(ctx->on_frame, napi_tsfn_release);
    }
    ReleaseSessionRef(ctx);
}

#endif // HAVE_CONCORD

// ---------------------------------------------------------------------------
// Exported NAPI methods
// ---------------------------------------------------------------------------

napi_value StartCore(napi_env env, napi_callback_info /*info*/) {
#ifdef HAVE_CONCORD
    return MakeBool(env, concord_start() == 0);
#else
    return MakeBool(env, false);
#endif
}

napi_value StartListen(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 2) {
        return MakeInt32(env, -2);
    }
    std::string path;
    std::string token;
    if (!ReadStringUtf8(env, args[0], path) || !ReadStringUtf8(env, args[1], token)) {
        return MakeInt32(env, -2);
    }
#ifdef HAVE_CONCORD
    int32_t rc = concord_listen(path.c_str(), token.c_str());
    return MakeInt32(env, rc);
#else
    return MakeInt32(env, -1);
#endif
}

napi_value StopListen(napi_env /*env*/, napi_callback_info /*info*/) {
#ifdef HAVE_CONCORD
    concord_listen_stop();
#endif
    return nullptr;
}

napi_value SetPlatformHost(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok) {
        return MakeBool(env, false);
    }
#ifdef HAVE_CONCORD
    if (argc == 0 || args[0] == nullptr) {
        return MakeBool(env, concord_set_platform_host(nullptr) == 0);
    }
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, args[0], &type) != napi_ok) {
        return MakeBool(env, false);
    }
    if (type == napi_null || type == napi_undefined) {
        return MakeBool(env, concord_set_platform_host(nullptr) == 0);
    }
    if (type == napi_boolean) {
        bool process_protected = false;
        napi_get_value_bool(env, args[0], &process_protected);
        if (!process_protected) {
            return MakeBool(env, concord_set_platform_host(nullptr) == 0);
        }
        // Process-level VPN protection active (protectProcessNet): register host
        // with protect=nullptr so Concord treats outbound sockets as protected
        // without cross-thread JS callbacks.
        ConcordOhosHost host{nullptr, nullptr, nullptr};
        return MakeBool(env, concord_set_platform_host(&host) == 0);
    }
    if (type == napi_function) {
        auto *ctx = new ProtectHostContext();
        napi_value resource_name = nullptr;
        napi_create_string_utf8(env, "concord_protect", NAPI_AUTO_LENGTH, &resource_name);
        napi_status st = napi_create_threadsafe_function(
            env,
            args[0],
            nullptr,
            resource_name,
            0,
            1,
            ctx,
            ProtectHostFinalize,
            nullptr,
            ProtectCallJs,
            &ctx->tsfn);
        if (st != napi_ok) {
            delete ctx;
            return MakeBool(env, false);
        }
        ConcordOhosHost host{ctx, OnConcordProtect, OnConcordHostRelease};
        // Note: on error concord_set_platform_host immediately invokes release(ctx).
        return MakeBool(env, concord_set_platform_host(&host) == 0);
    }
    return MakeBool(env, false);
#else
    return MakeBool(env, false);
#endif
}

napi_value AdoptTunFd(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 1) {
        return MakeInt64AsNumber(env, 0);
    }
    int32_t fd = -1;
    if (napi_get_value_int32(env, args[0], &fd) != napi_ok || fd < 0) {
        return MakeInt64AsNumber(env, 0);
    }
#ifdef HAVE_CONCORD
    // Duplicate fd before handing ownership to Concord so HarmonyOS
    // VpnConnection.destroy() and Concord OwnedFd never double-close the same fd.
    int dup_fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (dup_fd < 0) {
        OH_LOG_ERROR(LOG_APP, "fcntl(F_DUPFD_CLOEXEC) failed for tun fd=%{public}d", fd);
        return MakeInt64AsNumber(env, 0);
    }
    uint64_t handle = concord_adopt_fd(dup_fd);
    return MakeInt64AsNumber(env, handle);
#else
    return MakeInt64AsNumber(env, 0);
#endif
}

napi_value OpenLocalSession(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 1) {
        return MakeInt64AsNumber(env, 0);
    }
    napi_valuetype cb_type = napi_undefined;
    if (napi_typeof(env, args[0], &cb_type) != napi_ok || cb_type != napi_function) {
        return MakeInt64AsNumber(env, 0);
    }
#ifdef HAVE_CONCORD
    auto *ctx = new LocalSessionContext();
    // 1 ref for Concord core + 1 ref for on_frame tsfn (+ optional 1 ref for on_closed tsfn).
    ctx->refs.store(2, std::memory_order_relaxed);

    napi_value frame_name = nullptr;
    napi_create_string_utf8(env, "concord_local_frame", NAPI_AUTO_LENGTH, &frame_name);
    if (napi_create_threadsafe_function(
            env,
            args[0],
            nullptr,
            frame_name,
            0,
            1,
            ctx,
            SessionTsfnFinalize,
            nullptr,
            DeliverFrameJs,
            &ctx->on_frame) != napi_ok) {
        delete ctx;
        return MakeInt64AsNumber(env, 0);
    }

    if (argc >= 2 && args[1] != nullptr) {
        napi_valuetype closed_type = napi_undefined;
        if (napi_typeof(env, args[1], &closed_type) == napi_ok && closed_type == napi_function) {
            ctx->refs.fetch_add(1, std::memory_order_relaxed);
            napi_value closed_name = nullptr;
            napi_create_string_utf8(env, "concord_local_closed", NAPI_AUTO_LENGTH, &closed_name);
            if (napi_create_threadsafe_function(
                    env,
                    args[1],
                    nullptr,
                    closed_name,
                    0,
                    1,
                    ctx,
                    SessionTsfnFinalize,
                    nullptr,
                    DeliverClosedJs,
                    &ctx->on_closed) != napi_ok) {
                ctx->refs.fetch_sub(1, std::memory_order_relaxed);
                napi_release_threadsafe_function(ctx->on_frame, napi_tsfn_abort);
                ReleaseSessionRef(ctx);
                return MakeInt64AsNumber(env, 0);
            }
        }
    }

    uint64_t session = concord_open_callback(OnConcordDeliver, ctx, OnConcordSessionRelease);
    // When session == 0, Concord synchronously ran OnConcordSessionRelease(ctx).
    return MakeInt64AsNumber(env, session);
#else
    return MakeInt64AsNumber(env, 0);
#endif
}

napi_value SendLocalFrame(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 2) {
        return MakeBool(env, false);
    }
    double session_double = 0;
    if (napi_get_value_double(env, args[0], &session_double) != napi_ok || session_double <= 0) {
        return MakeBool(env, false);
    }
    uint64_t session = static_cast<uint64_t>(session_double);

    const uint8_t *bytes = nullptr;
    size_t length = 0;
    bool is_ab = false;
    bool is_ta = false;
    if (napi_is_arraybuffer(env, args[1], &is_ab) == napi_ok && is_ab) {
        void *data = nullptr;
        if (napi_get_arraybuffer_info(env, args[1], &data, &length) != napi_ok) {
            return MakeBool(env, false);
        }
        bytes = static_cast<const uint8_t *>(data);
    } else if (napi_is_typedarray(env, args[1], &is_ta) == napi_ok && is_ta) {
        napi_typedarray_type ta_type;
        void *data = nullptr;
        napi_value ab = nullptr;
        size_t byte_offset = 0;
        if (napi_get_typedarray_info(env, args[1], &ta_type, &length, &data, &ab, &byte_offset) != napi_ok) {
            return MakeBool(env, false);
        }
        if (ta_type != napi_uint8_array && ta_type != napi_uint8_clamped_array && ta_type != napi_int8_array) {
            return MakeBool(env, false);
        }
        bytes = static_cast<const uint8_t *>(data);
    } else {
        return MakeBool(env, false);
    }

#ifdef HAVE_CONCORD
    return MakeBool(env, concord_send(session, bytes, length) != 0);
#else
    (void)session;
    (void)bytes;
    (void)length;
    return MakeBool(env, false);
#endif
}

napi_value CloseLocalSession(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 1) {
        return nullptr;
    }
    double session_double = 0;
    if (napi_get_value_double(env, args[0], &session_double) != napi_ok || session_double <= 0) {
        return nullptr;
    }
#ifdef HAVE_CONCORD
    concord_close(static_cast<uint64_t>(session_double));
#endif
    return nullptr;
}

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"startCore", nullptr, StartCore, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startListen", nullptr, StartListen, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopListen", nullptr, StopListen, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setPlatformHost", nullptr, SetPlatformHost, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"adoptTunFd", nullptr, AdoptTunFd, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"openLocalSession", nullptr, OpenLocalSession, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendLocalFrame", nullptr, SendLocalFrame, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"closeLocalSession", nullptr, CloseLocalSession, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module coreModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "core",
    .nm_priv = nullptr,
    .reserved = {0},
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterCoreModule(void) {
    napi_module_register(&coreModule);
}
