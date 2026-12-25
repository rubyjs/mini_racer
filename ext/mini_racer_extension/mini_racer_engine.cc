#define MINI_RACER_ENGINE_IMPLEMENTATION
#include "mini_racer_engine.h"
#include "mini_racer_v8.h"
#include "v8.h"

#include <pthread.h>
#include <cstring>

#ifndef MINI_RACER_ENGINE_ID
#error "MINI_RACER_ENGINE_ID must be defined when compiling mini_racer_engine.cc"
#endif

static_assert(sizeof(MINI_RACER_ENGINE_ID) > 1,
              "MINI_RACER_ENGINE_ID must be a non-empty string literal");

namespace {

pthread_mutex_t g_host_api_mtx = PTHREAD_MUTEX_INITIALIZER;
// Bound once, before any engine entry point is returned to the adapter.
// The table is immutable thereafter, including across worker threads and fork.
MiniRacerHostApi g_host_api{};

[[maybe_unused]] constexpr mini_racer_v8_get_api_fn kCheckGetApiSignature =
    &mini_racer_v8_get_api;

} // namespace

extern "C" {

// Engine-owned thread mode flag; set once by v8_global_init().
MINI_RACER_ENGINE_HIDDEN int single_threaded = 0;

MINI_RACER_ENGINE_HIDDEN void v8_thread_main(struct Context *c, struct State *pst)
{
    g_host_api.v8_thread_main(c, pst);
}

MINI_RACER_ENGINE_HIDDEN void v8_dispatch(struct Context *c)
{
    g_host_api.v8_dispatch(c);
}

MINI_RACER_ENGINE_HIDDEN void v8_reply(struct Context *c, const uint8_t *p, size_t n)
{
    g_host_api.v8_reply(c, p, n);
}

MINI_RACER_ENGINE_HIDDEN void v8_roundtrip(struct Context *c, const uint8_t **p, size_t *n)
{
    g_host_api.v8_roundtrip(c, p, n);
}

MINI_RACER_ENGINE_HIDDEN void v8_callback_freed(struct Context *c, int32_t id)
{
    g_host_api.v8_callback_freed(c, id);
}

MINI_RACER_ENGINE_EXPORT int mini_racer_v8_get_api(uint32_t abi_version,
                                                   const MiniRacerHostApi *host_api,
                                                   MiniRacerEngineApi *engine_api)
{
    if (abi_version != MINI_RACER_ENGINE_ABI_VERSION)
        return MINI_RACER_ENGINE_ERR_ABI_MISMATCH;
    if (!host_api || !engine_api)
        return MINI_RACER_ENGINE_ERR_INVALID_ARG;
    if (host_api->magic != MINI_RACER_ENGINE_ABI_MAGIC ||
        host_api->abi_version != MINI_RACER_ENGINE_ABI_VERSION)
        return MINI_RACER_ENGINE_ERR_ABI_MISMATCH;
    if (host_api->struct_size != sizeof(MiniRacerHostApi))
        return MINI_RACER_ENGINE_ERR_SIZE_MISMATCH;
    if (engine_api->magic != MINI_RACER_ENGINE_ABI_MAGIC ||
        engine_api->abi_version != MINI_RACER_ENGINE_ABI_VERSION)
        return MINI_RACER_ENGINE_ERR_ABI_MISMATCH;
    if (engine_api->struct_size != sizeof(MiniRacerEngineApi))
        return MINI_RACER_ENGINE_ERR_SIZE_MISMATCH;
    if (!host_api->v8_thread_main || !host_api->v8_dispatch ||
        !host_api->v8_reply || !host_api->v8_roundtrip ||
        !host_api->v8_callback_freed)
        return MINI_RACER_ENGINE_ERR_MISSING_CALLBACK;

    const char *v8_version = v8::V8::GetVersion();
    if (!v8_version || !*v8_version)
        return MINI_RACER_ENGINE_ERR_INVALID_ARG;

    pthread_mutex_lock(&g_host_api_mtx);
    if (g_host_api.v8_thread_main) {
        if (g_host_api.v8_thread_main != host_api->v8_thread_main ||
            g_host_api.v8_dispatch != host_api->v8_dispatch ||
            g_host_api.v8_reply != host_api->v8_reply ||
            g_host_api.v8_roundtrip != host_api->v8_roundtrip ||
            g_host_api.v8_callback_freed != host_api->v8_callback_freed) {
            pthread_mutex_unlock(&g_host_api_mtx);
            return MINI_RACER_ENGINE_ERR_ALREADY_BOUND;
        }
    } else {
        g_host_api = *host_api;
    }
    pthread_mutex_unlock(&g_host_api_mtx);

    std::memset(engine_api, 0, sizeof(*engine_api));
    engine_api->magic = MINI_RACER_ENGINE_ABI_MAGIC;
    engine_api->abi_version = MINI_RACER_ENGINE_ABI_VERSION;
    engine_api->struct_size = sizeof(*engine_api);
    engine_api->build_id = MINI_RACER_ENGINE_ID;
    engine_api->v8_version = v8_version;
    engine_api->v8_global_init = v8_global_init;
    engine_api->v8_thread_init = v8_thread_init;
    engine_api->v8_attach = v8_attach;
    engine_api->v8_call = v8_call;
    engine_api->v8_call_await = v8_call_await;
    engine_api->v8_eval = v8_eval;
    engine_api->v8_eval_await = v8_eval_await;
    engine_api->v8_heap_stats = v8_heap_stats;
    engine_api->v8_heap_snapshot = v8_heap_snapshot;
    engine_api->v8_perform_microtask_checkpoint = v8_perform_microtask_checkpoint;
    engine_api->v8_pump_message_loop = v8_pump_message_loop;
    engine_api->v8_snapshot = v8_snapshot;
    engine_api->v8_warmup = v8_warmup;
    engine_api->v8_snapshot_validate = v8_snapshot_validate;
    engine_api->v8_low_memory_notification = v8_low_memory_notification;
    engine_api->v8_terminate_execution = v8_terminate_execution;
    engine_api->v8_terminate_interrupt = v8_terminate_interrupt;
    engine_api->v8_terminate_watchdog = v8_terminate_watchdog;
    engine_api->v8_cancel_watchdog_termination = v8_cancel_watchdog_termination;
    engine_api->v8_cancel_interrupt_termination = v8_cancel_interrupt_termination;
    engine_api->v8_single_threaded_enter = v8_single_threaded_enter;
    engine_api->v8_single_threaded_dispose = v8_single_threaded_dispose;

    return MINI_RACER_ENGINE_OK;
}

} // extern "C"
