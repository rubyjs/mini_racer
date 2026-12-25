#pragma once
#include "mini_racer_engine.h"

#ifdef __cplusplus
extern "C" {
#endif

// Engine-internal declarations shared between mini_racer_engine.cc and
// mini_racer_v8.cc. All symbols below remain hidden inside the engine DSO.

// defined in mini_racer_engine.cc (forwarded through the host callback table)
MINI_RACER_ENGINE_HIDDEN extern int single_threaded;
MINI_RACER_ENGINE_HIDDEN void v8_thread_main(struct Context *c, struct State *pst);
MINI_RACER_ENGINE_HIDDEN void v8_dispatch(struct Context *c);
MINI_RACER_ENGINE_HIDDEN void v8_reply(struct Context *c, const uint8_t *p, size_t n);
MINI_RACER_ENGINE_HIDDEN void v8_roundtrip(struct Context *c, const uint8_t **p, size_t *n);
// Says that JS can't call the function from v8_attach with this id anymore. That happens
// once for each id, also if v8_attach fails. Doesn't call V8, so it can run during GC.
MINI_RACER_ENGINE_HIDDEN void v8_callback_freed(struct Context *c, int32_t id);

// defined in mini_racer_v8.cc
MINI_RACER_ENGINE_HIDDEN void v8_global_init(const char *flags, size_t len, int is_single_threaded);
MINI_RACER_ENGINE_HIDDEN struct State *v8_thread_init(struct Context *c, const uint8_t *snapshot_buf,
                                                      size_t snapshot_len, int64_t max_memory,
                                                      int options); // calls v8_thread_main
MINI_RACER_ENGINE_HIDDEN void v8_attach(struct State *pst, const uint8_t *p, size_t n);
MINI_RACER_ENGINE_HIDDEN void v8_call(struct State *pst, const uint8_t *p, size_t n);
MINI_RACER_ENGINE_HIDDEN void v8_call_await(struct State *pst, const uint8_t *p, size_t n);
MINI_RACER_ENGINE_HIDDEN void v8_eval(struct State *pst, const uint8_t *p, size_t n);
MINI_RACER_ENGINE_HIDDEN void v8_eval_await(struct State *pst, const uint8_t *p, size_t n);
MINI_RACER_ENGINE_HIDDEN void v8_heap_stats(struct State *pst);
MINI_RACER_ENGINE_HIDDEN void v8_heap_snapshot(struct State *pst);
MINI_RACER_ENGINE_HIDDEN void v8_perform_microtask_checkpoint(struct State *pst);
MINI_RACER_ENGINE_HIDDEN void v8_pump_message_loop(struct State *pst);
MINI_RACER_ENGINE_HIDDEN void v8_snapshot(struct State *pst, const uint8_t *p, size_t n);
MINI_RACER_ENGINE_HIDDEN void v8_warmup(struct State *pst, const uint8_t *p, size_t n);
// Returns 0 for a valid blob (including an empty blob), otherwise nonzero and
// writes a short reason to |err|. This performs header/section/checksum checks
// before V8's fatal snapshot deserializer sees the blob.
MINI_RACER_ENGINE_HIDDEN int v8_snapshot_validate(const uint8_t *data, size_t n, char *err, size_t errlen);
MINI_RACER_ENGINE_HIDDEN void v8_low_memory_notification(struct State *pst);
MINI_RACER_ENGINE_HIDDEN void v8_terminate_execution(struct State *pst); // called from ruby thread
MINI_RACER_ENGINE_HIDDEN void v8_terminate_interrupt(struct State *pst); // called from ruby thread
MINI_RACER_ENGINE_HIDDEN void v8_terminate_watchdog(struct State *pst); // called from watchdog thread
MINI_RACER_ENGINE_HIDDEN void v8_cancel_watchdog_termination(struct State *pst); // called from v8 thread
MINI_RACER_ENGINE_HIDDEN void v8_cancel_interrupt_termination(struct State *pst); // called from ruby thread while v8 is idle or in v8_roundtrip
MINI_RACER_ENGINE_HIDDEN void v8_single_threaded_enter(struct State *pst, struct Context *c, void (*f)(struct Context *c));
MINI_RACER_ENGINE_HIDDEN void v8_single_threaded_dispose(struct State *pst);

#ifdef __cplusplus
}
#endif
