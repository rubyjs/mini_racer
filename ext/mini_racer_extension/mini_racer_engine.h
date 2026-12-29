#pragma once
#include <stddef.h>
#include <stdint.h>
#include "mini_racer_wire.h"

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__GNUC__) || defined(__clang__)
#  define MINI_RACER_ENGINE_EXPORT __attribute__((visibility("default")))
#  define MINI_RACER_ENGINE_HIDDEN __attribute__((visibility("hidden")))
#  define MINI_RACER_ENGINE_UNUSED __attribute__((unused))
#else
#  define MINI_RACER_ENGINE_EXPORT
#  define MINI_RACER_ENGINE_HIDDEN
#  define MINI_RACER_ENGINE_UNUSED
#endif

enum
{
    NO_ERROR         = '\0',
    INTERNAL_ERROR   = 'I',
    MEMORY_ERROR     = 'M',
    PARSE_ERROR      = 'P',
    RUNTIME_ERROR    = 'R',
    TERMINATED_ERROR = 'T',
};

// Replaces a response that has over 4 GiB, or that there is no memory for. Not the first
// byte of any other response. The engine gets it as the reply to a callback request that
// was too big.
enum { TOO_BIG = 'o' };

// In-band warning kinds sent with a leading 'w' byte from the V8 thread to Ruby.
enum Warning
{
    WARN_BAD_REQUEST = 0,
    WARN_RECURSION   = 1,
    WARN_MESSAGE     = 2,
};

MINI_RACER_ENGINE_UNUSED
static const uint16_t js_function_marker[] = {
    0xBFF,'J','a','v','a','S','c','r','i','p','t','F','u','n','c','t','i','o','n'
};

// defined in mini_racer_extension.c, opaque to the engine
struct Context;

// defined in mini_racer_v8.cc, opaque to mini_racer_extension.c
struct State;

#define MINI_RACER_ENGINE_ABI_MAGIC      0x4D525638u /* "MRV8" */
// The table layout and the serialized message format must both match.
#define MINI_RACER_ENGINE_ABI_VERSION    ((5u << 16) | MINI_RACER_WIRE_FORMAT_VERSION)
#define MINI_RACER_ENGINE_GET_API_SYMBOL "mini_racer_v8_get_api"

typedef enum MiniRacerEngineStatus
{
    MINI_RACER_ENGINE_OK                   = 0,
    MINI_RACER_ENGINE_ERR_INVALID_ARG      = 1,
    MINI_RACER_ENGINE_ERR_ABI_MISMATCH     = 2,
    MINI_RACER_ENGINE_ERR_SIZE_MISMATCH    = 3,
    MINI_RACER_ENGINE_ERR_MISSING_CALLBACK = 4,
    MINI_RACER_ENGINE_ERR_ALREADY_BOUND    = 5,
} MiniRacerEngineStatus;

typedef struct MiniRacerHostApi
{
    uint32_t magic;
    uint32_t abi_version;
    size_t struct_size;
    void (*v8_thread_main)(struct Context *c, struct State *pst);
    void (*v8_dispatch)(struct Context *c);
    void (*v8_reply)(struct Context *c, const uint8_t *p, size_t n);
    void (*v8_roundtrip)(struct Context *c, const uint8_t **p, size_t *n);
    void (*v8_callback_freed)(struct Context *c, int32_t id);
} MiniRacerHostApi;

// Per-context options passed to v8_thread_init.
enum
{
    MINI_RACER_VERBOSE_EXCEPTIONS = 1,
    MINI_RACER_RAISE_ON_UNHANDLED_REJECTION = 2,
    MINI_RACER_CAPTURE_ERROR_VALUES = 4,
};

typedef struct MiniRacerEngineApi
{
    uint32_t magic;
    uint32_t abi_version;
    size_t struct_size;
    const char *build_id;
    const char *v8_version;
    void (*v8_global_init)(const char *flags, size_t len, int is_single_threaded);
    struct State *(*v8_thread_init)(struct Context *c, const uint8_t *snapshot_buf,
                                    size_t snapshot_len, int64_t max_memory,
                                    int options);
    void (*v8_attach)(struct State *pst, const uint8_t *p, size_t n);
    void (*v8_call)(struct State *pst, const uint8_t *p, size_t n);
    void (*v8_call_await)(struct State *pst, const uint8_t *p, size_t n);
    void (*v8_eval)(struct State *pst, const uint8_t *p, size_t n);
    void (*v8_eval_await)(struct State *pst, const uint8_t *p, size_t n);
    void (*v8_heap_stats)(struct State *pst);
    void (*v8_heap_snapshot)(struct State *pst);
    void (*v8_perform_microtask_checkpoint)(struct State *pst);
    void (*v8_pump_message_loop)(struct State *pst);
    void (*v8_snapshot)(struct State *pst, const uint8_t *p, size_t n);
    void (*v8_warmup)(struct State *pst, const uint8_t *p, size_t n);
    int (*v8_snapshot_validate)(const uint8_t *data, size_t n, char *err, size_t errlen);
    void (*v8_low_memory_notification)(struct State *pst);
    void (*v8_terminate_execution)(struct State *pst);
    void (*v8_terminate_interrupt)(struct State *pst);
    void (*v8_terminate_watchdog)(struct State *pst);
    void (*v8_cancel_watchdog_termination)(struct State *pst);
    void (*v8_cancel_interrupt_termination)(struct State *pst);
    void (*v8_single_threaded_enter)(struct State *pst, struct Context *c,
                                     void (*f)(struct Context *c));
    void (*v8_single_threaded_dispose)(struct State *pst);
} MiniRacerEngineApi;

typedef int (*mini_racer_v8_get_api_fn)(uint32_t abi_version,
                                        const MiniRacerHostApi *host_api,
                                        MiniRacerEngineApi *engine_api);

#ifdef MINI_RACER_ENGINE_IMPLEMENTATION
MINI_RACER_ENGINE_EXPORT
int mini_racer_v8_get_api(uint32_t abi_version,
                          const MiniRacerHostApi *host_api,
                          MiniRacerEngineApi *engine_api);
#endif

#ifdef __cplusplus
}
#endif
