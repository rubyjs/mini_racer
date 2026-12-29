#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <pthread.h>
#include <unistd.h>
#include <errno.h>
#include <time.h>
#include <math.h>

#include "ruby.h"
#include "ruby/encoding.h"
#include "ruby/version.h"
#include "ruby/thread.h"
#include "serde.c"
#include "mini_racer_engine.h"

// for debugging
#define RB_PUTS(v)                                          \
    do {                                                    \
        fflush(stdout);                                     \
        rb_funcall(rb_mKernel, rb_intern("puts"), 1, v);    \
    } while (0)

#if RUBY_API_VERSION_CODE < 3*10000+4*100 // 3.4.0
static inline void rb_thread_lock_native_thread(void)
{
    // Without rb_thread_lock_native_thread, V8 in single-threaded mode is
    // prone to crash with debug checks like this...
    //
    // # Fatal error in ../deps/v8/src/base/platform/platform-posix.cc, line 1350
    // # Debug check failed: MainThreadIsCurrentThread().
    //
    // ...because the Ruby runtime clobbers thread-local variables when it
    // context-switches threads. You have been warned.
}
#endif

#define countof(x)  (sizeof(x) / sizeof(*(x)))
#define endof(x)    ((x) + countof(x))
#define BIGINT_STACK_WORDS 64
#define BIGINT_MAX_BYTES (16 * 1024 * 1024)
#define SERIALIZE_MAX_DEPTH 512
#define MAP_KEY_BUDGET_INIT 10000000u
#define MAP_KEY_MAX_DEPTH 200

// mostly RO: assigned once by platform_set_flag1 while holding |flags_mtx|,
// from then on read-only and accessible without holding locks
static int single_threaded;
static size_t v8_stack_size_kib; // protected by |flags_mtx|

// process that initialized V8's default platform, or 0; protected by the GVL
static pid_t default_platform_pid;

// work around missing pthread_barrier_t on macOS
typedef struct Barrier
{
    pthread_mutex_t mtx;
    pthread_cond_t cv;
    int count, in, out;
} Barrier;

static inline int barrier_init(Barrier *b, int count)
{
    int r;

    if ((r = pthread_mutex_init(&b->mtx, NULL)))
        return r;
    if ((r = pthread_cond_init(&b->cv, NULL))) {
        pthread_mutex_destroy(&b->mtx);
        return r;
    }
    b->count = count;
    b->out = 0;
    b->in = 0;
    return 0;
}

static inline void barrier_destroy(Barrier *b)
{
    pthread_mutex_destroy(&b->mtx);
    pthread_cond_destroy(&b->cv);
}

static inline int barrier_wait(Barrier *b)
{
    int last;

    pthread_mutex_lock(&b->mtx);
    while (b->out)
        pthread_cond_wait(&b->cv, &b->mtx);
    if (++b->in == b->count) {
        b->in = 0;
        b->out = b->count;
        pthread_cond_broadcast(&b->cv);
    } else {
        do
            pthread_cond_wait(&b->cv, &b->mtx);
        while (b->in);
    }
    last = (--b->out == 0);
    if (last)
        pthread_cond_broadcast(&b->cv);
    pthread_mutex_unlock(&b->mtx);
    return last;
}

// Where one side of a context waits for the other one. V8 always runs on its own
// thread, so each call wakes that thread, and then the ruby thread again.
//
// Waking a thread that sleeps takes longer than many scripts run. So a thread first
// watches |count| for a few microseconds, unless that didn't help the last times.
typedef struct Wakeup
{
    pthread_cond_t cv;
    atomic_uint count; // goes up with each wakeup
    // protected by |Context.mtx|
    unsigned misses;   // times in a row that watching didn't help
    unsigned skip;     // don't watch the next |skip| times
} Wakeup;

typedef struct Context
{
    // Stack of active calls, innermost first; protected by |mtx|. It keeps other
    // ruby threads out but allows reentrancy from the same ruby thread (think
    // ruby->js->ruby->js calls); see context_owner.
    struct Operation *calls;
    int in_callback;     // innermost call waits for a ruby callback, protected by |mtx|
    int ending;          // a thread is ending the innermost call, protected by |mtx|
    bool stopped;        // Context#stop was called during the current call stack, protected by |mtx|
    int dispatch_depth; // dispatch thread only
    bool warning_active; // dispatch thread only
    int initialized;
    int initializing; // protected by the GVL; guards against reentrant initialize
    // protected by |mtx|; RW for ruby threads, RO for v8 thread;
    // atomic because ruby threads also read it without holding |mtx|
    // 1=shut down v8, 2=the ruby object is gone too; outside of single-threaded
    // mode, whoever is last frees the memory: the v8 thread or context_free
    atomic_int quit;
    int v8_thread_exited; // protected by |mtx|; it doesn't use the context anymore
    int options;
    int64_t idle_gc, max_memory, timeout;
    // the thread that runs v8 frees it when it exits, so in ruby threads hold
    // |mtx| and check for NULL
    struct State *pst;
    // Array of js -> ruby callbacks. Their index is the id that v8 knows them by. An
    // unused element has the index of the next one instead, starting at |free_proc|,
    // or -1 if there are no more. Protected by the GVL.
    VALUE procs;
    long free_proc;
    Buf freed_ids;     // of callbacks that v8 garbage collected; protected by |mtx|
    atomic_int has_freed_ids;
    Buf req, res;      // ruby->v8 request/response, mediated by |mtx| and the wakeups
    Buf v8_req;        // stable v8-side copy of a request returned by v8_roundtrip
    int res_ready;     // protected by |mtx|; response may be filled before ready
    Buf snapshot;      // v8 reads it for as long as |pst| exists
    atomic_size_t snapshot_size; // same as |snapshot.len|, for context_size
    // These are protected by the GVL.
    int pins;          // while a ruby thread uses it without a reference to the ruby object
    int free_when_unpinned;
    struct Context *next_abandoned; // in |gate.abandoned|
    pid_t abandoned_pid;            // the process where it's in there, or 0
    struct Operation *pending_attaches; // unsent attach operations referencing this context
    pthread_t single_threaded_thr;
    pid_t single_threaded_pid; // to detect forks; protected by the GVL
    int single_threaded_thr_started; // protected by |mtx|
    pthread_mutex_t mtx;
    Wakeup to_v8;            // |req| or |quit| changed
    Wakeup to_ruby;          // |res_ready| or |quit| changed, or ruby interrupts the call
    pthread_cond_t calls_cv; // for ruby threads that wait until |calls| has no owner
    struct {
        // protected by |mtx|, but only the dispatch thread changes |active|
        bool active;             // JS has to end before |deadline|
        bool expired;            // it didn't
        struct timespec deadline;
    } wd; // watchdog; see context_enforce_timeout
    Barrier early_init, late_init;
} Context;

typedef struct Snapshot {
    VALUE blob;
} Snapshot;

static void context_destroy(Context *c);
static void context_abandon(Context *c);
static void context_free(void *arg);
static void context_mark(void *arg);
static size_t context_size(const void *arg);

static const rb_data_type_t context_type = {
    .wrap_struct_name   =  "mini_racer/context",
    .function           = {
        .dfree = context_free,
        .dmark = context_mark,
        .dsize = context_size,
    },
};

static void snapshot_free(void *arg);
static void snapshot_mark(void *arg);
static size_t snapshot_size(const void *arg);

static const rb_data_type_t snapshot_type = {
    .wrap_struct_name   =  "mini_racer/snapshot",
    .function           = {
        .dfree = snapshot_free,
        .dmark = snapshot_mark,
        .dsize = snapshot_size,
    },
};

static VALUE mini_racer_error;
static VALUE platform_init_error;
static VALUE context_disposed_error;
static VALUE pause_timeout_error;
static VALUE fork_error;
static VALUE parse_error;
static VALUE memory_error;
static VALUE script_error;
static VALUE runtime_error;
static VALUE internal_error;
static VALUE snapshot_error;
static VALUE terminated_error;
static VALUE context_class;
static VALUE snapshot_class;
static VALUE date_class;
static VALUE date_time_class;
static VALUE binary_class;
static VALUE js_function_class;

static rb_encoding *latin1_encoding;  // see load_encodings
static rb_encoding *utf16le_encoding; // see load_encodings
static int utf8_enc_idx;
static int usascii_enc_idx;
static ID id_compare_by_identity_p;

static pthread_mutex_t flags_mtx = PTHREAD_MUTEX_INITIALIZER;
static Buf flags; // protected by |flags_mtx|

static pthread_mutex_t engine_mtx = PTHREAD_MUTEX_INITIALIZER;
static atomic_int engine_loaded;
static void *engine_handle; // kept alive for process lifetime
static MiniRacerEngineApi engine_api;

static void ensure_engine_loaded(void)
{
    if (!atomic_load_explicit(&engine_loaded, memory_order_acquire))
        rb_raise(mini_racer_error, "MiniRacer V8 engine is not loaded");
}

// MiniRacer.pause keeps other threads out of V8, so that it's safe to fork.
//
// This needs no locks because the GVL protects it. Fork happens with the GVL held,
// and Context.new holds the GVL while initializing V8 so plain fork() cannot run
// mid-initialization, while still entering the gate so it waits during MiniRacer.pause.
// Other operations release the GVL, but start and end with it.
//
// Operations and pauses can't be on the C stack, because a suspended fiber can be
// garbage collected, and that doesn't run ensure blocks. So each one belongs to a
// ruby object that only the C stack refers to; see operation_free and pause_free.
//
// The ensure blocks of a suspended fiber also don't run if its thread ends, and then
// something can still refer to it; see gate_check_threads.
typedef struct Operation
{
    VALUE thread;
    pid_t pid;               // the process that started it
    struct Operation *next;  // in |gate.operations|
    Buf req;                 // request payload until V8 takes ownership
    // For an attach call whose callback id isn't owned by V8 yet; protected by GVL.
    struct Context *attach_context;
    struct Operation *next_attach; // in |attach_context->pending_attaches|
    pid_t attach_pid;
    int32_t attach_id;
    atomic_int attach_sent;  // set once V8 will see the attach request
    // These are for calls. They're protected by |context->mtx|.
    struct Context *_Atomic context; // NULL if it's not in |context->calls|
    struct Operation *outer; // next one in |context->calls|
    int v8_pending;          // request sent to V8 and final reply not yet received
    int abandoned;           // can't continue, because its fiber or thread is gone
    int collected;           // its ruby object is gone, so whoever ends the call frees it
} Operation;

typedef struct Pause
{
    VALUE thread;
    pid_t pid;          // the process where it's in |gate.pause|, or 0
    struct Pause *next; // in |gate.pause|
    double deadline;
} Pause;

static struct
{
    pid_t pid;
    Operation *operations;
    // Contexts where V8 can still be in a call that can't continue. Those calls don't have
    // to be in |operations| anymore.
    Context *abandoned;
    Pause *pause;     // nested ones of a single thread, NULL if none
    int held;         // 0 while |pause| still waits for operations to end
    unsigned changes; // goes up with each new operation or pause
} gate;

static void gate_wait(void)
{
    // Also runs signal handlers, and raises Timeout, Thread#raise and Thread#kill.
    rb_thread_wait_for((struct timeval){0, 1000}); // 1 ms
}

// A forked child doesn't have the threads that were using the gate.
static void gate_after_fork(void)
{
    if (gate.pid == getpid())
        return;
    memset(&gate, 0, sizeof(gate));
    gate.pid = getpid();
}

static int gate_inside_operation(VALUE thread)
{
    Operation *op;

    for (op = gate.operations; op; op = op->next)
        if (op->thread == thread)
            return 1;
    return 0;
}

// |ends_others| is for an operation that makes others end. A pause that still
// waits for those lets it through.
static int gate_is_closed(VALUE thread, int ends_others)
{
    gate_after_fork();
    if (!gate.pause || gate.pause->thread == thread)
        return 0;
    if (ends_others && !gate.held)
        return 0;
    // the pause waits for an operation that called back into ruby, so let it finish
    return !gate_inside_operation(thread);
}

static void gate_add_abandoned(Context *c)
{
    if (c->abandoned_pid == gate.pid)
        return;
    c->abandoned_pid = gate.pid;
    c->next_abandoned = gate.abandoned;
    gate.abandoned = c;
}

// Does nothing if |c| isn't in |gate.abandoned|, or was only there before a fork.
static void gate_remove_abandoned(Context *c)
{
    Context **p;

    gate_after_fork();
    if (c->abandoned_pid != gate.pid)
        return;
    c->abandoned_pid = 0;
    for (p = &gate.abandoned; *p; p = &(*p)->next_abandoned) {
        if (*p == c) {
            *p = c->next_abandoned;
            break;
        }
    }
}

// Does nothing if gate_enter didn't add |op|, or did that before a fork.
static void gate_leave(Operation *op)
{
    Operation **p;

    gate_after_fork();
    for (p = &gate.operations; *p; p = &(*p)->next) {
        if (*p == op) {
            *p = op->next;
            break;
        }
    }
}

// Does nothing if |pause| isn't in |gate.pause|, or was only there before a fork.
static void gate_unpause(Pause *pause)
{
    Pause **p;

    gate_after_fork();
    if (pause->pid != gate.pid)
        return;
    pause->pid = 0;
    for (p = &gate.pause; *p; p = &(*p)->next) {
        if (*p == pause) {
            *p = pause->next;
            break;
        }
    }
    if (!gate.pause)
        gate.held = 0;
}

static int is_listed(VALUE threads, VALUE thread)
{
    long i;

    for (i = 0; i < RARRAY_LEN(threads); i++)
        if (RARRAY_AREF(threads, i) == thread)
            return 1;
    return 0;
}

static void context_wake_waiter(Context *c);

// Only the thread that started a fiber can resume it. So when that thread has ended,
// what its fibers were doing can't continue, even if something still refers to them.
// Called with GVL held. Can raise exceptions and switch threads.
static void gate_check_threads(void)
{
    Operation *op, **p;
    unsigned changes;
    VALUE threads;
    Context *c;
    pid_t pid;

    gate_after_fork();
    pid = gate.pid;
    changes = gate.changes;
    // Don't call Thread#alive? on |op->thread|. If nothing refers to the fiber either,
    // the GC can free the thread some time before it calls operation_free.
    threads = rb_funcall(rb_cThread, rb_intern("list"), 0);
    gate_after_fork();
    if (!RB_TYPE_P(threads, T_ARRAY) || pid != gate.pid || changes != gate.changes)
        return; // can be from a new thread that isn't listed; the caller retries

    // There are no calls into ruby from here on.
    while (gate.pause && !is_listed(threads, gate.pause->thread))
        gate_unpause(gate.pause);
    for (p = &gate.operations; (op = *p); ) {
        if (is_listed(threads, op->thread)) {
            p = &op->next;
            continue;
        }
        if ((c = atomic_load(&op->context))) {
            pthread_mutex_lock(&c->mtx);
            if (atomic_load(&op->context) == c) {
                op->abandoned = 1;
                context_wake_waiter(c);
                // V8 still waits for the callback's result, so it's not safe to fork.
                gate_add_abandoned(c);
            }
            pthread_mutex_unlock(&c->mtx);
        }
        *p = op->next;
    }
    RB_GC_GUARD(threads);
}

// Can raise exceptions, but only before it added |op|.
static void gate_enter(Operation *op, int ends_others)
{
    op->thread = rb_thread_current();
    while (gate_is_closed(op->thread, ends_others)) {
        gate_check_threads();
        if (!gate_is_closed(op->thread, ends_others))
            break;
        gate_wait();
    }
    op->pid = gate.pid;
    op->next = gate.operations;
    gate.operations = op;
    gate.changes++;
}

static int default_platform_inherited(void);
static void host_v8_callback_freed(Context *c, int32_t id);

static void operation_track_attach(Operation *op, Context *c, int32_t id)
{
    gate_after_fork();
    op->attach_context = c;
    op->attach_pid = gate.pid;
    op->attach_id = id;
    atomic_init(&op->attach_sent, 0);
    op->next_attach = c->pending_attaches;
    c->pending_attaches = op;
}

static void operation_unlink_attach(Operation *op)
{
    Operation **p;
    Context *c = op->attach_context;

    if (!c)
        return;
    for (p = &c->pending_attaches; *p; p = &(*p)->next_attach) {
        if (*p == op) {
            *p = op->next_attach;
            break;
        }
    }
    op->attach_context = NULL;
    op->next_attach = NULL;
}

static void operation_mark(void *arg)
{
    Operation *op = arg;

    if (op->thread)
        rb_gc_mark(op->thread);
}

static void operation_free(void *arg)
{
    Operation *op = arg;
    Context *c;

    if (!op)
        return;
    gate_leave(op);
    if (op->attach_context) {
        Context *ac = op->attach_context;
        operation_unlink_attach(op);
        if (!atomic_load(&op->attach_sent) && op->attach_pid == gate.pid &&
            !default_platform_inherited() &&
            (!single_threaded || ac->single_threaded_pid == gate.pid))
            host_v8_callback_freed(ac, op->attach_id);
    }
    c = atomic_load(&op->context);
    if (c) {
        if (op->pid != gate.pid)
            return; // forked during the call, so |mtx| can be locked forever
        pthread_mutex_lock(&c->mtx);
        if (atomic_load(&op->context) == c) {
            op->abandoned = op->collected = 1; // V8 still waits for the callback's result
            // Or it still runs, if a signal handler switched fibers. Nobody else stops it.
            if (op == c->calls && op->v8_pending && !c->in_callback && !c->res_ready && c->pst)
                engine_api.v8_terminate_interrupt(c->pst);
            context_wake_waiter(c);
            gate_add_abandoned(c);
            pthread_mutex_unlock(&c->mtx);
            return;
        }
        pthread_mutex_unlock(&c->mtx);
    }
    buf_reset(&op->req);
    free(op);
}

static const rb_data_type_t operation_type = {
    .wrap_struct_name = "mini_racer/operation",
    .function = {
        .dmark = operation_mark,
        .dfree = operation_free,
    },
    .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

static Operation *operation_new(VALUE *holder)
{
    Operation *op;
    VALUE obj;

    obj = TypedData_Wrap_Struct(0, &operation_type, NULL);
    *holder = obj;
    op = calloc(1, sizeof(*op));
    if (!op)
        rb_memerror();
    buf_init(&op->req);
    RTYPEDDATA_DATA(obj) = op;
    return op;
}

// Also erases |*holder|. Ruby scans the C stack for references, so a pointer that's
// left there can keep a later object at the same address alive, like the fiber
// that another thread waits for.
static void operation_finish(VALUE *holder)
{
    Operation *op;

    if (NIL_P(*holder))
        return;
    op = RTYPEDDATA_DATA(*holder);
    RTYPEDDATA_DATA(*holder) = NULL;
    *holder = Qnil;
    operation_free(op);
}

static VALUE operation_finish_ensure(VALUE arg)
{
    operation_finish((VALUE *)arg);
    return Qnil;
}

static double monotonic_now(void)
{
    struct timespec t;

    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void pause_mark(void *arg)
{
    Pause *p = arg;

    if (p->thread)
        rb_gc_mark(p->thread);
}

static void pause_free(void *arg)
{
    Pause *p = arg;

    if (!p)
        return;
    gate_unpause(p);
    free(p);
}

static const rb_data_type_t pause_type = {
    .wrap_struct_name = "mini_racer/pause",
    .function = {
        .dmark = pause_mark,
        .dfree = pause_free,
    },
    .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

static Pause *pause_new(VALUE *holder)
{
    Pause *p;
    VALUE obj;

    obj = TypedData_Wrap_Struct(0, &pause_type, NULL);
    *holder = obj;
    p = calloc(1, sizeof(*p));
    if (!p)
        rb_memerror();
    RTYPEDDATA_DATA(obj) = p;
    return p;
}

// see operation_finish
static VALUE pause_finish_ensure(VALUE arg)
{
    VALUE *holder = (VALUE *)arg;
    Pause *p;

    p = RTYPEDDATA_DATA(*holder);
    RTYPEDDATA_DATA(*holder) = NULL;
    *holder = Qnil;
    pause_free(p);
    return Qnil;
}

// Returns whether other threads are out of V8 now, and have to stay out.
static int gate_try_pause(Pause *p)
{
    gate_after_fork(); // a signal handler can fork
    if (p->pid != gate.pid && (!gate.pause || gate.pause->thread == p->thread)) {
        p->pid = gate.pid;
        p->next = gate.pause;
        gate.pause = p;
        gate.changes++;
    }
    return p->pid == gate.pid && !gate.operations && !gate.abandoned;
}

static void gate_end_abandoned_calls(void);

static VALUE pause_body(VALUE arg)
{
    Pause *p;

    p = (void *)arg;
    while (!gate_try_pause(p)) {
        gate_check_threads();
        gate_end_abandoned_calls();
        if (gate_try_pause(p))
            break;
        if (monotonic_now() >= p->deadline)
            rb_raise(pause_timeout_error, "timed out waiting for MiniRacer operations to end");
        gate_wait();
    }
    gate.held = 1;
    return rb_yield(Qnil);
}

static VALUE mini_racer_pause(int argc, VALUE *argv, VALUE self)
{
    VALUE kwargs, timeout, thread, r, holder = Qnil;
    double seconds, deadline;
    ID id;
    Pause *p;

    (void)self;
    rb_need_block();
    rb_scan_args(argc, argv, ":", &kwargs);
    id = rb_intern("timeout");
    rb_get_kwargs(kwargs, &id, 0, 1, &timeout);
    thread = rb_thread_current();
    deadline = HUGE_VAL;
    if (timeout != Qundef && !NIL_P(timeout)) {
        seconds = NUM2DBL(timeout);
        if (!(seconds >= 0)) // or NaN
            rb_raise(rb_eArgError, "timeout must not be negative");
        deadline = monotonic_now() + seconds;
    }
    gate_after_fork();
    if (gate_inside_operation(thread))
        rb_raise(runtime_error, "cannot pause MiniRacer from inside a MiniRacer callback");
    p = pause_new(&holder);
    p->thread = thread;
    p->deadline = deadline;
    r = rb_ensure(pause_body, (VALUE)p, pause_finish_ensure, (VALUE)&holder);
    RB_GC_GUARD(holder);
    return r;
}

// arg == &(struct rendezvous_nogvl){...}
static void *rendezvous_callback(void *arg);

// note: must be stack-allocated or VALUEs won't be visible to ruby's GC
typedef struct State
{
    VALUE    a, b;
    uint32_t nan_keys;         // Map keys containing NaN so far
    uint8_t  verbatim_keys:1;
    uint8_t  has_cyclic_key:1; // Map already has a key containing itself
    uint8_t  identity_keys:1;  // Map switched to compare_by_identity
} State;

// note: must be stack-allocated or VALUEs won't be visible to ruby's GC
typedef struct DesCtx
{
    State   *tos;
    VALUE   refs; // object refs array
    VALUE   buffers; // which of those are ArrayBuffers: {id => is resizable}, or Qnil
    size_t  copied_views; // bytes
    size_t  key_budget;
    uint8_t pending_refs; // V8 IDs for the next scalar value
    uint8_t transcode_latin1:1;
    char    err[64];
    State   stack[512];
} DesCtx;

enum {
    RENDEZVOUS_CALL_ENDED = -1,
    RENDEZVOUS_BUSY = -2,
    RENDEZVOUS_FORKED = -3,
    RENDEZVOUS_GVL_JUMP = -4,
};

struct source_map_args
{
    VALUE maps;     // Context's @source_maps, or Qnil
    VALUE name;     // pending commit filename (and own filename for snapshot), or Qnil
    VALUE key;      // pending commit cache key (and own key for snapshot), or Qnil (delete)
    VALUE snapshot; // out: immutable snapshot captured before popping call
    int committed;
};

struct rendezvous_nogvl
{
    Context *context;
    Buf *req, *res;
    atomic_int interrupted;
    int started, finished, killed;
    int gvl_jump_tag; // non-zero if a GVL helper caught a Ruby jump/exception
    int32_t attach_id; // >= 0 for attach calls, -1 otherwise
    Operation *op;
    VALUE op_holder;
    VALUE exception; // pending callback exception for this call, or Qnil
    struct source_map_args *source_maps; // optional, stack-allocated in caller
};

struct rendezvous_des
{
    Buf *res;
    int transcode_latin1;
};

static void DesCtx_init(DesCtx *c)
{
    c->tos  = c->stack;
    c->refs = rb_ary_new();
    c->buffers = Qnil;
    c->copied_views = 0;
    c->key_budget = MAP_KEY_BUDGET_INIT;
    c->pending_refs = 0;
    *c->tos = (State){Qundef, Qundef, 0, /*verbatim_keys*/0, 0, 0};
    *c->err = '\0';
    c->transcode_latin1 = 1; // convert to utf8
}

static void des_ref_next(void *arg)
{
    DesCtx *c = arg;
    c->pending_refs++;
}

enum {
    VISIT_NAN     = 1 << 0,
    VISIT_CYCLE   = 1 << 1,
    VISIT_TOO_BIG = 1 << 2,
};

typedef struct KeyFrame
{
    VALUE v;
    const struct KeyFrame *up;
} KeyFrame;

struct visit_hash_arg
{
    DesCtx *d;
    const KeyFrame *frame;
    int depth;
    int flags;
};

static int visit_key(DesCtx *d, VALUE v, const KeyFrame *up, int depth);

static int visit_hash_pair(VALUE k, VALUE v, VALUE arg)
{
    struct visit_hash_arg *a = (struct visit_hash_arg *)arg;
    int r;

    r = visit_key(a->d, k, a->frame, a->depth);
    a->flags |= r;
    if (r & (VISIT_CYCLE | VISIT_TOO_BIG))
        return ST_STOP;
    r = visit_key(a->d, v, a->frame, a->depth);
    a->flags |= r;
    if (r & (VISIT_CYCLE | VISIT_TOO_BIG))
        return ST_STOP;
    return ST_CONTINUE;
}

// Walk |v| like Ruby's Hash key hashing, charging |d->key_budget|.
static int visit_key(DesCtx *d, VALUE v, const KeyFrame *up, int depth)
{
    size_t cost = 1;
    int type;

    if (SPECIAL_CONST_P(v)) {
        if (d->key_budget < 1)
            return VISIT_TOO_BIG;
        d->key_budget--;
        return 0;
    }
    type = BUILTIN_TYPE(v);
    if (type == T_STRING)
        cost += (size_t)RSTRING_LEN(v) / 64;
    else if (type == T_BIGNUM)
        cost += rb_absint_size(v, NULL) / 64;
    if (cost > d->key_budget)
        return VISIT_TOO_BIG;
    d->key_budget -= cost;

    switch (type) {
    case T_FLOAT:
        return isnan(RFLOAT_VALUE(v)) ? VISIT_NAN : 0;
    case T_ARRAY:
        {
            const KeyFrame *f;
            KeyFrame frame;
            long i, len;
            int flags = 0;

            for (f = up; f; f = f->up) {
                if (f->v == v)
                    return VISIT_CYCLE;
            }
            if (depth >= MAP_KEY_MAX_DEPTH)
                return VISIT_TOO_BIG;
            frame.v = v;
            frame.up = up;
            len = RARRAY_LEN(v);
            for (i = 0; i < len; i++) {
                VALUE elem = RARRAY_AREF(v, i);
                if (SPECIAL_CONST_P(elem)) {
                    if (d->key_budget < 1)
                        return flags | VISIT_TOO_BIG;
                    d->key_budget--;
                } else {
                    int r = visit_key(d, elem, &frame, depth + 1);
                    flags |= r;
                    if (r & (VISIT_CYCLE | VISIT_TOO_BIG))
                        return flags;
                }
            }
            return flags;
        }
    case T_HASH:
        {
            const KeyFrame *f;
            KeyFrame frame;
            struct visit_hash_arg a;

            for (f = up; f; f = f->up) {
                if (f->v == v)
                    return VISIT_CYCLE;
            }
            if (depth >= MAP_KEY_MAX_DEPTH)
                return VISIT_TOO_BIG;
            frame.v = v;
            frame.up = up;
            a.d = d;
            a.frame = &frame;
            a.depth = depth + 1;
            a.flags = 0;
            rb_hash_foreach(v, visit_hash_pair, (VALUE)&a);
            return a.flags;
        }
    default:
        return 0;
    }
}

static void prepare_map_key(DesCtx *c, VALUE map, VALUE key)
{
    size_t before, cost;
    int flags, switch_id;

    before = c->key_budget;
    flags = visit_key(c, key, NULL, 0);
    if (!flags)
        return;
    cost = before - c->key_budget;
    switch_id = (flags & VISIT_TOO_BIG) != 0;
    if (!switch_id && (flags & VISIT_CYCLE)) {
        if (c->tos->has_cyclic_key)
            switch_id = 1;
        else
            c->tos->has_cyclic_key = 1;
    }
    if (!switch_id && (flags & VISIT_NAN)) {
        // Keys containing NaN collide in Hash and never match eql?, causing
        // quadratic work; charge proportionally to NaN keys already present.
        if (c->tos->nan_keys > 0) {
            if (cost > 0 && c->tos->nan_keys > c->key_budget / cost)
                switch_id = 1;
            else
                c->key_budget -= cost * c->tos->nan_keys;
        }
        if (!switch_id && c->tos->nan_keys < UINT32_MAX)
            c->tos->nan_keys++;
    }
    if (switch_id) {
        c->tos->identity_keys = 1;
        rb_funcall(map, rb_intern("compare_by_identity"), 0);
    }
}

static void put(DesCtx *c, VALUE v)
{
    VALUE *a, *b;

    if (*c->err)
        return;
    if (c->key_budget < SIZE_MAX)
        c->key_budget++;
    while (c->pending_refs) {
        rb_ary_push(c->refs, v);
        c->pending_refs--;
    }
    a = &c->tos->a;
    b = &c->tos->b;
    switch (TYPE(*a)) {
    case T_ARRAY:
        rb_ary_push(*a, v);
        break;
    case T_HASH:
        if (*b == Qundef) {
            *b = v;
        } else {
            if (c->tos->verbatim_keys) {
                if (!c->tos->identity_keys && !SPECIAL_CONST_P(*b))
                    prepare_map_key(c, *a, *b);
            } else {
                *b = rb_obj_as_string(*b); // always a string, unlike calling to_s
            }
            rb_hash_aset(*a, *b, v);
            *b = Qundef;
        }
        break;
    case T_UNDEF:
        *a = v;
        break;
    default:
        snprintf(c->err, sizeof(c->err), "bad state");
        return;
    }
}

// Temporary frames for named properties and error fields have no V8 ID.
static void push_frame(DesCtx *c, VALUE v)
{
    if (*c->err)
        return;
    if (c->tos == endof(c->stack) - 1) {
        snprintf(c->err, sizeof(c->err), "stack overflow");
        return;
    }
    *++c->tos = (State){v, Qundef, 0, /*verbatim_keys*/0, 0, 0};
}

static void push(DesCtx *c, VALUE v)
{
    push_frame(c, v);
    if (!*c->err)
        rb_ary_push(c->refs, v);
}

// see also des_named_props_end
static void pop(DesCtx *c)
{
    if (*c->err)
        return;
    if (c->tos == c->stack) {
        snprintf(c->err, sizeof(c->err), "stack underflow");
        return;
    }
    put(c, (*c->tos--).a);
}

static void des_null(void *arg)
{
    put(arg, Qnil);
}

static void des_undefined(void *arg)
{
    put(arg, Qnil);
}

static void des_bool(void *arg, int v)
{
    put(arg, v ? Qtrue : Qfalse);
}

static void des_int(void *arg, int64_t v)
{
    put(arg, LL2NUM((LONG_LONG)v));
}

static void des_num(void *arg, double v)
{
    if (isfinite(v) && v == trunc(v)) {
        // INT64_MAX is not exactly representable as a double: it rounds up to
        // 2^63, which would let 2^63 through and make the cast undefined.
        if (v >= -0x1p63 && v < 0x1p63) {
            put(arg, LL2NUM((LONG_LONG)v));
        } else {
            put(arg, rb_dbl2big(v));
        }
    } else {
        put(arg, DBL2NUM(v));
    }
}

static void des_date(void *arg, double v)
{
    double sec, usec;

    if (!isfinite(v))
        rb_raise(rb_eRangeError, "invalid Date");
    sec = v/1e3;
    usec = 1e3 * fmod(v, 1e3);
    put(arg, rb_time_new(sec, usec));
}

// note: v8 stores bigints as a sign plus little-endian 64-bit magnitude words
static void des_bigint(void *arg, const void *p, size_t n, int sign)
{
    VALUE v;
    DesCtx *c;
    int flags;

    c = arg;
    if (*c->err)
        return;
    if (n % sizeof(uint64_t)) {
        snprintf(c->err, sizeof(c->err), "bad bigint");
        return;
    }
    if (n > BIGINT_MAX_BYTES) {
        snprintf(c->err, sizeof(c->err), "bigint too big");
        return;
    }
    if (n == 0) {
        v = INT2FIX(0);
    } else {
        flags = INTEGER_PACK_LITTLE_ENDIAN;
        if (sign < 0)
            flags |= INTEGER_PACK_NEGATIVE;
        v = rb_integer_unpack(p, n/sizeof(uint64_t), sizeof(uint64_t), 0, flags);
    }
    put(c, v);
}

static void des_string(void *arg, const char *s, size_t n)
{
    put(arg, rb_utf8_str_new(s, n));
}

// Don't call String#encode, ruby code can redefine it to return anything.
static VALUE str_to_utf8(VALUE v)
{
    return rb_str_encode(v, rb_enc_from_encoding(rb_utf8_encoding()), 0, Qnil);
}

static VALUE str_to_utf8_replace(VALUE v)
{
    return rb_str_encode(v, rb_enc_from_encoding(rb_utf8_encoding()),
                         ECONV_INVALID_REPLACE | ECONV_UNDEF_REPLACE, Qnil);
}

// Ruby loads encodings and converters on first use, inside whatever call needs
// them. An interrupt (Timeout, Thread#raise) landing in that load gets lost and
// can abort the process with a "cfp consistency error". Load the ones needed by
// des_string8, des_string16, and des_error_end up front, with interrupts deferred.
static VALUE load_encodings(RB_BLOCK_CALL_FUNC_ARGLIST(yielded, data))
{
    latin1_encoding = rb_enc_find("ISO-8859-1");
    utf16le_encoding = rb_enc_find("UTF-16LE");
    // non-ASCII because Ruby skips the converter for plain ASCII strings
    str_to_utf8(rb_enc_str_new("\xE9", 1, latin1_encoding));
    str_to_utf8(rb_enc_str_new("\xE9\0", 2, utf16le_encoding));
    str_to_utf8_replace(rb_enc_str_new("\x00\xD8", 2, utf16le_encoding));
    return Qnil;
}

static bool is_ascii(const uint8_t *s, size_t n)
{
    uint8_t bits = 0;

    while (n--)
        bits |= *s++;
    return bits < 0x80;
}

static void des_string8(void *arg, const uint8_t *s, size_t n)
{
    DesCtx *c;
    VALUE v;

    c = arg;
    if (*c->err)
        return;
    if (!c->transcode_latin1) {
        v = rb_enc_str_new((char *)s, n, rb_ascii8bit_encoding());
    } else if (!is_ascii(s, n)) {
        v = rb_enc_str_new((char *)s, n, latin1_encoding);
        v = str_to_utf8(v); // cannot fail
    } else if (RB_TYPE_P(c->tos->a, T_HASH) && c->tos->b == Qundef && !c->pending_refs) {
        // A hash key, which rb_hash_aset would replace with an interned copy.
        // But a String object (|pending_refs|) can be a key and also be
        // referenced as a value later, and values must not be frozen.
        v = rb_enc_interned_str((char *)s, n, rb_utf8_encoding());
    } else {
        v = rb_utf8_str_new((char *)s, n);
        ENC_CODERANGE_SET(v, ENC_CODERANGE_7BIT);
    }
    put(c, v);
}

static VALUE keep_utf16(VALUE str, VALUE error)
{
    return str;
}

// des_string16: |s| is not word aligned
// des_string16: |n| is in bytes, not code points
static void des_string16(void *arg, const void *s, size_t n)
{
    VALUE v;
    DesCtx *c;

    c = arg;
    if (*c->err)
        return;
    // TODO(bnoordhuis) replace this hack with something more principled
    if (n == sizeof(js_function_marker) && !memcmp(js_function_marker, s, n))
        return put(c, rb_funcall(js_function_class, rb_intern("new"), 0));
    v = rb_enc_str_new((char *)s, n, utf16le_encoding);
    // JS strings can contain unmatched or illegal surrogate pairs
    // that Ruby won't decode; return the string as-is in that case
    put(c, rb_rescue2(str_to_utf8, v, keep_utf16, v, rb_eEncodingError, (VALUE)0));
}

// The last object in |c->refs| is an ArrayBuffer.
static void add_buffer(DesCtx *c, bool is_rab)
{
    if (*c->err)
        return;
    if (NIL_P(c->buffers))
        c->buffers = rb_hash_new();
    rb_hash_aset(c->buffers, LONG2NUM(RARRAY_LEN(c->refs) - 1), is_rab ? Qtrue : Qfalse);
}

// ruby doesn't really have a concept of a byte array so store it as
// an 8-bit string instead; it's either that or a regular array of
// numbers, but the latter is markedly less efficient, storage-wise
static void des_arraybuffer(void *arg, const void *s, size_t n, bool is_rab)
{
    DesCtx *c;

    c = arg;
    put(c, rb_enc_str_new((char *)s, n, rb_ascii8bit_encoding()));
    add_buffer(c, is_rab);
}

// Ruby gets the bytes of the view, but later references can be to the whole buffer or
// to other views of it. The buffer and its views have their own object IDs.
static void put_view(DesCtx *c, VALUE buf, uint64_t offset, size_t len, bool share)
{
    VALUE v;

    // Ruby strings can only share memory up to the end, until either one is modified.
    // The others are copies. Together they're limited like the response itself, or a
    // small one could take up any amount of memory.
    share = share && offset + len == (uint64_t)RSTRING_LEN(buf);
    if (!share && len > UINT32_MAX - c->copied_views) {
        snprintf(c->err, sizeof(c->err), "typed arrays are too big");
        return;
    }
    if (share) {
        v = rb_str_subseq(buf, (long)offset, (long)len);
    } else {
        c->copied_views += len;
        v = rb_enc_str_new(RSTRING_PTR(buf) + offset, len, rb_ascii8bit_encoding());
    }
    RB_GC_GUARD(buf);
    des_ref_next(c);
    put(c, v);
}

static void des_arraybuffer_view(void *arg, const void *s, size_t n, bool is_rab,
                                 const View *v)
{
    DesCtx *c;
    VALUE buf;
    size_t len;

    c = arg;
    if (*c->err)
        return;
    if (view_length(v, n, is_rab, &len)) {
        snprintf(c->err, sizeof(c->err), "bad typed array");
        return;
    }
    buf = rb_enc_str_new((char *)s, n, rb_ascii8bit_encoding());
    rb_ary_push(c->refs, buf);
    add_buffer(c, is_rab);
    // Otherwise a small view would keep a large buffer in memory.
    put_view(c, buf, v->offset, len, /*share*/len >= n / 2);
}

static void des_object_ref_view(void *arg, uint32_t id, const View *v)
{
    DesCtx *c;
    VALUE buf, is_rab;
    size_t len;

    c = arg;
    if (*c->err)
        return;
    if (id >= RARRAY_LEN(c->refs)) {
        snprintf(c->err, sizeof(c->err), "bad object reference");
        return;
    }
    buf = rb_ary_entry(c->refs, id);
    is_rab = NIL_P(c->buffers) ? Qnil : rb_hash_lookup(c->buffers, UINT2NUM(id));
    if (NIL_P(is_rab) || view_length(v, (uint64_t)RSTRING_LEN(buf), RTEST(is_rab), &len)) {
        snprintf(c->err, sizeof(c->err), "bad typed array");
        return;
    }
    // Otherwise a small view would keep a large buffer in memory.
    put_view(c, buf, v->offset, len, /*share*/len >= (size_t)RSTRING_LEN(buf) / 2);
}

static void des_array_begin(void *arg)
{
    push(arg, rb_ary_new());
}

static void des_array_end(void *arg)
{
    pop(arg);
}

static void des_named_props_begin(void *arg)
{
    push_frame(arg, rb_hash_new());
}

// see also pop
static void des_named_props_end(void *arg)
{
    DesCtx *c;

    c = arg;
    if (*c->err)
        return;
    if (c->tos == c->stack) {
        snprintf(c->err, sizeof(c->err), "stack underflow");
        return;
    }
    c->tos--; // dropped, no way to represent in ruby
}

static void des_object_begin(void *arg)
{
    push(arg, rb_hash_new());
}

static void des_object_end(void *arg)
{
    pop(arg);
}

static void des_map_begin(void *arg)
{
    DesCtx *c;

    c = arg;
    push(c, rb_hash_new());
    c->tos->verbatim_keys = 1; // don't stringify or intern keys
}

static void des_map_end(void *arg)
{
    pop(arg);
}

static void des_object_ref(void *arg, uint32_t id)
{
    DesCtx *c;
    VALUE v;

    c = arg;
    if (id >= RARRAY_LEN(c->refs)) {
        snprintf(c->err, sizeof(c->err), "bad object reference");
        return;
    }
    v = rb_ary_entry(c->refs, id);
    put(c, v);
}

static void des_error_begin(void *arg)
{
    // Register the exception before decoding its (possibly cyclic) cause.
    push(arg, rb_obj_alloc(script_error));
    push_frame(arg, rb_hash_new());
}

static void des_error_end(void *arg)
{
    VALUE error, h, message, stack, cause;
    DesCtx *c;

    c = arg;
    if (*c->err)
        return;
    if (c->tos < c->stack + 2) {
        snprintf(c->err, sizeof(c->err), "stack underflow");
        return;
    }
    h = (c->tos--)->a;
    error = c->tos->a;
    message = rb_hash_aref(h, rb_str_new_cstr("message"));
    stack = rb_hash_aref(h, rb_str_new_cstr("stack"));
    cause = rb_hash_aref(h, rb_str_new_cstr("cause"));
    if (!RB_TYPE_P(message, T_STRING)) {
        message = rb_utf8_str_new_literal("JS exception");
    } else if (rb_enc_get(message) != rb_utf8_encoding()) {
        message = str_to_utf8_replace(message);
    }
    if (RB_TYPE_P(stack, T_STRING)) {
        if (rb_enc_get(stack) != rb_utf8_encoding())
            stack = str_to_utf8_replace(stack);
        rb_str_cat_cstr(message, "\n");
        rb_str_append(message, stack);
    }
    rb_obj_call_init(error, 1, &message);
    if (!NIL_P(cause))
        rb_iv_set(error, "@cause", cause);
    pop(c);
}

static int collect(VALUE k, VALUE v, VALUE a)
{
    rb_ary_push(a, k);
    rb_ary_push(a, v);
    return ST_CONTINUE;
}

static void add_string(Ser *s, VALUE v)
{
    rb_encoding *e;
    const void *p;
    size_t n;
    int idx;

    Check_Type(v, T_STRING);
    p = RSTRING_PTR(v);
    n = RSTRING_LEN(v);
    idx = RB_ENCODING_GET_INLINED(v);
    if (idx == utf8_enc_idx || idx == usascii_enc_idx)
        return ser_string(s, p, n);
    e = rb_enc_get(v);
    if (e == latin1_encoding)
        return ser_string8(s, p, n);
    if (e == utf16le_encoding) {
        if (n & 1) {
            bail(&s->err, "invalid UTF-16LE string");
            return;
        }
        return ser_string16(s, p, n);
    }
    if (e && e != rb_utf8_encoding() &&
        e != rb_usascii_encoding() &&
        e != rb_ascii8bit_encoding()) {
        int state;
        VALUE utf8 = rb_protect(str_to_utf8, v, &state);
        if (state) {
            VALUE err = rb_errinfo();
            if (RB_TYPE_P(err, T_OBJECT) && rb_obj_is_kind_of(err, rb_eEncodingError)) {
                rb_set_errinfo(Qnil);
                bail(&s->err, "cannot convert string to UTF-8");
                return;
            }
            ser_reset(s);
            rb_jump_tag(state);
        }
        p = RSTRING_PTR(utf8);
        n = RSTRING_LEN(utf8);
        ser_string(s, p, n);
        RB_GC_GUARD(utf8);
        return;
    }
    ser_string(s, p, n);
}

// Keep small values allocation-free while allowing large values up to a
// deliberate per-value limit that bounds temporary conversion storage.
static int serialize_bigint(Ser *s, VALUE v)
{
    uint64_t stack_words[BIGINT_STACK_WORDS];
    uint64_t *words;
    size_t nwords, nbytes;
    int packed;

    nwords = rb_absint_numwords(v, 64, NULL);
    if (nwords == (size_t)-1 || nwords > BIGINT_MAX_BYTES/sizeof(*words))
        return bail(&s->err, "bigint too big");
    nbytes = nwords * sizeof(*words);
    words = stack_words;
    if (nwords > countof(stack_words)) {
        words = malloc(nbytes);
        if (!words)
            return bail(&s->err, "out of memory");
    }
    packed = rb_integer_pack(v, words, nwords, sizeof(*words), 0,
                             INTEGER_PACK_LITTLE_ENDIAN);
    if (packed < -1 || packed > 1) {
        if (words != stack_words)
            free(words);
        return bail(&s->err, "bigint too big");
    }
    ser_bigint(s, words, nbytes, packed < 0 ? -1 : 1);
    if (words != stack_words)
        free(words);
    return *s->err ? -1 : 0;
}

struct to_time_arg
{
    VALUE obj, holder;
};

static VALUE to_time_body(VALUE arg)
{
    struct to_time_arg *a = (void *)arg;

    if (!rb_respond_to(a->obj, rb_intern("to_time")))
        return Qundef;
    return rb_funcall(a->obj, rb_intern("to_time"), 0);
}

static VALUE to_time_ensure(VALUE arg)
{
    struct to_time_arg *a = (void *)arg;

    if (!NIL_P(a->holder))
        RTYPEDDATA_DATA(a->holder) = NULL; // |s| owns it again
    return Qnil;
}

static void malloced_free(void *p)
{
    free(p);
}

static const rb_data_type_t malloced_type = {
    .wrap_struct_name = "mini_racer/malloced",
    .function = {
        .dfree = malloced_free,
    },
    .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

// Calls |v.to_time|, or returns Qundef if there is no such method. If that switches to
// another fiber, this one can be garbage collected without running any ensure blocks.
// So meanwhile a ruby object owns the memory of |s|.
static VALUE to_time(Ser *s, VALUE v)
{
    struct to_time_arg arg = {v, Qnil};

    if (s->b.buf != s->b.buf_s)
        arg.holder = TypedData_Wrap_Struct(0, &malloced_type, s->b.buf);
    v = rb_ensure(to_time_body, (VALUE)&arg, to_time_ensure, (VALUE)&arg);
    RB_GC_GUARD(arg.holder);
    return v;
}

static VALUE str_scrub_utf8(VALUE v)
{
    return rb_funcall(v, rb_intern("scrub"), 0);
}

static VALUE plain_utf8_string(VALUE v)
{
    return CLASS_OF(v) == rb_cString
        ? v : rb_utf8_str_new(RSTRING_PTR(v), RSTRING_LEN(v));
}

static inline bool fast_utf8_or_ascii_str(VALUE str)
{
    int idx = RB_ENCODING_GET_INLINED(str);
    if (idx != utf8_enc_idx && idx != usascii_enc_idx)
        return false;
    enum ruby_coderange_type cr = RB_ENC_CODERANGE(str);
    if (RB_ENC_CODERANGE_CLEAN_P(cr))
        return true;
    if (cr == RUBY_ENC_CODERANGE_BROKEN)
        return false;
    return rb_enc_str_coderange(str) != ENC_CODERANGE_BROKEN;
}

static bool hash_compare_by_identity_p(VALUE h, bool basic_cbi)
{
    if (CLASS_OF(h) == rb_cHash && basic_cbi)
        return RTEST(rb_funcall(h, id_compare_by_identity_p, 0));
    return true;
}

struct hash_collect
{
    VALUE ary;
    unsigned key_kinds;
    bool as_object;
    bool needs_dedup;
};

static int collect_hash(VALUE k, VALUE v, VALUE arg)
{
    struct hash_collect *hc = (struct hash_collect *)arg;

    rb_ary_push(hc->ary, k);
    rb_ary_push(hc->ary, v);
    if (hc->as_object) {
        switch (TYPE(k)) {
        case T_STRING:
            hc->key_kinds |= 1;
            if (!hc->needs_dedup &&
                (CLASS_OF(k) != rb_cString || !fast_utf8_or_ascii_str(k)))
                hc->needs_dedup = true;
            break;
        case T_SYMBOL:
            hc->key_kinds |= 2;
            if (!hc->needs_dedup && !fast_utf8_or_ascii_str(rb_sym2str(k)))
                hc->needs_dedup = true;
            break;
        case T_FIXNUM:
            {
                int64_t iv = FIX2LONG(k);
                if (iv > INT64_MIN/1024 && iv <= INT64_MAX/1024) {
                    hc->key_kinds |= 4;
                    break;
                }
            }
            hc->as_object = false;
            break;
        default:
            hc->as_object = false;
            break;
        }
    }
    return ST_CONTINUE;
}

// Normalizes a Ruby String key to match the JS String value V8 produces after
// deserialization, so duplicate canonical Map keys can be collapsed before
// emitting V8's JSMap wire format (which forbids duplicate keys).
static int canonical_map_key_string(Ser *s, VALUE v, VALUE *out)
{
    rb_encoding *e;
    int state;

    Check_Type(v, T_STRING);
    e = rb_enc_get(v);
    if (e == latin1_encoding) {
        VALUE utf8 = rb_protect(str_to_utf8, v, &state);
        if (state) {
            VALUE err = rb_errinfo();
            if (RB_TYPE_P(err, T_OBJECT) && rb_obj_is_kind_of(err, rb_eEncodingError)) {
                rb_set_errinfo(Qnil);
                return bail(&s->err, "cannot convert string to UTF-8");
            }
            ser_reset(s);
            rb_jump_tag(state);
        }
        *out = plain_utf8_string(utf8);
        return 0;
    }
    if (e == utf16le_encoding) {
        VALUE utf8;
        if (RSTRING_LEN(v) & 1)
            return bail(&s->err, "invalid UTF-16LE string");
        utf8 = rb_protect(str_to_utf8, v, &state);
        if (!state) {
            *out = plain_utf8_string(utf8);
            return 0;
        }
        VALUE err = rb_errinfo();
        if (RB_TYPE_P(err, T_OBJECT) && rb_obj_is_kind_of(err, rb_eEncodingError)) {
            rb_set_errinfo(Qnil);
            *out = CLASS_OF(v) == rb_cString
                ? v : rb_enc_str_new(RSTRING_PTR(v), RSTRING_LEN(v), utf16le_encoding);
            return 0;
        }
        ser_reset(s);
        rb_jump_tag(state);
    }
    if (!e || e == rb_utf8_encoding() || e == rb_usascii_encoding() ||
        e == rb_ascii8bit_encoding()) {
        VALUE u;
        if (CLASS_OF(v) == rb_cString &&
            (e == rb_utf8_encoding() || e == rb_usascii_encoding()) &&
            rb_enc_str_coderange(v) != ENC_CODERANGE_BROKEN) {
            *out = v;
            return 0;
        }
        u = rb_utf8_str_new(RSTRING_PTR(v), RSTRING_LEN(v));
        if (rb_enc_str_coderange(u) == ENC_CODERANGE_BROKEN) {
            u = rb_protect(str_scrub_utf8, u, &state);
            if (state) {
                ser_reset(s);
                rb_jump_tag(state);
            }
        }
        *out = u;
        return 0;
    }
    VALUE utf8 = rb_protect(str_to_utf8, v, &state);
    if (state) {
        VALUE err = rb_errinfo();
        if (RB_TYPE_P(err, T_OBJECT) && rb_obj_is_kind_of(err, rb_eEncodingError)) {
            rb_set_errinfo(Qnil);
            return bail(&s->err, "cannot convert string to UTF-8");
        }
        ser_reset(s);
        rb_jump_tag(state);
    }
    *out = plain_utf8_string(utf8);
    return 0;
}

// Computes the canonical JS SameValueZero key for a Ruby Hash key serialized
// as a JS Map entry. Sets |*out = Qundef| for values that always produce a
// distinct fresh JS object (Date, Uint8Array). Sets |*is_obj = true| for
// reference-tracked containers (Array, Hash) whose canonical key is rb_obj_id.
static int canonical_map_key(Ser *s, VALUE *kp, VALUE nan_key, VALUE *out, bool *is_obj)
{
    VALUE k = *kp, t;

    *is_obj = false;
    switch (TYPE(k)) {
    case T_NIL:
    case T_UNDEF:
    case T_TRUE:
    case T_FALSE:
    case T_BIGNUM:
        *out = k;
        return 0;
    case T_FIXNUM:
        {
            int64_t iv = FIX2LONG(k);
            if (iv > INT64_MIN/1024 && iv <= INT64_MAX/1024)
                *out = DBL2NUM((double)iv); // JS Number (matches Float keys)
            else
                *out = k; // JS BigInt (distinct from Number)
        }
        return 0;
    case T_FLOAT:
        {
            double d = RFLOAT_VALUE(k);
            if (isnan(d))
                *out = nan_key;
            else if (d == 0.0)
                *out = DBL2NUM(0.0); // canonicalizes +0.0, -0.0, and integer 0
            else
                *out = k;
        }
        return 0;
    case T_SYMBOL:
        return canonical_map_key_string(s, rb_sym2str(k), out);
    case T_STRING:
        return canonical_map_key_string(s, k, out);
    case T_ARRAY:
    case T_HASH:
        *is_obj = true;
        *out = rb_obj_id(k);
        return 0;
    case T_DATA:
        if (NIL_P(date_time_class) && rb_const_defined(rb_cObject, rb_intern("DateTime")))
            date_time_class = rb_const_get(rb_cObject, rb_intern("DateTime"));
        if (NIL_P(date_class) && rb_const_defined(rb_cObject, rb_intern("Date")))
            date_class = rb_const_get(rb_cObject, rb_intern("Date"));
        if (date_time_class == CLASS_OF(k) || date_class == CLASS_OF(k)) {
            t = to_time(s, k);
            if (t != Qundef)
                k = t;
        }
        if (rb_obj_is_kind_of(k, rb_cTime)) {
            *kp = k;
            *out = Qundef;
            return 0;
        }
        *out = rb_utf8_str_new_literal("Undefined Conversion");
        return 0;
    case T_OBJECT:
        t = to_time(s, k);
        if (t != Qundef) {
            if (rb_obj_is_kind_of(t, rb_cTime)) {
                *kp = t;
                *out = Qundef;
                return 0;
            }
            snprintf(s->err, sizeof(s->err), "unsupported type %s", rb_class2name(CLASS_OF(t)));
            return -1;
        }
        if (!NIL_P(binary_class) && rb_obj_is_kind_of(k, binary_class)) {
            *out = Qundef;
            return 0;
        }
        snprintf(s->err, sizeof(s->err), "unsupported type %s", rb_class2name(CLASS_OF(k)));
        return -1;
    default:
        snprintf(s->err, sizeof(s->err), "unsupported type %x", TYPE(k));
        return -1;
    }
}

static int canonical_object_key(Ser *s, VALUE k, VALUE *out)
{
    switch (TYPE(k)) {
    case T_SYMBOL:
        return canonical_map_key_string(s, rb_sym2str(k), out);
    case T_STRING:
        return canonical_map_key_string(s, k, out);
    case T_FIXNUM:
        {
            char buf[32];
            int len = snprintf(buf, sizeof(buf), "%lld", (long long)FIX2LONG(k));
            *out = rb_utf8_str_new(buf, len);
            return 0;
        }
    default:
        return bail(&s->err, "unexpected object key type");
    }
}

static int serialize1(Ser *s, VALUE refs, VALUE v, int depth, bool basic_cbi)
{
    VALUE a, t, id;
    size_t i, n;

    if (*s->err)
        return -1;
    if (depth > SERIALIZE_MAX_DEPTH)
        return bail(&s->err, "max depth exceeded");
    switch (TYPE(v)) {
    case T_ARRAY:
        {
            VALUE obj_id = rb_obj_id(v);
            id = rb_hash_lookup(refs, obj_id);
            if (NIL_P(id)) {
                n = RARRAY_LENINT(v);
                rb_hash_aset(refs, obj_id, LONG2FIX(s->next_id));
                ser_array_begin(s, n);
                for (i = 0; i < n; i++)
                    if (serialize1(s, refs, rb_ary_entry(v, i), depth + 1, basic_cbi))
                        return -1;
                ser_array_end(s, n);
            } else {
                ser_object_ref(s, FIX2LONG(id));
            }
        }
        break;
    case T_HASH:
        {
            VALUE obj_id = rb_obj_id(v);
            id = rb_hash_lookup(refs, obj_id);
            if (NIL_P(id)) {
                struct hash_collect hc;
                n = rb_hash_size_num(v);
                if (n == 0) {
                    rb_hash_aset(refs, obj_id, LONG2FIX(s->next_id));
                    ser_object_begin(s);
                    ser_object_end(s, 0);
                    break;
                }
                if (n > UINT32_MAX || n > (size_t)(LONG_MAX / 2))
                    return bail(&s->err, "hash too big");
                a = rb_ary_new_capa((long)(2*n));
                rb_hash_aset(refs, obj_id, LONG2FIX(s->next_id));
                hc.ary = a;
                hc.key_kinds = 0;
                hc.as_object = true;
                hc.needs_dedup = false;
                rb_hash_foreach(v, collect_hash, (VALUE)&hc);
                if (hc.as_object) {
                    if (n > 1) {
                        if ((hc.key_kinds & (hc.key_kinds - 1)) != 0 ||
                            (!hc.needs_dedup && hc.key_kinds == 1 &&
                             hash_compare_by_identity_p(v, basic_cbi)))
                            hc.needs_dedup = true;
                    } else {
                        hc.needs_dedup = false;
                    }
                    if (!hc.needs_dedup) {
                        if (depth + 1 > SERIALIZE_MAX_DEPTH)
                            return bail(&s->err, "max depth exceeded");
                        ser_object_begin(s);
                        if (hc.key_kinds == 1 && n > 1) {
                            for (i = 0; i < 2*n; i += 2) {
                                VALUE k = rb_ary_entry(a, i+0);
                                ser_string(s, RSTRING_PTR(k), RSTRING_LEN(k));
                                if (serialize1(s, refs, rb_ary_entry(a, i+1), depth + 1, basic_cbi))
                                    return -1;
                            }
                        } else if (hc.key_kinds == 2 && n > 1) {
                            for (i = 0; i < 2*n; i += 2) {
                                VALUE ks = rb_sym2str(rb_ary_entry(a, i+0));
                                ser_string(s, RSTRING_PTR(ks), RSTRING_LEN(ks));
                                if (serialize1(s, refs, rb_ary_entry(a, i+1), depth + 1, basic_cbi))
                                    return -1;
                            }
                        } else {
                            for (i = 0; i < 2*n; i += 2) {
                                if (serialize1(s, refs, rb_ary_entry(a, i+0), depth + 1, basic_cbi))
                                    return -1;
                                if (serialize1(s, refs, rb_ary_entry(a, i+1), depth + 1, basic_cbi))
                                    return -1;
                            }
                        }
                        ser_object_end(s, (uint32_t)n);
                    } else {
                        VALUE seen = rb_hash_new();
                        VALUE dedup = rb_ary_new_capa((long)(2*n));
                        size_t out_n = 0;

                        for (i = 0; i < 2*n; i += 2) {
                            VALUE k = rb_ary_entry(a, i+0);
                            VALUE val = rb_ary_entry(a, i+1);
                            VALUE ckey;
                            VALUE slot;
                            if (canonical_object_key(s, k, &ckey))
                                return -1;
                            slot = rb_hash_lookup(seen, ckey);
                            if (!NIL_P(slot)) {
                                rb_ary_store(dedup, FIX2LONG(slot) + 1, val);
                                continue;
                            }
                            rb_hash_aset(seen, ckey, LONG2FIX(2*out_n));
                            rb_ary_push(dedup, k);
                            rb_ary_push(dedup, val);
                            out_n++;
                        }
                        ser_object_begin(s);
                        for (i = 0; i < 2*out_n; i += 2) {
                            if (serialize1(s, refs, rb_ary_entry(dedup, i+0), depth + 1, basic_cbi))
                                return -1;
                            if (serialize1(s, refs, rb_ary_entry(dedup, i+1), depth + 1, basic_cbi))
                                return -1;
                        }
                        ser_object_end(s, (uint32_t)out_n);
                    }
                } else {
                    // V8's ValueDeserializer::ReadJSMap assumes serialized Map
                    // keys are already canonical and duplicate-free. Collapse
                    // canonical collisions with last-write-wins (preserving
                    // insertion order like JS Map#set).
                    if (n > UINT32_MAX / 2)
                        return bail(&s->err, "hash too big");
                    VALUE seen = rb_hash_new();
                    VALUE seen_objs = rb_hash_new();
                    VALUE nan_key = rb_obj_alloc(rb_cObject);
                    VALUE dedup = rb_ary_new_capa(2*n);
                    size_t out_n = 0;

                    for (i = 0; i < 2*n; i += 2) {
                        VALUE k = rb_ary_entry(a, i+0);
                        VALUE val = rb_ary_entry(a, i+1);
                        VALUE ckey = Qundef;
                        bool is_obj = false;
                        if (canonical_map_key(s, &k, nan_key, &ckey, &is_obj))
                            return -1;
                        if (ckey != Qundef) {
                            VALUE table = is_obj ? seen_objs : seen;
                            VALUE slot = rb_hash_lookup(table, ckey);
                            if (!NIL_P(slot)) {
                                rb_ary_store(dedup, FIX2LONG(slot) + 1, val);
                                continue;
                            }
                            rb_hash_aset(table, ckey, LONG2FIX(2*out_n));
                        }
                        rb_ary_push(dedup, k);
                        rb_ary_push(dedup, val);
                        out_n++;
                    }
                    ser_map_begin(s);
                    for (i = 0; i < 2*out_n; i += 2) {
                        t = rb_ary_entry(dedup, i+0);
                        // V8's CanonicalizeCollectionKey CHECKs that a HeapNumber
                        // Map key is not 0.0 (neither +0.0 nor -0.0); emit Smi 0.
                        if (RB_TYPE_P(t, T_FLOAT) && RFLOAT_VALUE(t) == 0.0) {
                            ser_int(s, 0);
                        } else if (serialize1(s, refs, t, depth + 1, basic_cbi)) {
                            return -1;
                        }
                        if (serialize1(s, refs, rb_ary_entry(dedup, i+1), depth + 1, basic_cbi))
                            return -1;
                    }
                    ser_map_end(s, (uint32_t)out_n);
                }
            } else {
                ser_object_ref(s, FIX2LONG(id));
            }
        }
        break;
    case T_DATA:
        // Date and DateTime may have been required after context creation.
        if (NIL_P(date_time_class) && rb_const_defined(rb_cObject, rb_intern("DateTime")))
            date_time_class = rb_const_get(rb_cObject, rb_intern("DateTime"));
        if (NIL_P(date_class) && rb_const_defined(rb_cObject, rb_intern("Date")))
            date_class = rb_const_get(rb_cObject, rb_intern("Date"));
        if (date_time_class == CLASS_OF(v) || date_class == CLASS_OF(v)) {
            t = to_time(s, v);
            if (t != Qundef)
                v = t;
        }
        if (rb_obj_is_kind_of(v, rb_cTime)) {
            struct timeval tv = rb_time_timeval(v);
            ser_date(s, tv.tv_sec*1e3 + tv.tv_usec/1e3);
        } else {
            static const char undefined_conversion[] = "Undefined Conversion";
            ser_string(s, undefined_conversion, sizeof(undefined_conversion)-1);
        }
        break;
    case T_NIL:
        ser_null(s);
        break;
    case T_UNDEF:
        ser_undefined(s);
        break;
    case T_TRUE:
        ser_bool(s, 1);
        break;
    case T_FALSE:
        ser_bool(s, 0);
        break;
    case T_BIGNUM:
        return serialize_bigint(s, v);
    case T_FIXNUM:
        ser_int(s, FIX2LONG(v));
        break;
    case T_FLOAT:
        ser_num(s, NUM2DBL(v));
        break;
    case T_SYMBOL:
        v = rb_sym2str(v);
        // fallthru
    case T_STRING:
        add_string(s, v);
        break;
    case T_OBJECT:
        // this is somewhat wide, but we have active support which creates
        // entirely new objects
        t = to_time(s, v);
        if (t != Qundef) {
            v = t;
            if (rb_obj_is_kind_of(v, rb_cTime)) {
                struct timeval tv = rb_time_timeval(v);
                ser_date(s, tv.tv_sec*1e3 + tv.tv_usec/1e3);
            } else {
                snprintf(s->err, sizeof(s->err), "unsupported type %s", rb_class2name(CLASS_OF(v)));
                return -1;
            }
        } else if (!NIL_P(binary_class) && rb_obj_is_kind_of(v, binary_class)) {
            t = rb_ivar_get(v, rb_intern("@data"));
            Check_Type(t, T_STRING);
            ser_uint8array(s, RSTRING_PTR(t), RSTRING_LEN(t));
        } else {
            snprintf(s->err, sizeof(s->err), "unsupported type %s", rb_class2name(CLASS_OF(v)));
            return -1;
        }
        break;
    default:
        snprintf(s->err, sizeof(s->err), "unsupported type %x", TYPE(v));
        return -1;
    }
    if (*s->err)
        return -1;
    return 0;
}

static int serialize(Ser *s, VALUE v)
{
    bool basic_cbi = rb_method_basic_definition_p(rb_cHash, id_compare_by_identity_p);
    return serialize1(s, rb_hash_new(), v, 0, basic_cbi);
}

static struct timespec deadline_ms(int ms)
{
    static const int64_t ns_per_sec = 1000*1000*1000;
    struct timespec t;

#ifdef __APPLE__
    clock_gettime(CLOCK_REALTIME, &t);
#else
    clock_gettime(CLOCK_MONOTONIC, &t);
#endif
    t.tv_sec += ms/1000;
    t.tv_nsec += ms%1000 * ns_per_sec/1000;
    while (t.tv_nsec >= ns_per_sec) {
        t.tv_nsec -= ns_per_sec;
        t.tv_sec++;
    }
    return t;
}

static int timespec_le(struct timespec a, struct timespec b)
{
    if (a.tv_sec < b.tv_sec) return 1;
    return a.tv_sec == b.tv_sec && a.tv_nsec <= b.tv_nsec;
}

static int deadline_exceeded(struct timespec deadline)
{
    return timespec_le(deadline, deadline_ms(0));
}

static int wakeup_init(Wakeup *w, const pthread_condattr_t *cattr)
{
    atomic_init(&w->count, 0);
    w->misses = 0;
    w->skip = 0;
    return pthread_cond_init(&w->cv, cattr);
}

// Called after a change that the other side waits for, with |mtx| held or just released.
static void wakeup_send(Wakeup *w)
{
    atomic_fetch_add(&w->count, 1);
    pthread_cond_broadcast(&w->cv);
}

// Same, but releases |mtx| for a moment. Otherwise the thread that wakes up can go
// right back to sleep, because it has to wait for |mtx|.
static void hand_over(Context *c, Wakeup *w)
{
    pthread_mutex_unlock(&c->mtx);
    wakeup_send(w);
    pthread_mutex_lock(&c->mtx);
}

static inline void cpu_relax(void)
{
#if defined(__x86_64__) || defined(__i386__)
    __builtin_ia32_pause();
#elif defined(__aarch64__)
    __asm__ __volatile__("yield");
#endif
}

// Called with |c->mtx| held. Releases it while it waits. Like pthread_cond_wait it can
// return early, so call it in a loop. |deadline| can be NULL.
static void wakeup_wait(Context *c, Wakeup *w, const struct timespec *deadline)
{
    enum { MAX_MISSES = 7 }; // so at least 1 in 128 times
    unsigned count;
    double end;

    if (w->skip > 0) {
        w->skip--;
        if (deadline)
            pthread_cond_timedwait(&w->cv, &c->mtx, deadline);
        else
            pthread_cond_wait(&w->cv, &c->mtx);
        return;
    }
    count = atomic_load(&w->count);
    pthread_mutex_unlock(&c->mtx);
    // about what it costs to sleep and wake up
    end = monotonic_now() + 5e-6;
    while (count == atomic_load(&w->count) && monotonic_now() < end)
        cpu_relax();
    pthread_mutex_lock(&c->mtx);
    if (count != atomic_load(&w->count)) {
        w->misses = 0;
        return;
    }
    if (w->misses < MAX_MISSES)
        w->misses++;
    w->skip = (1u << w->misses) - 1;
}

static bool is_too_big(const Buf *b)
{
    return b->len == 1 && *b->buf == TOO_BIG;
}

static void host_v8_reply(Context *c, const uint8_t *p, size_t n);
static void v8_warn(Context *c, enum Warning kind, int value);

// Ends JS that runs for longer than the timeout. The ruby thread that waits for V8 calls
// this with |c->mtx| held, so that timeouts don't need another thread.
static void context_enforce_timeout(Context *c)
{
    if (c->wd.active && !c->wd.expired && deadline_exceeded(c->wd.deadline)) {
        engine_api.v8_terminate_watchdog(c->pst);
        c->wd.expired = true;
    }
}

static bool v8_start_watchdog(Context *c)
{
    if (c->timeout <= 0 || c->wd.active) return false;
    pthread_mutex_lock(&c->mtx);
    c->wd.deadline = deadline_ms(c->timeout);
    c->wd.active = true;
    c->wd.expired = false;
    pthread_mutex_unlock(&c->mtx);
    return true;
}

// returns true if the deadline passed
static bool v8_stop_watchdog(Context *c)
{
    bool expired;

    pthread_mutex_lock(&c->mtx);
    expired = c->wd.expired;
    c->wd.active = false;
    pthread_mutex_unlock(&c->mtx);
    if (expired)
        engine_api.v8_cancel_watchdog_termination(c->pst);
    return expired;
}

static void v8_timedwait(Context *c, const uint8_t *p, size_t n,
                         void (*func)(struct State *pst, const uint8_t *p, size_t n))
{
    bool owns_watchdog = v8_start_watchdog(c);
    func(c->pst, p, n);
    if (owns_watchdog)
        v8_stop_watchdog(c);
}

static void v8_timedwait0(Context *c, void (*func)(struct State *pst))
{
    bool owns_watchdog = v8_start_watchdog(c);
    func(c->pst);
    if (owns_watchdog)
        v8_stop_watchdog(c);
}

static void dispatch1(Context *c, const uint8_t *p, size_t n)
{
    uint8_t b;

    assert(n > 0);
    switch (*p) {
    case 'A': return v8_timedwait(c, p+1, n-1, engine_api.v8_attach);
    case 'C': return v8_timedwait(c, p+1, n-1, engine_api.v8_call);
    case 'D': return v8_timedwait(c, p+1, n-1, engine_api.v8_call_await);
    case 'E': return v8_timedwait(c, p+1, n-1, engine_api.v8_eval);
    case 'F': return v8_timedwait(c, p+1, n-1, engine_api.v8_eval_await);
    case 'H': return engine_api.v8_heap_snapshot(c->pst);
    case 'M': return v8_timedwait0(c, engine_api.v8_perform_microtask_checkpoint);
    case 'P': return v8_timedwait0(c, engine_api.v8_pump_message_loop);
    case 'S': return engine_api.v8_heap_stats(c->pst);
    case 'T': return engine_api.v8_snapshot(c->pst, p+1, n-1);
    case 'W': return engine_api.v8_warmup(c->pst, p+1, n-1);
    case 'L':
        b = 0;
        host_v8_reply(c, &b, 1); // doesn't matter what as long as it's not empty
        return engine_api.v8_low_memory_notification(c->pst);
    }
    v8_warn(c, WARN_BAD_REQUEST, *p);
    b = 0;
    host_v8_reply(c, &b, 1); // invalid response, not another callback
}

static void dispatch_buf(Context *c, Buf *req)
{
    Buf local_req;
    int depth;

    // Called with Context.mtx held. Release it while V8 runs so an rb_nogvl
    // UBF can wake the Ruby thread to process interrupts with
    // rb_thread_check_ints(), without forcing termination first. Move the
    // request out first so cancellation cannot free a buffer V8 is reading.
    buf_move(req, &local_req);
    buf_reset(&c->res);
    c->res_ready = 0;
    pthread_mutex_unlock(&c->mtx);
    depth = c->dispatch_depth++;
    if (depth > 0 && depth%50 == 0)
        v8_warn(c, WARN_RECURSION, depth);
    dispatch1(c, local_req.buf, local_req.len);
    c->dispatch_depth--;
    pthread_mutex_lock(&c->mtx);
    buf_reset(&local_req);
    if (!depth)
        buf_reset(&c->v8_req); // no callback is left that could still read it
    c->res_ready = 1; // the caller wakes ruby
}

static void dispatch(Context *c)
{
    dispatch_buf(c, &c->req);
}

// called by v8_thread_init via engine host callback table
static void host_v8_thread_main(Context *c, struct State *pst)
{
    struct timespec deadline;
    bool issued_idle_gc = true;

    c->pst = pst;
    barrier_wait(&c->late_init);
    pthread_mutex_lock(&c->mtx);
    while (!c->quit) {
        if (!c->req.len) {
            if (c->idle_gc > 0 && !issued_idle_gc) {
                deadline = deadline_ms(c->idle_gc);
                wakeup_wait(c, &c->to_v8, &deadline);
                // |res_ready| means that a ruby thread can still access |pst|
                if (deadline_exceeded(deadline) && !c->res_ready) {
                    pthread_mutex_unlock(&c->mtx); // can take long
                    engine_api.v8_low_memory_notification(c->pst);
                    pthread_mutex_lock(&c->mtx);
                    issued_idle_gc = true;
                }
            } else {
                wakeup_wait(c, &c->to_v8, NULL);
            }
            continue; // new request, spurious wakeup or quit signal
        }
        dispatch(c);
        issued_idle_gc = false;
        hand_over(c, &c->to_ruby);
    }
    c->pst = NULL; // the caller frees it next
    pthread_mutex_unlock(&c->mtx);
}

// called from engine via host callback table
static void host_v8_dispatch(Context *c)
{
    pthread_mutex_lock(&c->mtx);
    dispatch_buf(c, &c->v8_req);
    pthread_mutex_unlock(&c->mtx);
    wakeup_send(&c->to_ruby);
}

// Called for a JS -> Ruby callback or a native diagnostic.
static void host_v8_roundtrip(Context *c, const uint8_t **p, size_t *n)
{
    pthread_mutex_lock(&c->mtx);
    // With |res_ready| it's the response to a nested call, which ruby still has to get.
    if (!c->res_ready && is_too_big(&c->res)) {
        static const uint8_t too_big[] = {TOO_BIG};
        buf_reset(&c->res);
        *p = too_big;
        *n = sizeof(too_big);
        pthread_mutex_unlock(&c->mtx);
        return;
    }
    buf_reset(&c->v8_req);
    if (c->res.len)
        c->res_ready = 1;
    hand_over(c, &c->to_ruby);
    while (!c->req.len && !atomic_load(&c->quit))
        wakeup_wait(c, &c->to_v8, NULL);
    if (!c->req.len && atomic_load(&c->quit)) {
        static const uint8_t disposed[] = "edisposed context";
        *p = disposed;
        *n = sizeof(disposed) - 1;
        pthread_mutex_unlock(&c->mtx);
        return;
    }
    buf_reset(&c->res);
    c->res_ready = 0;
    buf_move(&c->req, &c->v8_req);
    *p = c->v8_req.buf;
    *n = c->v8_req.len;
    pthread_mutex_unlock(&c->mtx);
}

// Dispatch threads can't call Ruby. Use the existing callback path so a logger can
// re-enter. Only call this before V8 replies.
static void v8_warn(Context *c, enum Warning kind, int value)
{
    const uint8_t *p;
    size_t n;

    // Re-entering this context from the logger can hit the same failure.
    if (c->warning_active) return;
    c->warning_active = true;

    pthread_mutex_lock(&c->mtx);
    buf_putc(&c->res, 'w');
    buf_putc(&c->res, kind);
    buf_put(&c->res, &value, sizeof(value));
    pthread_mutex_unlock(&c->mtx);
    for (;;) {
        host_v8_roundtrip(c, &p, &n);
        if (*p == 'c' || *p == 'e')
            break;
        host_v8_dispatch(c);
    }
    pthread_mutex_lock(&c->mtx);
    buf_reset(&c->res);
    pthread_mutex_unlock(&c->mtx);
    c->warning_active = false;
}

static void host_v8_reply(Context *c, const uint8_t *p, size_t n)
{
    pthread_mutex_lock(&c->mtx);
    if (!is_too_big(&c->res) && buf_put(&c->res, p, n)) {
        // Never let ruby see half of a response.
        buf_reset(&c->res);
        buf_putc(&c->res, TOO_BIG); // can't fail, the buffer has inline storage
    }
    pthread_mutex_unlock(&c->mtx);
}

// A callback that JS can't call anymore. V8 calls this during garbage collection.
static void host_v8_callback_freed(Context *c, int32_t id)
{
    pthread_mutex_lock(&c->mtx);
    // If this fails, the callback just stays around until the context is disposed.
    if (!buf_put(&c->freed_ids, &id, sizeof(id)))
        atomic_store(&c->has_freed_ids, 1);
    pthread_mutex_unlock(&c->mtx);
}

static void v8_once_init_cb(void)
{
    Buf local_flags;
    int is_single_threaded;

    buf_init(&local_flags);
    pthread_mutex_lock(&flags_mtx);
    if (flags.len) {
        buf_move(&flags, &local_flags);
    } else {
        buf_init(&flags);
    }
    buf_putc(&flags, 1); // marker to indicate platform is initialized
    is_single_threaded = single_threaded;
    pthread_mutex_unlock(&flags_mtx);

    if (is_single_threaded)
        rb_thread_lock_native_thread();

    engine_api.v8_global_init(
        local_flags.len ? (const char *)local_flags.buf : NULL,
        local_flags.len,
        is_single_threaded);
    buf_reset(&local_flags);
}

static void v8_once_init(void)
{
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, v8_once_init_cb);
}

// Called with |c->mtx| held, once V8 has exited. Then ruby doesn't use them either.
static void context_free_buffers(Context *c)
{
    buf_reset(&c->snapshot);
    atomic_store(&c->snapshot_size, 0);
    buf_reset(&c->req);
    buf_reset(&c->res);
    buf_reset(&c->v8_req);
    buf_reset(&c->freed_ids);
    atomic_store(&c->has_freed_ids, 0);
}

static void *v8_thread_start(void *arg)
{
    Context *c;

    c = arg;
    barrier_wait(&c->early_init);
    v8_once_init();
    // returns after host_v8_thread_main did, and has freed |c->pst|
    engine_api.v8_thread_init(c, c->snapshot.buf, c->snapshot.len, c->max_memory, c->options);
    pthread_mutex_lock(&c->mtx);
    context_free_buffers(c);
    if (atomic_load(&c->quit) > 1) {
        context_destroy(c);
        return NULL;
    }
    c->v8_thread_exited = 1;
    wakeup_send(&c->to_ruby); // see context_dispose_do
    pthread_mutex_unlock(&c->mtx); // ruby can free |c| from here on
    return NULL;
}

// Not inlined, because |d| is large and must be gone before the caller waits or
// runs a callback; see clear_stack.
static __attribute__((noinline))
VALUE deserialize1(const uint8_t *p, size_t n, int transcode_latin1)
{
    char err[64];
    DesCtx d;

    DesCtx_init(&d);
    d.transcode_latin1 = transcode_latin1;
    if (des(&err, p, n, &d))
        rb_raise(runtime_error, "%s", err);
    if (*d.err)
        rb_raise(runtime_error, "%s", d.err);
    if (d.tos != d.stack) // should not happen
        rb_raise(runtime_error, "parse stack not empty");
    if (d.tos->a == Qundef)
        rb_raise(runtime_error, "input too short");
    return d.tos->a;
}

// Box even a captured nil, so nil itself can signal a failed conversion.
static VALUE decode_error_value(VALUE bytes)
{
    VALUE value;

    value = deserialize1((const uint8_t *)RSTRING_PTR(bytes), RSTRING_LEN(bytes),
                         /*transcode_latin1*/1);
    RB_GC_GUARD(bytes);
    return rb_ary_new_from_args(1, value);
}

static VALUE omit_error_value(VALUE unused, VALUE error)
{
    return Qnil;
}

static VALUE try_decode_error_value(RB_BLOCK_CALL_FUNC_ARGLIST(unused, bytes))
{
    return rb_rescue(decode_error_value, bytes, omit_error_value, Qnil);
}

// A Ruby conversion hook (e.g. JavaScriptFunction.new) can raise. Rescue it
// without hiding the original JS error or swallowing an asynchronous exception
// from Timeout or Thread#raise. Non-local jumps still unwind through rendezvous1.
static void add_error_value(VALUE response, const uint8_t *p, size_t n)
{
    VALUE e, value, mask = rb_hash_new();

    rb_hash_aset(mask, rb_cObject, rb_id2sym(rb_intern("never")));
    value = rb_block_call(rb_cThread, rb_intern("handle_interrupt"), 1, &mask,
                          try_decode_error_value, rb_str_new((const char *)p, n));
    if (!RB_TYPE_P(value, T_ARRAY)) return;
    e = rb_ary_pop(response);
    if (!RB_TYPE_P(e, T_ARRAY))
        e = rb_ary_new_from_args(2, e, Qnil); // has no stack
    rb_ary_push(e, rb_ary_entry(value, 0));
    rb_ary_push(response, e);
}

static VALUE deserialize(VALUE arg)
{
    struct rendezvous_des *a;
    const uint8_t *p;
    uint32_t size;
    size_t n;
    VALUE r;

    a = (void *)arg;
    p = a->res->buf;
    n = a->res->len;
    if (n <= 1 + sizeof(size) || *p != 'v') // value marker
        return deserialize1(p, n, a->transcode_latin1);
    memcpy(&size, p + 1, sizeof(size));
    p += 1 + sizeof(size);
    n -= 1 + sizeof(size);
    if (size > n)
        rb_raise(runtime_error, "input too short");
    r = deserialize1(p, size, a->transcode_latin1);
    add_error_value(r, p + size, n - size);
    return r;
}

static bool call_is_active(const struct rendezvous_nogvl *a);

// called with GVL held; can raise exception
static VALUE rendezvous_callback_do(VALUE arg)
{
    struct rendezvous_nogvl *a;
    VALUE func, args, r;
    Context *c;
    Buf *b;
    long id;

    a = (void *)arg;
    b = a->res;
    c = a->context;
    assert(b->len > 0);
    assert(*b->buf == 'c');
    args = deserialize1(b->buf+1, b->len-1, /*transcode_latin1*/1); // skip 'c' marker
    buf_reset(b); // free wire buffer before calling ruby (a dropped fiber won't run ensure)
    // That can run ruby code, like JavaScriptFunction.new. If the call ended meanwhile, or
    // another thread disposed the context, the id can be unused or belong to another callback.
    if (atomic_load(&c->quit) || !call_is_active(a))
        return Qnil; // nobody gets this, the call raises an exception
    func = rb_ary_pop(args); // callback id
    if (!RB_INTEGER_TYPE_P(func))
        rb_raise(runtime_error, "bad callback id");
    id = NUM2LONG(func);
    if (id < 0 || id >= RARRAY_LEN(c->procs))
        rb_raise(runtime_error, "bad callback id");
    func = rb_ary_entry(c->procs, id);
    r = rb_funcall2(func, rb_intern("call"), RARRAY_LENINT(args), RARRAY_PTR(args));
    RB_GC_GUARD(args); // a callback that's written in C can use its elements in place
    return r;
}

struct callback_serialize_args
{
    Ser *ser;
    VALUE value;
};

static VALUE callback_serialize(VALUE arg)
{
    struct callback_serialize_args *args;
    args = (void *)arg;
    return INT2FIX(serialize(args->ser, args->value));
}

static VALUE callback_exception_to_s(VALUE exception)
{
    VALUE message;
    message = rb_funcall(exception, rb_intern("to_s"), 0);
    StringValue(message);
    return message;
}

static bool call_is_active(const struct rendezvous_nogvl *a)
{
    return atomic_load(&a->op->context) != NULL && a->op->pid == getpid();
}

static bool exception_catchable_by_js(VALUE exception)
{
    return RB_TYPE_P(exception, T_OBJECT) &&
        (rb_obj_is_kind_of(exception, rb_eStandardError) ||
         rb_obj_is_kind_of(exception, rb_eScriptError) ||
         rb_obj_is_kind_of(exception, rb_eNoMemError) ||
         rb_obj_is_kind_of(exception, rb_eSysStackError));
}

// called after rb_protect caught something; jumps out on interrupts, non-exceptions, or inactive calls
static VALUE callback_exception(struct rendezvous_nogvl *a, int state)
{
    VALUE exception = rb_errinfo();

    if (!call_is_active(a) || !exception_catchable_by_js(exception))
        rb_jump_tag(state);
    rb_set_errinfo(Qnil);
    return exception;
}

static VALUE callback_internal_error(VALUE message)
{
    return rb_exc_new_cstr(internal_error, (const char *)message);
}

static bool is_callback(const Buf *b)
{
    return b->len && (*b->buf == 'c' || *b->buf == 'w');
}

static void log_warning(Buf *b)
{
    VALUE m = rb_const_get(rb_cObject, rb_intern("MiniRacer"));
    VALUE message;
    int value;

    if (b->len < 2)
        rb_raise(internal_error, "bad warning");
    switch (b->buf[1]) {
    case WARN_BAD_REQUEST:
        assert(b->len == 2 + sizeof(value));
        memcpy(&value, b->buf+2, sizeof(value));
        message = rb_sprintf("mini_racer: bad request %02x", value);
        break;
    case WARN_RECURSION:
        assert(b->len == 2 + sizeof(value));
        memcpy(&value, b->buf+2, sizeof(value));
        message = rb_sprintf("mini_racer: deep js->ruby->js recursion, depth=%d", value);
        break;
    case WARN_MESSAGE:
        message = rb_utf8_str_new((const char *)b->buf + 2, b->len - 2);
        break;
    default:
        rb_raise(internal_error, "bad warning type");
    }
    rb_funcall(m, rb_intern("log_warning"), 1, message);
}

// called with GVL held; |mtx| is unlocked
// callback data is in |a->res|, serialized result goes in |a->req|
static void *rendezvous_callback(void *arg)
{
    struct rendezvous_nogvl *a;
    struct callback_serialize_args args;
    const char *err;
    int exc;
    VALUE r;
    Ser s;

    a = arg;
    if (*a->res->buf == 'w') {
        // A warning is not a JS call. Just acknowledge it; jumps unwind directly.
        log_warning(a->res);
        buf_reset(a->res);
        if (call_is_active(a))
            buf_putc(a->req, 'c');
        return NULL;
    }
    r = rb_protect(rendezvous_callback_do, (VALUE)a, &exc);
    if (exc) {
        a->exception = callback_exception(a, exc);
        goto fail;
    }
    if (!call_is_active(a))
        return NULL;
    ser_init1(&s, 'c'); // callback reply
    args.ser = &s;
    args.value = r;
    r = rb_protect(callback_serialize, (VALUE)&args, &exc);
    if (exc) {
        // A Ruby conversion hook, Check_Type(), or stack overflow escaped
        // serialize().  Keep the V8 thread waiting for a reply and turn it
        // into a normal callback exception instead.
        ser_reset(&s);
        a->exception = callback_exception(a, exc);
        goto fail;
    }
    if (!call_is_active(a)) {
        ser_reset(&s);
        return NULL;
    }
    if (NUM2INT(r)) {
        VALUE exception = rb_protect(callback_internal_error,
                                     (VALUE)s.err, &exc);
        ser_reset(&s);
        if (exc) {
            a->exception = callback_exception(a, exc);
            goto fail;
        }
        if (!call_is_active(a))
            return NULL;
        a->exception = exception;
        goto fail;
    }
out:
    buf_move(&s.b, a->req);
    return NULL;
fail:
    r = Qnil;
    if (!NIL_P(a->exception)) {
        r = rb_protect(callback_exception_to_s, a->exception, &exc);
        if (exc) {
            callback_exception(a, exc);
            r = Qnil;
        }
        if (!call_is_active(a))
            rb_exc_raise(a->exception);
    }
    if (!NIL_P(r)) {
        rb_encoding *e = rb_enc_get(r);
        if (e && e != rb_utf8_encoding() && e != rb_usascii_encoding()) {
            VALUE utf8 = rb_protect(str_to_utf8, r, &exc);
            if (!exc) {
                r = utf8;
            } else {
                VALUE cerr = rb_errinfo();
                if (RB_TYPE_P(cerr, T_OBJECT) && rb_obj_is_kind_of(cerr, rb_eEncodingError)) {
                    rb_set_errinfo(Qnil);
                    if (e != rb_ascii8bit_encoding()) {
                        utf8 = rb_protect(str_to_utf8_replace, r, &exc);
                        if (!exc) {
                            r = utf8;
                        } else {
                            cerr = rb_errinfo();
                            if (RB_TYPE_P(cerr, T_OBJECT) && rb_obj_is_kind_of(cerr, rb_eEncodingError)) {
                                rb_set_errinfo(Qnil);
                                r = Qnil;
                            } else {
                                a->exception = callback_exception(a, exc);
                                r = Qnil;
                            }
                        }
                    }
                } else {
                    a->exception = callback_exception(a, exc);
                    r = Qnil;
                }
            }
            if (!call_is_active(a))
                rb_exc_raise(a->exception);
        }
    }
    ser_init0(&s);   // ruby exception pending
    w_byte(&s, 'e'); // send ruby error message to v8 thread
    // V8 strings max out just under 2^29 characters, and >= 2 GiB truncates
    // to a negative int in V8 and aborts; fall back before copying.
    if (NIL_P(r) || RSTRING_LEN(r) > ((1L << 29) - 24)) {
        err = "Ruby exception";
        w(&s, err, strlen(err));
    } else {
        err = RSTRING_PTR(r);
        w(&s, err, RSTRING_LEN(r));
    }
    goto out;
}

static void *single_threaded_runner(void *arg)
{
    struct State *pst;
    Context *c;

    c = arg;
    pthread_mutex_lock(&c->mtx);
    for (;;) {
        while (!c->req.len && atomic_load(&c->quit) < 1)
            wakeup_wait(c, &c->to_v8, NULL);
        if (atomic_load(&c->quit) >= 1)
            break;
        engine_api.v8_single_threaded_enter(c->pst, c, dispatch);
        // Only now, because ruby can fork as soon as it has the response.
        hand_over(c, &c->to_ruby);
    }
    // Not on a ruby thread, because that can be on the stack of a fiber, and V8 expects
    // the stack of the thread.
    pst = c->pst;
    c->pst = NULL;
    pthread_mutex_unlock(&c->mtx);
    if (pst)
        engine_api.v8_single_threaded_dispose(pst);
    pthread_mutex_lock(&c->mtx);
    context_free_buffers(c);
    pthread_mutex_unlock(&c->mtx);
    return NULL;
}

// called with GVL held, so that only one thread does this
static int single_threaded_recover_after_fork(Context *c)
{
    pthread_condattr_t cattr;
    pid_t pid;
    int r;

    pid = getpid();
    if (c->single_threaded_pid == pid)
        return 0;
    if (!c->single_threaded_pid)
        goto out;
    if (c->calls || c->req.len || c->res.len)
        return EBUSY;

    if ((r = pthread_mutex_init(&c->mtx, NULL)))
        return r;
    if ((r = pthread_condattr_init(&cattr)))
        return r;
#ifndef __APPLE__
    pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC);
#endif
    r = wakeup_init(&c->to_v8, &cattr);
    if (!r)
        r = wakeup_init(&c->to_ruby, &cattr);
    if (!r)
        r = pthread_cond_init(&c->calls_cv, &cattr);
    pthread_condattr_destroy(&cattr);
    if (r)
        return r;

    c->single_threaded_thr_started = 0;
out:
    c->single_threaded_pid = pid;
    return 0;
}

// V8's default platform has worker threads, and each context has its own thread.
// They don't exist in a forked child, which can't replace them either. Even the
// locks they left behind can't be touched. Called with GVL held.
static int default_platform_inherited(void)
{
    return default_platform_pid && default_platform_pid != getpid();
}

// Returns why this process can't use |c|, or NULL. Called with GVL held.
static const char *context_fork_error(Context *c)
{
    int r;

    if (default_platform_inherited())
        return "V8 was initialized before fork and can't be used in the child; "
               "call MiniRacer::Platform.set_flags!(:single_threaded) in the parent "
               "before creating any Context or Snapshot";
    r = single_threaded ? single_threaded_recover_after_fork(c) : 0;
    if (r == EBUSY)
        return "the context was in use when the process forked";
    return r ? strerror(r) : NULL;
}

static size_t v8_thread_stack_size(void)
{
    enum {
        MIN_STACK_KIB = 2048, // 2 MiB
        DEFAULT_V8_KIB = 984,
        HEADROOM_KIB = MIN_STACK_KIB - DEFAULT_V8_KIB,
        ALIGN_KIB = 64, // macOS rejects stack sizes that aren't page multiples
    };
    size_t kib;

    pthread_mutex_lock(&flags_mtx);
    kib = v8_stack_size_kib;
    pthread_mutex_unlock(&flags_mtx);
    if (kib <= DEFAULT_V8_KIB)
        return (size_t)MIN_STACK_KIB << 10;
    if (kib > (SIZE_MAX >> 10) - HEADROOM_KIB - (ALIGN_KIB - 1))
        return (SIZE_MAX >> 16) << 16;
    kib += HEADROOM_KIB;
    kib = (kib + ALIGN_KIB - 1) & ~(size_t)(ALIGN_KIB - 1);
    return kib << 10;
}

static int v8_thread_create(pthread_t *thr, void *(*start)(void *), void *arg,
                            int detached, const char **cause)
{
    pthread_attr_t attr;
    int r;

    if (cause)
        *cause = "pthread_attr_init";
    if ((r = pthread_attr_init(&attr)))
        return r;
    // V8 uses almost 1 MiB by default (more than macOS and musl defaults),
    // or more when --stack-size is raised.
    if (cause)
        *cause = "pthread_attr_setstacksize";
    if ((r = pthread_attr_setstacksize(&attr, v8_thread_stack_size()))) {
        pthread_attr_destroy(&attr);
        return r;
    }
    if (detached)
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    if (cause)
        *cause = "pthread_create";
    r = pthread_create(thr, &attr, start, arg);
    pthread_attr_destroy(&attr);
    return r;
}

// called with |mtx| held
static int single_threaded_runner_start(Context *c)
{
    int r;

    if (c->single_threaded_thr_started)
        return 0;
    r = v8_thread_create(&c->single_threaded_thr, single_threaded_runner, c, 0, NULL);
    if (!r)
        c->single_threaded_thr_started = 1;
    return r;
}

// The innermost call that can still continue. Its thread is the only one that can
// use |c|. Called with |c->mtx| held.
static Operation *context_owner(Context *c)
{
    Operation *op;

    for (op = c->calls; op; op = op->outer) {
        if (!op->abandoned)
            return op;
    }
    return NULL;
}

// called with |c->mtx| held
static void context_wake_waiter(Context *c)
{
    if (!c->ending && !context_owner(c))
        pthread_cond_signal(&c->calls_cv);
}

// The call has ended, and its context doesn't refer to it anymore.
// Called with |op->context->mtx| held.
static void operation_detach(Operation *op)
{
    int collected = op->collected;

    op->outer = NULL;
    // Now operation_free doesn't need the lock, so |op| can be gone after this.
    atomic_store(&op->context, NULL);
    if (collected) {
        buf_reset(&op->req);
        free(op);
    }
}

// called with |c->mtx| held
static void context_pop_call(Context *c)
{
    Operation *op = c->calls;

    assert(op != NULL);
    c->calls = op->outer;
    operation_detach(op);
    c->in_callback = c->calls != NULL;
    if (!c->calls && c->stopped) {
        c->stopped = false;
        if (!atomic_load(&c->quit) && c->pst)
            engine_api.v8_cancel_watchdog_termination(c->pst);
    }
    context_wake_waiter(c);
}

// End the innermost V8 call and pop it. Called with |c->mtx| held.
static void context_end_call(Context *c)
{
    // Reply to any pending JS->Ruby callback with an 'e' marker plus message
    // so V8 throws, unwinds, and reaches its normal termination cleanup.
    static const uint8_t terminated[] = "eterminated";
    Operation *op = c->calls;

    if (!op->v8_pending) {
        context_pop_call(c);
        return;
    }
    c->ending = 1;
    if (!atomic_load(&c->quit)) {
        if (c->pst)
            engine_api.v8_terminate_interrupt(c->pst);
        if (c->in_callback) {
            buf_reset(&c->req);
            buf_put(&c->req, terminated, sizeof(terminated) - 1);
        }
        wakeup_send(&c->to_v8);
        while (!atomic_load(&c->quit)) {
            while (!c->res_ready && !atomic_load(&c->quit))
                wakeup_wait(c, &c->to_ruby, NULL);
            if (!c->res_ready)
                break;
            if (c->res.len && !is_callback(&c->res))
                break;
            buf_reset(&c->res);
            c->res_ready = 0;
            buf_reset(&c->req);
            buf_put(&c->req, terminated, sizeof(terminated) - 1);
            wakeup_send(&c->to_v8);
        }
        // Leave |v8_req| alone. If another thread disposed the context, v8 can still
        // be reading it, and has to stay terminated so that the v8 thread exits.
        buf_reset(&c->req);
        buf_reset(&c->res);
        c->res_ready = 0;
        if (!atomic_load(&c->quit) && c->pst)
            engine_api.v8_cancel_interrupt_termination(c->pst);
    }
    c->ending = 0;
    context_pop_call(c);
}

// Whether context_end_abandoned_calls would end a call. Called with |c->mtx| held.
static bool can_end_abandoned_calls(Context *c)
{
    // If |ending| is set, another thread that waits for the context does it.
    return c->calls && !c->ending && !context_owner(c);
}

static void *context_end_abandoned_calls(void *arg)
{
    Context *c = arg;

    pthread_mutex_lock(&c->mtx);
    while (can_end_abandoned_calls(c))
        context_end_call(c);
    pthread_mutex_unlock(&c->mtx);
    return c;
}

// Lets V8 finish the calls that can't continue. Called with GVL held, but releases it. If
// it can't end them all, the caller retries.
static void gate_end_abandoned_calls(void)
{
    Context *c, *next;
    Operation *op;
    bool ready;
    void *p;

    gate_after_fork();
    for (c = gate.abandoned; c; c = next) {
        next = c->next_abandoned;
        pthread_mutex_lock(&c->mtx);
        ready = can_end_abandoned_calls(c);
        for (op = c->calls; op && !op->abandoned; op = op->outer)
            /*empty*/;
        pthread_mutex_unlock(&c->mtx);
        if (!op)
            gate_remove_abandoned(c);
        if (!ready)
            continue;
        // It stays in the list, so that no other thread forks meanwhile. But another
        // thread can drop the last reference to the context, and run the GC.
        c->pins++;
        // Doesn't run the function if there's a pending interrupt. The other functions
        // that release the GVL would raise it here.
        p = rb_nogvl(context_end_abandoned_calls, c, NULL, NULL, RB_NOGVL_INTR_FAIL);
        if (!--c->pins && c->free_when_unpinned)
            context_free(c);
        if (!p)
            return;
        next = gate.abandoned; // can be different now
    }
}

// Called with |c->mtx| held. Returns EINTR after a while if it has to wait, so that
// the caller can call gate_check_threads.
static int context_begin_call(Context *c, struct rendezvous_nogvl *a)
{
    struct timespec deadline;
    Operation *owner;
    int r = 0;

    deadline = deadline_ms(100);
    for (;;) {
        if (atomic_load(&c->quit))
            return ECANCELED;
        if (atomic_load(&a->interrupted))
            return EINTR;
        owner = context_owner(c);
        if (owner ? owner->thread != a->op->thread : c->ending) {
            if (r == ETIMEDOUT)
                return EINTR;
            r = pthread_cond_timedwait(&c->calls_cv, &c->mtx, &deadline);
            continue;
        }
        if (owner == c->calls)
            break;
        context_end_call(c); // it's abandoned
    }
    if (owner && !c->in_callback)
        return RENDEZVOUS_BUSY;
    a->op->outer = c->calls;
    a->op->v8_pending = 0;
    c->calls = a->op;
    atomic_store(&a->op->context, c);
    c->in_callback = 0;
    return 0;
}

static VALUE source_map_commit_do(VALUE arg)
{
    struct source_map_args *sm = (void *)arg;
    return rb_funcall(sm->maps, rb_intern("commit"), 2, sm->name, sm->key);
}

static void *rendezvous_source_map_commit(void *arg)
{
    struct rendezvous_nogvl *a = arg;
    int state;

    a->source_maps->committed = 1;
    if (!call_is_active(a) || atomic_load(&a->context->quit))
        return NULL;
    rb_protect(source_map_commit_do, (VALUE)a->source_maps, &state);
    if (state)
        a->gvl_jump_tag = state;
    return NULL;
}

static VALUE source_map_snapshot_do(VALUE arg)
{
    struct source_map_args *sm = (void *)arg;
    if (!NIL_P(sm->name))
        return rb_funcall(sm->maps, rb_intern("snapshot"), 2, sm->name, sm->key);
    return rb_funcall(sm->maps, rb_intern("snapshot"), 0);
}

static void *rendezvous_source_map_snapshot(void *arg)
{
    struct rendezvous_nogvl *a = arg;
    int state;
    VALUE snap;

    if (!call_is_active(a))
        return NULL;
    snap = rb_protect(source_map_snapshot_do, (VALUE)a->source_maps, &state);
    if (state)
        a->gvl_jump_tag = state;
    else
        a->source_maps->snapshot = snap;
    return NULL;
}

// Waits until V8 needs this ruby thread, or it's time to look at the timeout. Can return
// early. Called with |c->mtx| held.
static void context_wait_for_v8(Context *c)
{
    struct timespec deadline;

    if (c->timeout <= 0) {
        wakeup_wait(c, &c->to_ruby, NULL);
        return;
    }
    if (c->wd.active && !c->wd.expired)
        deadline = c->wd.deadline;
    else // V8 sets a later one if it's about to run JS
        deadline = deadline_ms(c->timeout);
    wakeup_wait(c, &c->to_ruby, &deadline);
    context_enforce_timeout(c);
}

static inline void *rendezvous_nogvl(void *arg)
{
    struct rendezvous_nogvl *a = arg;
    Context *c = a->context;
    int r;

next:
    pthread_mutex_lock(&c->mtx);
    if (!a->started) {
        if ((r = context_begin_call(c, a))) {
            pthread_mutex_unlock(&c->mtx);
            if (r != EINTR) {
                buf_reset(a->req);
                a->finished = 1;
            }
            return (void *)(intptr_t)r;
        }
        a->started = 1;
    } else if (atomic_load(&a->op->context) != c) {
        // Resumed after a trap yielded out of this call and an outer callback ended it.
        pthread_mutex_unlock(&c->mtx);
        buf_reset(a->req);
        a->finished = 1;
        return (void *)(intptr_t)RENDEZVOUS_CALL_ENDED;
    } else {
        while (c->calls != a->op)
            context_end_call(c);
        c->in_callback = 0;
    }

    if (atomic_load(&c->quit)) {
        buf_reset(a->req);
        context_pop_call(c);
        pthread_mutex_unlock(&c->mtx);
        a->finished = 1;
        return (void *)(intptr_t)ECANCELED;
    }
    if (a->source_maps && !NIL_P(a->source_maps->maps) &&
        !NIL_P(a->source_maps->name) && !a->source_maps->committed) {
        // Commit source map changes only after this call owns the context so
        // waiting threads cannot overwrite maps used by an in-flight eval.
        pthread_mutex_unlock(&c->mtx);
        rb_thread_call_with_gvl(rendezvous_source_map_commit, a);
        if (a->op->pid != getpid()) {
            buf_reset(a->req);
            a->finished = 1;
            return (void *)(intptr_t)RENDEZVOUS_FORKED;
        }
        pthread_mutex_lock(&c->mtx);
        if (atomic_load(&a->op->context) != c) {
            buf_reset(a->req);
            pthread_mutex_unlock(&c->mtx);
            a->finished = 1;
            return (void *)(intptr_t)RENDEZVOUS_CALL_ENDED;
        }
        if (a->gvl_jump_tag) {
            buf_reset(a->req);
            context_pop_call(c);
            pthread_mutex_unlock(&c->mtx);
            a->finished = 1;
            return (void *)(intptr_t)RENDEZVOUS_GVL_JUMP;
        }
        if (atomic_load(&c->quit)) {
            buf_reset(a->req);
            context_pop_call(c);
            pthread_mutex_unlock(&c->mtx);
            a->finished = 1;
            return (void *)(intptr_t)ECANCELED;
        }
    }
    // It can have passed during a callback or signal handler. JS must not continue then.
    context_enforce_timeout(c);
    if (a->req->len) {
        assert(c->req.len == 0);
        assert(!c->res_ready);
        buf_move(a->req, &c->req); // v8 thread takes ownership of req
        if (single_threaded) {
            r = single_threaded_runner_start(c);
            if (r) {
                buf_move(&c->req, a->req);
                context_pop_call(c);
                pthread_mutex_unlock(&c->mtx);
                a->finished = 1;
                return (void *)(intptr_t)r;
            }
        }
        if (a->attach_id >= 0)
            atomic_store(&a->op->attach_sent, 1);
        a->op->v8_pending = 1;
        hand_over(c, &c->to_v8);
    }
    while (!c->res_ready && !atomic_load(&a->interrupted) && !atomic_load(&c->quit))
        context_wait_for_v8(c);
    if (!c->res_ready && atomic_load(&a->interrupted)) {
        pthread_mutex_unlock(&c->mtx);
        return (void *)(intptr_t)EINTR;
    }
    if (atomic_load(&c->quit)) { // the response can be from interrupted JS
        buf_reset(a->req);
        context_pop_call(c);
        pthread_mutex_unlock(&c->mtx);
        a->finished = 1;
        return (void *)(intptr_t)ECANCELED;
    }
    buf_move(&c->res, a->res);
    c->res_ready = 0;
    if (is_callback(a->res)) {
        c->in_callback = 1;
        pthread_mutex_unlock(&c->mtx);
        rb_thread_call_with_gvl(rendezvous_callback, a);
        buf_reset(a->res);
        if (a->op->pid != getpid()) {
            buf_reset(a->req);
            a->finished = 1;
            return (void *)(intptr_t)RENDEZVOUS_FORKED;
        }
        if (atomic_load(&a->op->context) != c) {
            buf_reset(a->req);
            a->finished = 1;
            return (void *)(intptr_t)RENDEZVOUS_CALL_ENDED;
        }
        goto next;
    }
    a->op->v8_pending = 0;
    if (a->source_maps && !NIL_P(a->source_maps->maps) &&
        !is_too_big(a->res) && !(a->res->len == 1 && *a->res->buf == 'e')) {
        // Capture an immutable snapshot before releasing c->calls so a waiting
        // eval or dispose cannot mutate @source_maps before error resolution.
        pthread_mutex_unlock(&c->mtx);
        rb_thread_call_with_gvl(rendezvous_source_map_snapshot, a);
        if (a->op->pid != getpid()) {
            buf_reset(a->res);
            a->finished = 1;
            return (void *)(intptr_t)RENDEZVOUS_FORKED;
        }
        pthread_mutex_lock(&c->mtx);
        if (atomic_load(&a->op->context) != c) {
            buf_reset(a->res);
            pthread_mutex_unlock(&c->mtx);
            a->finished = 1;
            return (void *)(intptr_t)RENDEZVOUS_CALL_ENDED;
        }
        if (a->gvl_jump_tag) {
            buf_reset(a->res);
            context_pop_call(c);
            pthread_mutex_unlock(&c->mtx);
            a->finished = 1;
            return (void *)(intptr_t)RENDEZVOUS_GVL_JUMP;
        }
    }
    context_pop_call(c);
    pthread_mutex_unlock(&c->mtx);
    a->finished = 1;
    return NULL;
}

static void rendezvous_ubf(void *arg)
{
    struct rendezvous_nogvl *a = arg;
    Context *c = a->context;

    // without the lock, the wakeup gets lost if the thread is about to wait
    pthread_mutex_lock(&c->mtx);
    atomic_store(&a->interrupted, 1);
    wakeup_send(&c->to_ruby);
    // Wake all of them, because context_wake_waiter can have picked this thread.
    pthread_cond_broadcast(&c->calls_cv);
    pthread_mutex_unlock(&c->mtx);
}

static void *rendezvous_cancel_nogvl(void *arg)
{
    struct rendezvous_nogvl *a = arg;
    Context *c = a->context;

    if (!call_is_active(a))
        return NULL; // a signal handler forked
    pthread_mutex_lock(&c->mtx);
    while (atomic_load(&a->op->context) == c)
        context_end_call(c);
    pthread_mutex_unlock(&c->mtx);
    buf_reset(a->req);
    return NULL;
}

// Claim the context before releasing the GVL when it is immediately available,
// so a concurrent Context#stop sees the call as soon as Ruby has entered it,
// even before the nogvl thread acquires |c->mtx| or wakes V8.
static void context_try_begin_call(Context *c, struct rendezvous_nogvl *a)
{
    Operation *owner;

    pthread_mutex_lock(&c->mtx);
    if (!atomic_load(&c->quit) && !c->ending) {
        owner = context_owner(c);
        if (owner == c->calls &&
            (!owner || (owner->thread == a->op->thread && c->in_callback))) {
            a->op->outer = c->calls;
            a->op->v8_pending = 0;
            c->calls = a->op;
            atomic_store(&a->op->context, c);
            c->in_callback = 0;
            a->started = 1;
        }
    }
    pthread_mutex_unlock(&c->mtx);
}

static VALUE rendezvous_no_des_body1(VALUE arg)
{
    struct rendezvous_nogvl *a = (void *)arg;
    const char *err;
    void *r;

    a->op = operation_new(&a->op_holder);
    buf_move(a->req, &a->op->req);
    a->req = &a->op->req;
    if (a->attach_id >= 0)
        operation_track_attach(a->op, a->context, a->attach_id);
    gate_enter(a->op, /*ends_others*/0);
    if ((err = context_fork_error(a->context)))
        rb_raise(fork_error, "%s", err);
    context_try_begin_call(a->context, a);
    for (;;) {
        // Let the UBF wake this wait without deciding why Ruby interrupted it.
        // Back under the GVL, rb_thread_check_ints() runs signal traps and
        // raises real asynchronous exceptions (Timeout, Thread#raise, kill).
        atomic_store(&a->interrupted, 0);
        r = rb_nogvl(rendezvous_nogvl, a, rendezvous_ubf, a, RB_NOGVL_INTR_FAIL);
        if (a->finished || (r && (int)(intptr_t)r != EINTR)) {
            if (a->gvl_jump_tag)
                rb_jump_tag(a->gvl_jump_tag);
            return LONG2NUM((long)(intptr_t)r);
        }
        rb_thread_check_ints();
        if (a->op->pid != getpid())
            return LONG2NUM(RENDEZVOUS_FORKED);
        if (!a->started) {
            gate_check_threads();
            if (a->op->pid != getpid())
                return LONG2NUM(RENDEZVOUS_FORKED);
        }
    }
}

static VALUE source_maps_release_do(VALUE arg)
{
    struct source_map_args *sm = (void *)arg;
    VALUE snap = sm->snapshot;

    sm->snapshot = Qnil;
    rb_funcall(sm->maps, rb_intern("release_snapshot"), 1, snap);
    return Qnil;
}

static void source_maps_release(struct source_map_args *sm)
{
    if (sm && !NIL_P(sm->maps) && !NIL_P(sm->snapshot))
        source_maps_release_do((VALUE)sm);
}

static void source_maps_release_protect(struct source_map_args *sm)
{
    if (sm && !NIL_P(sm->maps) && !NIL_P(sm->snapshot)) {
        VALUE errinfo = rb_errinfo();
        int state;

        rb_protect(source_maps_release_do, (VALUE)sm, &state);
        if (state)
            rb_set_errinfo(errinfo);
    }
}

static VALUE rendezvous_no_des_body(VALUE arg)
{
    struct rendezvous_nogvl *a = (void *)arg;
    VALUE rv;
    int state;

    rv = rb_protect(rendezvous_no_des_body1, arg, &state);
    if (state) {
        buf_reset(a->res);
        a->killed = rb_errinfo() == INT2FIX(state);
        source_maps_release_protect(a->source_maps);
        rb_jump_tag(state);
    }
    return rv;
}

static VALUE rendezvous_cancel(VALUE arg)
{
    rb_nogvl(rendezvous_cancel_nogvl, (void *)arg, NULL, NULL, 0);
    return Qnil;
}

static VALUE jump(VALUE state)
{
    rb_jump_tag((int)state);
    return Qnil;
}

static void context_free_proc(Context *c, long id);
static void context_collect_procs(Context *c);

static VALUE rendezvous_no_des_ensure(VALUE arg)
{
    struct rendezvous_nogvl *a = (void *)arg;
    int state, jump_tag = 0;

    // rb_nogvl raises pending interrupts before it calls the function. Retry
    // until it did, or our call stays on |c->calls|, and then continue the last one.
    while (a->started && call_is_active(a)) {
        rb_protect(rendezvous_cancel, arg, &state);
        if (!state)
            continue;
        if (a->killed) {
            rb_set_errinfo(Qnil); // nothing left that it could interrupt; rb_ensure goes on with the kill
        } else if (rb_errinfo() == INT2FIX(state)) {
            a->killed = 1;
            // only rb_ensure can restore a kill, so let it finish the cleanup
            rb_ensure(jump, (VALUE)state, rendezvous_no_des_ensure, arg);
        } else {
            jump_tag = state; // the last one wins, like in a ruby ensure block
        }
    }
    if (!a->op) {
        buf_reset(a->req);
        if (a->attach_id >= 0) {
            context_free_proc(a->context, a->attach_id);
            a->attach_id = -1;
        }
    } else {
        operation_finish(&a->op_holder);
        if (a->attach_id >= 0 && !default_platform_inherited() &&
            (!single_threaded || a->context->single_threaded_pid == getpid()))
            context_collect_procs(a->context);
    }
    if (jump_tag)
        rb_jump_tag(jump_tag);
    return Qnil;
}

static VALUE rendezvous_no_des_ex(Context *c, Buf *req, Buf *res, int32_t attach_id,
                                  struct source_map_args *source_maps)
{
    const char *err;
    int r;
    VALUE rv;
    struct rendezvous_nogvl a;

    if (!c->initialized) {
        buf_reset(req);
        if (attach_id >= 0)
            context_free_proc(c, attach_id);
        rb_raise(mini_racer_error, "uninitialized context");
    }
    if (atomic_load(&c->quit)) {
        buf_reset(req);
        if (attach_id >= 0)
            context_free_proc(c, attach_id);
        rb_raise(context_disposed_error, "disposed context");
    }
    buf_init(res);
    a.context = c;
    a.req = req;
    a.res = res;
    atomic_init(&a.interrupted, 0);
    a.started = 0;
    a.finished = 0;
    a.killed = 0;
    a.gvl_jump_tag = 0;
    a.attach_id = attach_id;
    a.op = NULL;
    a.op_holder = Qnil;
    a.exception = Qnil;
    a.source_maps = source_maps;
    rv = rb_ensure(rendezvous_no_des_body, (VALUE)&a,
                   rendezvous_no_des_ensure, (VALUE)&a);
    RB_GC_GUARD(a.op_holder);
    r = NUM2INT(rv);
    if (r != RENDEZVOUS_FORKED)
        context_collect_procs(c);
    if (r)
        source_maps_release_protect(source_maps);
    if (r == ECANCELED)
        rb_raise(context_disposed_error, "disposed context");
    if (r == RENDEZVOUS_BUSY)
        rb_raise(runtime_error, "context is busy running JavaScript");
    if (r == RENDEZVOUS_CALL_ENDED)
        rb_raise(runtime_error, "call ended because the callback it was made from returned first");
    if (r == RENDEZVOUS_FORKED) {
        err = context_fork_error(c);
        rb_raise(fork_error, "%s",
                 err ? err : "the context was in use when the process forked");
    }
    if (r)
        rb_raise(runtime_error, "single-threaded runner: %s", strerror(r));
    return a.exception;
}

static VALUE rendezvous_no_des(Context *c, Buf *req, Buf *res, int32_t attach_id)
{
    return rendezvous_no_des_ex(c, req, res, attach_id, NULL);
}

static void check_response_size(Buf *res)
{
    if (!is_too_big(res))
        return;
    buf_reset(res);
    rb_raise(internal_error, "response is too big or out of memory");
}

// send request to & receive reply from v8 thread; takes ownership of |req|
// can raise exceptions and longjmp away but won't leak |req|
static VALUE rendezvous_ex(Context *c, Buf *req, int transcode_latin1, int32_t attach_id,
                           struct source_map_args *source_maps)
{
    VALUE r;
    Buf res = {0}; // clears what functions left here since clear_stack
    int exc;

    r = rendezvous_no_des_ex(c, req, &res, attach_id, source_maps); // takes ownership of |req|
    if (is_too_big(&res)) {
        buf_reset(&res);
        source_maps_release_protect(source_maps);
        rb_raise(internal_error, "response is too big or out of memory");
    }
    // if js land didn't handle exception from ruby callback, re-raise it now
    if (res.len == 1 && *res.buf == 'e') {
        buf_reset(&res);
        source_maps_release_protect(source_maps);
        if (NIL_P(r))
            rb_raise(context_disposed_error, "disposed context");
        rb_exc_raise(r);
    }
    r = rb_protect(deserialize,
                   (VALUE)&(struct rendezvous_des){&res, transcode_latin1}, &exc);
    buf_reset(&res);
    // Thread#kill and throw are not exception objects. Propagate the original
    // Ruby jump after releasing the wire buffer, including for ordinary raises.
    if (exc) {
        source_maps_release_protect(source_maps);
        rb_jump_tag(exc);
    }
    return r;
}

static VALUE rendezvous1(Context *c, Buf *req, int transcode_latin1)
{
    return rendezvous_ex(c, req, transcode_latin1, -1, NULL);
}

static VALUE rendezvous(Context *c, Buf *req)
{
    return rendezvous1(c, req, /*transcode_latin1*/1);
}

static void check_response_type(VALUE v, int type)
{
    if (!RB_TYPE_P(v, type))
        rb_raise(internal_error, "unexpected response");
}

struct runtime_error_new_args
{
    VALUE klass;
    VALUE args[3];
    int argc;
};

static VALUE runtime_error_new_do(VALUE arg)
{
    struct runtime_error_new_args *a = (void *)arg;
    return rb_class_new_instance(a->argc, a->args, a->klass);
}

static void raise_exception_with_message(VALUE klass, VALUE e, struct source_map_args *sm)
{
    long n;
    VALUE exc, message, stack = Qnil, value = Qundef;
    VALUE source_maps = sm ? sm->snapshot : Qnil;

    if (RB_TYPE_P(e, T_ARRAY)) {
        if (RARRAY_LEN(e) > 2) // see add_error_value
            value = rb_ary_entry(e, 2);
        stack = rb_ary_entry(e, 1);
        e = rb_ary_entry(e, 0);
    }
    if (NIL_P(e)) {
        source_maps_release(sm);
        return;
    }
    e = StringValue(e);
    n = RSTRING_LEN(e);
    if (n == 0 || RSTRING_PTR(e)[0] == NO_ERROR) {
        source_maps_release(sm);
        return;
    }
    message = rb_str_subseq(e, 1, n - 1);
    if (klass == runtime_error && !NIL_P(stack)) {
        struct runtime_error_new_args a = {
            klass,
            {message, stack, source_maps},
            NIL_P(source_maps) ? 2 : 3,
        };
        int state;

        exc = rb_protect(runtime_error_new_do, (VALUE)&a, &state);
        if (state) {
            source_maps_release_protect(sm);
            rb_jump_tag(state);
        }
    } else {
        // SnapshotError retains its existing combined message/stack format.
        if (!NIL_P(stack) && RSTRING_LEN(stack)) {
            rb_str_cat_cstr(message, "\n");
            rb_str_append(message, stack);
        }
        exc = rb_exc_new_str(klass, message);
    }
    source_maps_release(sm);
    if (value != Qundef)
        rb_iv_set(exc, "@error_value", value);
    rb_exc_raise(exc);
}

static void handle_exception(VALUE e, struct source_map_args *sm)
{
    const char *s;
    VALUE klass, message;
    long n;

    if (NIL_P(e)) {
        source_maps_release(sm);
        return;
    }
    message = RB_TYPE_P(e, T_ARRAY) ? rb_ary_entry(e, 0) : e;
    message = StringValue(message);
    n = RSTRING_LEN(message);
    if (n == 0) {
        source_maps_release(sm);
        return;
    }
    s = RSTRING_PTR(message);
    switch ((unsigned char)*s) {
    case NO_ERROR:
        source_maps_release(sm);
        return;
    case INTERNAL_ERROR:
        klass = internal_error;
        break;
    case MEMORY_ERROR:
        klass = memory_error;
        break;
    case PARSE_ERROR:
        klass = parse_error;
        break;
    case RUNTIME_ERROR:
        klass = runtime_error;
        break;
    case TERMINATED_ERROR:
        klass = terminated_error;
        break;
    default:
        source_maps_release(sm);
        rb_raise(internal_error, "bad error class %02x", (unsigned char)*s);
    }
    raise_exception_with_message(klass, e, sm);
}

static VALUE context_alloc(VALUE klass)
{
    pthread_condattr_t cattr;
    const char *cause;
    VALUE procs, self;
    Context *c;
    int r;

    ensure_engine_loaded();
    // Safe to lazy init because we hold the GVL
    if (NIL_P(binary_class)) {
        VALUE m = rb_const_get(rb_cObject, rb_intern("MiniRacer"));
        if (Qtrue == rb_funcall(m, rb_intern("const_defined?"), 1, rb_str_new_cstr("Binary")))
            binary_class = rb_const_get(m, rb_intern("Binary"));
    }
    // Don't use ruby_xmalloc: the v8 thread frees |c|. At process exit that can
    // happen after the main thread freed the ruby vm, which ruby_xfree uses.
    c = calloc(1, sizeof(*c));
    if (!c)
        rb_memerror();
    procs = rb_ary_new();
    c->procs = procs;
    c->free_proc = -1;
    buf_init(&c->freed_ids);
    buf_init(&c->snapshot);
    buf_init(&c->req);
    buf_init(&c->res);
    buf_init(&c->v8_req);
    cause = "pthread_condattr_init";
    if ((r = pthread_condattr_init(&cattr)))
        goto fail0;
#ifndef __APPLE__
    pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC);
#endif
    cause = "pthread_mutex_init";
    if ((r = pthread_mutex_init(&c->mtx, NULL)))
        goto fail1;
    cause = "pthread_cond_init";
    if ((r = wakeup_init(&c->to_v8, &cattr)))
        goto fail2;
    cause = "pthread_cond_init";
    if ((r = wakeup_init(&c->to_ruby, &cattr)))
        goto fail3;
    cause = "pthread_cond_init";
    if ((r = pthread_cond_init(&c->calls_cv, &cattr)))
        goto fail4;
    cause = "barrier_init";
    if ((r = barrier_init(&c->early_init, 2)))
        goto fail5;
    cause = "barrier_init";
    if ((r = barrier_init(&c->late_init, 2)))
        goto fail6;
    pthread_condattr_destroy(&cattr);
    self = TypedData_Wrap_Struct(klass, &context_type, c);
    RB_GC_GUARD(procs); // allocating |self| can run the gc, which can't see |c| yet
    return self;
fail6:
    barrier_destroy(&c->early_init);
fail5:
    pthread_cond_destroy(&c->calls_cv);
fail4:
    pthread_cond_destroy(&c->to_ruby.cv);
fail3:
    pthread_cond_destroy(&c->to_v8.cv);
fail2:
    pthread_mutex_destroy(&c->mtx);
fail1:
    pthread_condattr_destroy(&cattr);
fail0:
    free(c);
    rb_raise(runtime_error, "%s: %s", cause, strerror(r));
    return Qnil; // pacify compiler
}

// Called with |c->mtx| held when |c| is being freed.
static void context_clear_calls(Context *c)
{
    Operation *op, *outer;

    if (c->calls && c->pst)
        engine_api.v8_terminate_execution(c->pst);
    for (op = c->calls; op; op = outer) {
        outer = op->outer;
        operation_detach(op);
    }
    c->calls = NULL;
    c->in_callback = 0;
    c->stopped = false;
}

static void *context_free_do(void *arg)
{
    Context *c;

    c = arg;
    if (single_threaded && single_threaded_recover_after_fork(c)) {
        // The child forked while this inherited context was not idle. There is
        // no live runner thread to join and the inherited V8/pthread state is
        // not safe to tear down. A finalizer must not hang here; let the OS
        // reclaim the abandoned V8 state when the child exits.
        context_abandon(c);
        return NULL;
    }
    pthread_mutex_lock(&c->mtx);
    context_clear_calls(c);
    if (c->single_threaded_thr_started) {
        atomic_store(&c->quit, 2);
        wakeup_send(&c->to_v8);
        pthread_mutex_unlock(&c->mtx);
        pthread_join(c->single_threaded_thr, NULL);
    } else {
        pthread_mutex_unlock(&c->mtx);
    }
    if (c->pst) // else the thread did it
        engine_api.v8_single_threaded_dispose(c->pst);
    pthread_mutex_lock(&c->mtx);
    context_destroy(c);
    return NULL;
}

static void context_free(void *arg)
{
    Context *c;

    c = arg;
    if (c->pins) {
        c->free_when_unpinned = 1;
        return;
    }
    while (c->pending_attaches) {
        Operation *op = c->pending_attaches;
        c->pending_attaches = op->next_attach;
        op->attach_context = NULL;
        op->next_attach = NULL;
    }
    gate_remove_abandoned(c);
    if (!c->initialized) {
        pthread_mutex_lock(&c->mtx);
        context_destroy(c);
        return;
    }
    if (default_platform_inherited()) {
        context_abandon(c);
    } else if (single_threaded) {
        // Free synchronously. A detached cleanup thread can race normal Ruby
        // process shutdown and trip glibc malloc corruption checks while V8 is
        // tearing down single-threaded contexts.
        context_free_do(c);
    } else {
        pthread_mutex_lock(&c->mtx);
        context_clear_calls(c);
        atomic_store(&c->quit, 2);
        if (c->v8_thread_exited) {
            context_destroy(c);
        } else {
            wakeup_send(&c->to_v8); // the v8 thread frees it
            pthread_mutex_unlock(&c->mtx);
        }
    }
}

static void context_abandon(Context *c)
{
    buf_reset(&c->snapshot);
    buf_reset(&c->req);
    buf_reset(&c->res);
    buf_reset(&c->v8_req);
    buf_reset(&c->freed_ids);
    free(c);
}

// can run on the v8 thread, don't call into ruby; see also context_alloc
static void context_destroy(Context *c)
{
    pthread_mutex_unlock(&c->mtx);
    pthread_mutex_destroy(&c->mtx);
    pthread_cond_destroy(&c->to_v8.cv);
    pthread_cond_destroy(&c->to_ruby.cv);
    pthread_cond_destroy(&c->calls_cv);
    barrier_destroy(&c->early_init);
    barrier_destroy(&c->late_init);
    buf_reset(&c->snapshot);
    buf_reset(&c->req);
    buf_reset(&c->res);
    buf_reset(&c->v8_req);
    buf_reset(&c->freed_ids);
    free(c);
}

static void context_mark(void *arg)
{
    Context *c;

    c = arg;
    rb_gc_mark(c->procs);
}

static size_t context_size(const void *arg)
{
    const Context *c = arg;
    return sizeof(*c) + atomic_load(&((Context *)c)->snapshot_size);
}

// Ruby scans the C stack for references, even the parts that functions reserve but
// don't write to. A pointer that an earlier call left there can keep the fiber alive
// that this thread is going to wait for, and then it never stops waiting.
//
// So the methods that can wait for another thread's call do this first, and then call
// a function that isn't inlined. That's a tail call, so its stack frame takes the place
// of |buf|. The compiler doesn't do that if it sees that the result is a constant, or
// without optimization, or with -fsanitize=address.
static inline __attribute__((always_inline)) void clear_stack(void)
{
    volatile uintptr_t buf[513]; // odd, or the compiler leaves a gap above it
    size_t i;

    for (i = 0; i < countof(buf); i++)
        buf[i] = 0;
}

// Raises if |s| has an error, because V8 can't read a request that is incomplete.
static void check_request(Ser *s)
{
    if (!*s->err)
        return;
    ser_reset(s);
    rb_raise(runtime_error, "%s", s->err);
}

// Called with GVL held.
static void context_free_proc(Context *c, long id)
{
    if (id < 0 || id >= RARRAY_LEN(c->procs))
        return; // disposed
    rb_ary_store(c->procs, id, LONG2FIX(c->free_proc));
    c->free_proc = id;
}

// Lets go of callbacks that V8 garbage collected. Called with GVL held.
static void context_collect_procs(Context *c)
{
    int32_t id;
    Buf ids;
    uint32_t i;

    if (!atomic_load(&c->has_freed_ids))
        return;
    pthread_mutex_lock(&c->mtx);
    atomic_store(&c->has_freed_ids, 0);
    buf_move(&c->freed_ids, &ids);
    pthread_mutex_unlock(&c->mtx);
    for (i = 0; i < ids.len; i += sizeof(id)) {
        memcpy(&id, &ids.buf[i], sizeof(id));
        context_free_proc(c, id);
    }
    buf_reset(&ids);
}

static long context_add_proc(Context *c, VALUE proc)
{
    long id;

    if ((id = c->free_proc) >= 0) {
        c->free_proc = FIX2LONG(rb_ary_entry(c->procs, id));
        rb_ary_store(c->procs, id, proc);
        return id;
    }
    id = RARRAY_LEN(c->procs);
    if (id > INT32_MAX)
        rb_raise(runtime_error, "too many callbacks");
    rb_ary_push(c->procs, proc);
    return id;
}

static __attribute__((noinline))
VALUE context_attach1(VALUE self, VALUE name, VALUE proc)
{
    const char *err;
    Context *c;
    VALUE e, r = Qnil;
    Ser s;
    int32_t id = 0;

    TypedData_Get_Struct(self, Context, &context_type, c);
    if (!c->initialized)
        rb_raise(mini_racer_error, "uninitialized context");
    if (atomic_load(&c->quit))
        rb_raise(context_disposed_error, "disposed context");
    if ((err = context_fork_error(c)))
        rb_raise(fork_error, "%s", err);
    Check_Type(name, T_STRING);
    struct source_map_args sm = {
        rb_ivar_get(self, rb_intern("@source_maps")),
        Qnil, Qnil, Qnil, 0,
    };
    // Serialize name before reserving a callback id so any transcoding error
    // or async jump cannot leak the proc slot in c->procs.
    // request is (A)ttach, native-endian id, name
    ser_init0(&s);
    w_byte(&s, 'A');
    w(&s, &id, sizeof(id)); // patched below once name serialization succeeds
    ser_header(&s);
    add_string(&s, name);
    check_request(&s);
    context_collect_procs(c);
    id = (int32_t)context_add_proc(c, proc);
    memcpy(s.b.buf + 1, &id, sizeof(id));
    // response is an exception or undefined; rendezvous_ex owns |s.b| and |id| until sent
    e = rendezvous_ex(c, &s.b, /*transcode_latin1*/1, id, &sm);
    handle_exception(e, &sm);
    RB_GC_GUARD(sm.maps);
    RB_GC_GUARD(sm.snapshot);
    return RB_GC_GUARD(r); // not a constant; see clear_stack
}

static VALUE context_attach(VALUE self, VALUE name, VALUE proc)
{
    clear_stack();
    return context_attach1(self, name, proc);
}

struct context_dispose_arg
{
    Context *c;
    Operation *op;
};

static void *context_dispose_do(void *arg)
{
    struct context_dispose_arg *a = arg;
    Context *c = a->c;
    Operation *owner;
    int r;

    if (a->op->pid != getpid())
        return (void *)(intptr_t)EBUSY; // a signal handler forked
    pthread_mutex_lock(&c->mtx);
    // If this thread owns an active call, V8 can't stop before that callback returns.
    owner = context_owner(c);
    if (owner && owner->thread == a->op->thread) {
        pthread_mutex_unlock(&c->mtx);
        return (void *)(intptr_t)EBUSY;
    }
    if (!atomic_load(&c->quit)) { // else another thread got here first
        // Only that thread can free |c->pst|. If it can't start, ruby can try again later.
        if (single_threaded && c->pst && (r = single_threaded_runner_start(c))) {
            pthread_mutex_unlock(&c->mtx);
            return (void *)(intptr_t)r;
        }
        atomic_store(&c->quit, 1);
        if (c->pst)
            engine_api.v8_terminate_execution(c->pst);
        wakeup_send(&c->to_v8); // both sides can be waiting
        wakeup_send(&c->to_ruby);
        pthread_cond_broadcast(&c->calls_cv);
        if (c->single_threaded_thr_started) {
            pthread_mutex_unlock(&c->mtx);
            pthread_join(c->single_threaded_thr, NULL);
            pthread_mutex_lock(&c->mtx);
            c->single_threaded_thr_started = 0;
            wakeup_send(&c->to_ruby);
        }
    }
    // No thread may be left when this returns, or it's not safe to fork. V8 can't need
    // the ruby thread of a callback here: host_v8_roundtrip stops waiting for it.
    while (single_threaded ? c->single_threaded_thr_started : !c->v8_thread_exited)
        wakeup_wait(c, &c->to_ruby, NULL);
    pthread_mutex_unlock(&c->mtx);
    return NULL;
}

static VALUE context_dispose_body(VALUE arg)
{
    struct context_dispose_arg *a = (void *)arg;
    const char *err;
    void *p;

    gate_enter(a->op, /*ends_others*/1);
    if (default_platform_inherited()) {
        atomic_store(&a->c->quit, 1);
        return INT2FIX(0);
    }
    if ((err = context_fork_error(a->c)))
        rb_raise(fork_error, "%s", err);
    // no unblock function: it stops v8 first, so it doesn't wait for long
    p = rb_thread_call_without_gvl(context_dispose_do, a, NULL, NULL);
    return INT2FIX((int)(intptr_t)p);
}

static VALUE context_dispose(VALUE self)
{
    struct context_dispose_arg arg;
    VALUE maps, op_holder = Qnil;
    Context *c;
    int r;

    TypedData_Get_Struct(self, Context, &context_type, c);
    if (!c->initialized) {
        atomic_store(&c->quit, 1);
        return Qnil;
    }
    arg.c = c;
    arg.op = operation_new(&op_holder);
    r = FIX2INT(rb_ensure(context_dispose_body, (VALUE)&arg,
                          operation_finish_ensure, (VALUE)&op_holder));
    RB_GC_GUARD(op_holder); // or the compiler doesn't erase it
    RB_GC_GUARD(self); // other threads can run the gc while this one waits
    if (r)
        rb_raise(runtime_error, "context dispose: %s", strerror(r));
    // V8 doesn't need the callbacks anymore, see also rendezvous_callback_do.
    rb_ary_clear(c->procs);
    c->free_proc = -1;
    maps = rb_ivar_get(self, rb_intern("@source_maps"));
    if (!NIL_P(maps))
        rb_funcall(maps, rb_intern("clear"), 0);
    return Qnil;
}

static VALUE context_stop(VALUE self)
{
    const char *err;
    Context *c;

    TypedData_Get_Struct(self, Context, &context_type, c);
    if (!c->initialized)
        rb_raise(mini_racer_error, "uninitialized context");
    if (atomic_load(&c->quit))
        rb_raise(context_disposed_error, "disposed context");
    if ((err = context_fork_error(c)))
        rb_raise(fork_error, "%s", err);
    // can't deadlock: the v8 thread doesn't hold |mtx| while it runs JS
    pthread_mutex_lock(&c->mtx);
    if (!atomic_load(&c->quit) && c->calls && c->pst) {
        c->stopped = true;
        engine_api.v8_terminate_watchdog(c->pst);
    }
    pthread_mutex_unlock(&c->mtx);
    return Qnil;
}

static __attribute__((noinline))
VALUE context_call_common(int argc, VALUE *argv, VALUE self, char op)
{
    struct callback_serialize_args sa;
    VALUE name, args;
    VALUE a, e;
    Context *c;
    int state;
    Ser s;

    TypedData_Get_Struct(self, Context, &context_type, c);
    rb_scan_args(argc, argv, "1*", &name, &args);
    Check_Type(name, T_STRING);
    rb_ary_unshift(args, name);
    // request is (C)all or (D) call_await, [name, args...] array
    ser_init1(&s, op);
    // can raise, for example if an argument's to_time does
    sa.ser = &s;
    sa.value = args;
    a = rb_protect(callback_serialize, (VALUE)&sa, &state);
    if (state) {
        ser_reset(&s);
        rb_jump_tag(state);
    }
    if (NUM2INT(a)) {
        ser_reset(&s);
        rb_raise(runtime_error, "Context.call: %s", s.err);
    }
    // response is [result, err] array
    struct source_map_args sm = {
        rb_ivar_get(self, rb_intern("@source_maps")),
        Qnil, Qnil, Qnil, 0,
    };
    a = rendezvous_ex(c, &s.b, /*transcode_latin1*/1, -1, &sm); // takes ownership of |s.b|
    if (!RB_TYPE_P(a, T_ARRAY)) {
        source_maps_release_protect(&sm);
        rb_raise(internal_error, "unexpected response");
    }
    e = rb_ary_pop(a);
    handle_exception(e, &sm);
    RB_GC_GUARD(sm.maps);
    RB_GC_GUARD(sm.snapshot);
    return rb_ary_pop(a);
}

static VALUE context_call(int argc, VALUE *argv, VALUE self)
{
    clear_stack();
    return context_call_common(argc, argv, self, 'C');
}

static VALUE context_call_await(int argc, VALUE *argv, VALUE self)
{
    clear_stack();
    return context_call_common(argc, argv, self, 'D');
}

static __attribute__((noinline))
VALUE context_eval_common(int argc, VALUE *argv, VALUE self, char op)
{
    static ID kw_ids[2];
    VALUE kw_vals[2];
    VALUE a, e, source, filename, orig_filename, kwargs, prepared;
    struct source_map_args sm = { Qnil, Qnil, Qnil, Qnil, 0 };
    bool is_module;
    Context *c;
    Ser s;

    if (!kw_ids[0]) {
        kw_ids[0] = rb_intern("filename");
        kw_ids[1] = rb_intern("module");
    }
    TypedData_Get_Struct(self, Context, &context_type, c);
    filename = Qnil;
    is_module = false;
    rb_scan_args(argc, argv, "1:", &source, &kwargs);
    rb_get_kwargs(kwargs, kw_ids, 0, 2, kw_vals);
    if (kw_vals[0] != Qundef)
        filename = kw_vals[0];
    if (kw_vals[1] != Qundef)
        is_module = RTEST(kw_vals[1]);
    Check_Type(source, T_STRING);
    if (is_module && op != 'F')
        rb_raise(rb_eArgError, "module: true requires eval_await");
    if (NIL_P(filename)) {
        orig_filename = Qnil;
        filename = rb_str_new_cstr("<eval>");
    } else {
        Check_Type(filename, T_STRING);
        // Snapshot mutable filenames once so V8 serialization and source-map
        // preparation/commit always observe the exact same string.
        filename = rb_str_new_frozen(filename);
        orig_filename = filename;
    }
    sm.maps = rb_ivar_get(self, rb_intern("@source_maps"));
    if (!NIL_P(sm.maps) && !atomic_load(&c->quit)) {
        prepared = rb_funcall(sm.maps, rb_intern("prepare"), 2, orig_filename, source);
        Check_Type(prepared, T_ARRAY);
        source = rb_ary_entry(prepared, 0);
        Check_Type(source, T_STRING);
        sm.name = rb_ary_entry(prepared, 1);
        sm.key = rb_ary_entry(prepared, 2);
        rb_ary_clear(prepared);
        prepared = Qnil;
    }
    // request is (E)val or (F) eval_await, [filename, source, is_module] array
    ser_init1(&s, op);
    ser_array_begin(&s, 3);
    add_string(&s, filename);
    add_string(&s, source);
    ser_bool(&s, is_module);
    ser_array_end(&s, 3);
    check_request(&s);
    // response is [result, errname] array
    a = rendezvous_ex(c, &s.b, /*transcode_latin1*/1, -1, &sm); // takes ownership of |s.b|
    sm.name = Qnil;
    sm.key = Qnil;
    if (!RB_TYPE_P(a, T_ARRAY)) {
        source_maps_release_protect(&sm);
        rb_raise(internal_error, "unexpected response");
    }
    e = rb_ary_pop(a);
    handle_exception(e, &sm);
    RB_GC_GUARD(sm.maps);
    RB_GC_GUARD(sm.snapshot);
    return rb_ary_pop(a);
}

static VALUE context_eval(int argc, VALUE *argv, VALUE self)
{
    clear_stack();
    return context_eval_common(argc, argv, self, 'E');
}

static VALUE context_eval_await(int argc, VALUE *argv, VALUE self)
{
    clear_stack();
    return context_eval_common(argc, argv, self, 'F');
}

static __attribute__((noinline))
VALUE context_heap_stats1(VALUE self)
{
    VALUE a, h, k, v;
    Context *c;
    int i, n;
    Buf b;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&b);
    buf_putc(&b, 'S');     // (S)tats, returns object
    h = rendezvous(c, &b); // takes ownership of |b|
    check_response_type(h, T_HASH);
    a = rb_ary_new();
    rb_hash_foreach(h, collect, a);
    for (i = 0, n = RARRAY_LENINT(a); i < n; i += 2) {
        k = rb_ary_entry(a, i+0);
        v = rb_ary_entry(a, i+1);
        rb_hash_delete(h, k);
        rb_hash_aset(h, rb_str_intern(k), v); // turn "key" into :key
    }
    return h;
}

static VALUE context_heap_stats(VALUE self)
{
    clear_stack();
    return context_heap_stats1(self);
}

static VALUE buf_reset_ensure(VALUE arg)
{
    buf_reset((Buf *)arg);
    return Qnil;
}

static VALUE heap_snapshot_to_str(VALUE arg)
{
    Buf *res;

    res = (Buf *)arg;
    return rb_utf8_str_new((char *)res->buf, res->len);
}

static __attribute__((noinline))
VALUE context_heap_snapshot1(VALUE self)
{
    Buf req, res;
    Context *c;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&req);
    buf_putc(&req, 'H');              // (H)eap snapshot, returns plain bytes
    rendezvous_no_des(c, &req, &res, -1); // takes ownership of |req|
    check_response_size(&res);
    return rb_ensure(heap_snapshot_to_str, (VALUE)&res,
                     buf_reset_ensure, (VALUE)&res);
}

static VALUE context_heap_snapshot(VALUE self)
{
    clear_stack();
    return context_heap_snapshot1(self);
}

static __attribute__((noinline))
VALUE context_run_jobs(VALUE self, char op)
{
    struct source_map_args sm = {
        rb_ivar_get(self, rb_intern("@source_maps")),
        Qnil, Qnil, Qnil, 0,
    };
    Context *c;
    Buf b;
    VALUE result;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&b);
    buf_putc(&b, op);
    result = rendezvous_ex(c, &b, /*transcode_latin1*/1, -1, &sm); // nil or bool, [result, err] on error
    if (RB_TYPE_P(result, T_ARRAY)) {
        handle_exception(rb_ary_pop(result), &sm);
        result = rb_ary_pop(result);
    } else {
        source_maps_release(&sm);
    }
    RB_GC_GUARD(sm.maps);
    RB_GC_GUARD(sm.snapshot);
    return result;
}

static VALUE context_perform_microtask_checkpoint(VALUE self)
{
    clear_stack();
    return context_run_jobs(self, 'M');
}

static VALUE context_pump_message_loop(VALUE self)
{
    clear_stack();
    return context_run_jobs(self, 'P');
}

static __attribute__((noinline))
VALUE context_low_memory_notification1(VALUE self)
{
    Buf req, res;
    Context *c;
    VALUE r = Qnil;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&req);
    buf_putc(&req, 'L');              // (L)ow memory notification, returns nothing
    rendezvous_no_des(c, &req, &res, -1); // takes ownership of |req|
    buf_reset(&res);
    return RB_GC_GUARD(r); // not a constant; see clear_stack
}

static VALUE context_low_memory_notification(VALUE self)
{
    clear_stack();
    return context_low_memory_notification1(self);
}

static bool is_flag_space(char c)
{
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

static bool is_stack_size_flag_name(const char *s, size_t len)
{
    size_t i;

    if (len == 0 || s[0] != '-')
        return false;
    i = (len >= 2 && s[1] == '-') ? 2 : 1;
    if (len - i >= 2 && s[i] == 'n' && s[i + 1] == 'o') {
        i += 2;
        if (i < len && (s[i] == '-' || s[i] == '_'))
            i++;
    }
    if (len - i != 10)
        return false;
    return !memcmp(s + i, "stack", 5) &&
           (s[i + 5] == '_' || s[i + 5] == '-') &&
           !memcmp(s + i + 6, "size", 4);
}

// V8 stores (int)strtol(value, &end, 10) before rejecting trailing garbage or a
// "no" prefix, so keep the largest value V8 may have taken. Called with |flags_mtx| held.
static void parse_stack_size_flags(const char *s)
{
    while (*s) {
        const char *tok, *eq, *val;
        size_t tok_len, name_len;
        char *end;
        int kib;

        while (is_flag_space(*s))
            s++;
        if (!*s)
            break;
        tok = s;
        while (*s && !is_flag_space(*s))
            s++;
        tok_len = (size_t)(s - tok);
        eq = memchr(tok, '=', tok_len);
        name_len = eq ? (size_t)(eq - tok) : tok_len;
        if (!is_stack_size_flag_name(tok, name_len))
            continue;
        val = eq ? eq + 1 : s;
        kib = (int)strtol(val, &end, 10);
        if (end != val && kib > 0 && (size_t)kib > v8_stack_size_kib)
            v8_stack_size_kib = (size_t)kib;
    }
}

static int platform_set_flag1(VALUE k, VALUE v)
{
    char *p, *q, *r, buf[256];
    long pn, vn, len;
    int ok;

    k = rb_funcall(k, rb_intern("to_s"), 0);
    Check_Type(k, T_STRING);
    if (!NIL_P(v)) {
        v = rb_funcall(v, rb_intern("to_s"), 0);
        Check_Type(v, T_STRING);
    }
    p = RSTRING_PTR(k);
    pn = RSTRING_LEN(k);
    if (memchr(p, '\0', pn))
        rb_raise(rb_eArgError, "flag contains NUL byte");
    if (pn >= 2 && p[0] == '-' && p[1] == '-') {
        p += 2;
        pn -= 2;
    }
    if (NIL_P(v)) {
        len = 2 + pn;
        if (len >= (long)sizeof(buf))
            rb_raise(rb_eArgError, "flag too long");
        q = buf;
        *q++ = '-';
        *q++ = '-';
        memcpy(q, p, pn);
        q += pn;
        *q = '\0';
    } else {
        q = RSTRING_PTR(v);
        vn = RSTRING_LEN(v);
        if (memchr(q, '\0', vn))
            rb_raise(rb_eArgError, "flag contains NUL byte");
        len = 3 + pn + vn;
        if (len >= (long)sizeof(buf))
            rb_raise(rb_eArgError, "flag too long");
        r = buf;
        *r++ = '-';
        *r++ = '-';
        memcpy(r, p, pn);
        r += pn;
        *r++ = '=';
        memcpy(r, q, vn);
        r += vn;
        *r = '\0';
    }
    p = buf;
    pthread_mutex_lock(&flags_mtx);
    if (!flags.buf)
        buf_init(&flags);
    ok = (*flags.buf != 1);
    if (ok) {
        buf_put(&flags, p, 1+strlen(p)); // include trailing \0
        parse_stack_size_flags(buf);
        // strip dashes and underscores to reduce the number of variant
        // spellings (--no-single-threaded, --nosingle-threaded,
        // --no_single_threaded, etc.)
        p = q = buf;
        for (;;) {
            if (*p != '-')
                if (*p != '_')
                    *q++ = *p;
            if (!*p++)
                break;
        }
        if (!strcmp(buf, "singlethreaded")) {
            single_threaded = 1;
        } else if (!strcmp(buf, "nosinglethreaded")) {
            single_threaded = 0;
        }
    }
    pthread_mutex_unlock(&flags_mtx);
    return ok;
}

static VALUE platform_single_threaded_p(VALUE klass)
{
    (void)klass;
    return single_threaded ? Qtrue : Qfalse;
}

static VALUE platform_set_flags(int argc, VALUE *argv, VALUE klass)
{
    VALUE args, kwargs, k, v;
    int i, n;

    (void)&klass;
    rb_scan_args(argc, argv, "*:", &args, &kwargs);
    Check_Type(args, T_ARRAY);
    for (i = 0, n = RARRAY_LENINT(args); i < n; i++) {
        k = rb_ary_entry(args, i);
        v = Qnil;
        if (!platform_set_flag1(k, v))
            goto fail;
    }
    if (NIL_P(kwargs))
        return Qnil;
    Check_Type(kwargs, T_HASH);
    args = rb_ary_new();
    rb_hash_foreach(kwargs, collect, args);
    for (i = 0, n = RARRAY_LENINT(args); i < n; i += 2) {
        k = rb_ary_entry(args, i+0);
        v = rb_ary_entry(args, i+1);
        if (!platform_set_flag1(k, v))
            goto fail;
    }
    return Qnil;
fail:
    rb_raise(platform_init_error, "platform already initialized");
}

static void *single_threaded_init(void *arg)
{
    Context *c = arg;
    return engine_api.v8_thread_init(c, c->snapshot.buf, c->snapshot.len,
                                     c->max_memory, c->options);
}

struct context_init_body_arg
{
    VALUE self;
    Context *c;
    Operation *op;
    VALUE op_holder;
    int64_t idle_gc;
    int64_t max_memory;
    int64_t timeout;
    int options;
    bool source_maps;
    VALUE snapshot_blob;
    VALUE maps;
};

static VALUE context_initialize_ensure(VALUE arg)
{
    struct context_init_body_arg *a = (void *)arg;

    a->c->initializing = 0;
    if (!NIL_P(a->op_holder))
        operation_finish(&a->op_holder);
    return Qnil;
}

static VALUE context_initialize_body(VALUE arg)
{
    struct context_init_body_arg *a = (void *)arg;
    const char *cause = NULL, *err;
    pthread_t thr;
    Context *c = a->c;
    int r;

    // Run all potentially reentrant Ruby preparation before entering the gate
    // and performing the final native state checks.
    if (a->source_maps) {
        VALUE klass = rb_const_get(context_class, rb_intern("SourceMaps"));
        a->maps = rb_class_new_instance(0, NULL, klass);
    }
    a->op = operation_new(&a->op_holder);
    gate_enter(a->op, /*ends_others*/0);
    // No arbitrary Ruby calls after this point until V8 startup completes.
    if (c->initialized)
        rb_raise(mini_racer_error, "context already initialized");
    if (atomic_load(&c->quit))
        rb_raise(context_disposed_error, "disposed context");
    if ((err = context_fork_error(c)))
        rb_raise(fork_error, "%s", err);

    buf_reset(&c->snapshot);
    atomic_store(&c->snapshot_size, 0);
    if (!NIL_P(a->snapshot_blob)) {
        if (buf_put(&c->snapshot, RSTRING_PTR(a->snapshot_blob),
                    RSTRING_LENINT(a->snapshot_blob)))
            rb_raise(runtime_error, "out of memory");
    }
    c->idle_gc = a->idle_gc;
    c->max_memory = a->max_memory;
    c->timeout = a->timeout;
    c->options = a->options;
    atomic_store(&c->snapshot_size, c->snapshot.len);

    // Keep the GVL held across V8 initialization so a concurrent plain fork()
    // in another Ruby thread cannot split V8/platform startup mid-flight.
    if (single_threaded) {
        void *pst = NULL;
        v8_once_init();
        // Run V8 init on a real pthread stack so calling Context/Snapshot
        // creation from a Fiber does not fail V8's central-stack check.
        if ((r = v8_thread_create(&thr, single_threaded_init, c, 0, &cause))) {
            buf_reset(&c->snapshot);
            atomic_store(&c->snapshot_size, 0);
            rb_raise(runtime_error, "Context.initialize: %s: %s",
                     cause, strerror(r));
        }
        pthread_join(thr, &pst);
        c->pst = pst;
        if (!c->pst) {
            buf_reset(&c->snapshot);
            atomic_store(&c->snapshot_size, 0);
            rb_raise(runtime_error, "Context.initialize: failed to initialize V8 state");
        }
        c->initialized = 1;
    } else {
        // v8 thread takes ownership of |c| once created
        if ((r = v8_thread_create(&thr, v8_thread_start, c, 1, &cause))) {
            buf_reset(&c->snapshot);
            atomic_store(&c->snapshot_size, 0);
            rb_raise(runtime_error, "Context.initialize: %s: %s",
                     cause, strerror(r));
        }
        c->initialized = 1;
        barrier_wait(&c->early_init);
        barrier_wait(&c->late_init);
        default_platform_pid = getpid();
    }
    if (a->source_maps)
        rb_ivar_set(a->self, rb_intern("@source_maps"), a->maps);
    return Qnil;
}

static int64_t parse_nonneg_int_option(VALUE v, int64_t max, const char *name)
{
    int64_t n;
    uint64_t mag = 0;
    int sign;

    if (v == Qundef || NIL_P(v))
        return 0;
    if (!RB_INTEGER_TYPE_P(v))
        Check_Type(v, T_FIXNUM);
    if (FIXNUM_P(v)) {
        n = FIX2LONG(v);
        if (n < 0 || n > max)
            rb_raise(rb_eArgError, "bad %s", name);
        return n;
    }
    sign = rb_integer_pack(v, &mag, 1, sizeof(mag), 0,
                           INTEGER_PACK_NATIVE_BYTE_ORDER);
    if (sign != 1 || mag > (uint64_t)max)
        rb_raise(rb_eArgError, "bad %s", name);
    return (int64_t)mag;
}

static VALUE context_initialize(int argc, VALUE *argv, VALUE self)
{
    enum {
        KW_ENSURE_GC_AFTER_IDLE,
        KW_MAX_MEMORY,
        KW_MARSHAL_STACK_DEPTH,
        KW_TIMEOUT,
        KW_SNAPSHOT,
        KW_VERBOSE_EXCEPTIONS,
        KW_RAISE_ON_UNHANDLED_REJECTION,
        KW_CAPTURE_ERROR_VALUES,
        KW_SOURCE_MAPS,
        KW_COUNT,
    };
    static ID kw_ids[KW_COUNT];
    VALUE kw_vals[KW_COUNT];
    struct context_init_body_arg arg;
    VALUE kwargs, v;
    Snapshot *ss;
    Context *c;

    if (!kw_ids[0]) {
        kw_ids[KW_ENSURE_GC_AFTER_IDLE] = rb_intern("ensure_gc_after_idle");
        kw_ids[KW_MAX_MEMORY] = rb_intern("max_memory");
        kw_ids[KW_MARSHAL_STACK_DEPTH] = rb_intern("marshal_stack_depth");
        kw_ids[KW_TIMEOUT] = rb_intern("timeout");
        kw_ids[KW_SNAPSHOT] = rb_intern("snapshot");
        kw_ids[KW_VERBOSE_EXCEPTIONS] = rb_intern("verbose_exceptions");
        kw_ids[KW_RAISE_ON_UNHANDLED_REJECTION] = rb_intern("raise_on_unhandled_rejection");
        kw_ids[KW_CAPTURE_ERROR_VALUES] = rb_intern("capture_error_values");
        kw_ids[KW_SOURCE_MAPS] = rb_intern("source_maps");
    }

    TypedData_Get_Struct(self, Context, &context_type, c);
    if (c->initialized || c->initializing)
        rb_raise(mini_racer_error, "context already initialized");
    if (atomic_load(&c->quit))
        rb_raise(context_disposed_error, "disposed context");
    memset(&arg, 0, sizeof(arg));
    arg.self = self;
    arg.c = c;
    arg.op_holder = Qnil;
    arg.snapshot_blob = Qnil;
    arg.maps = Qnil;
    rb_scan_args(argc, argv, ":", &kwargs);
    rb_get_kwargs(kwargs, kw_ids, 0, KW_COUNT, kw_vals);

    arg.idle_gc = parse_nonneg_int_option(kw_vals[KW_ENSURE_GC_AFTER_IDLE],
                                          INT32_MAX, "ensure_gc_after_idle");
    arg.max_memory = parse_nonneg_int_option(kw_vals[KW_MAX_MEMORY],
                                             (int64_t)UINT32_MAX - 1, "max_memory");
    v = kw_vals[KW_MARSHAL_STACK_DEPTH]; // backcompat, ignored
    if (v != Qundef && !NIL_P(v)) {
        if (!RB_INTEGER_TYPE_P(v))
            Check_Type(v, T_FIXNUM);
        if (!FIXNUM_P(v))
            rb_raise(rb_eArgError, "bad marshal_stack_depth");
    }
    arg.timeout = parse_nonneg_int_option(kw_vals[KW_TIMEOUT],
                                          INT32_MAX, "timeout");
    v = kw_vals[KW_SNAPSHOT];
    if (v != Qundef && !NIL_P(v)) {
        TypedData_Get_Struct(v, Snapshot, &snapshot_type, ss);
        arg.snapshot_blob = ss->blob;
    }
    v = kw_vals[KW_VERBOSE_EXCEPTIONS];
    if (v != Qundef && RTEST(v))
        arg.options |= MINI_RACER_VERBOSE_EXCEPTIONS;
    v = kw_vals[KW_RAISE_ON_UNHANDLED_REJECTION];
    if (v != Qundef && RTEST(v))
        arg.options |= MINI_RACER_RAISE_ON_UNHANDLED_REJECTION;
    v = kw_vals[KW_CAPTURE_ERROR_VALUES];
    if (v != Qundef) {
        if (v != Qtrue && v != Qfalse)
            rb_raise(rb_eArgError, "capture_error_values must be true or false");
        if (v == Qtrue)
            arg.options |= MINI_RACER_CAPTURE_ERROR_VALUES;
    }
    v = kw_vals[KW_SOURCE_MAPS];
    if (v != Qundef) {
        if (v != Qtrue && v != Qfalse)
            rb_raise(rb_eArgError, "source_maps must be true or false");
        arg.source_maps = (v == Qtrue);
    }

    if (c->initialized || c->initializing)
        rb_raise(mini_racer_error, "context already initialized");
    if (atomic_load(&c->quit))
        rb_raise(context_disposed_error, "disposed context");
    c->initializing = 1;
    rb_ensure(context_initialize_body, (VALUE)&arg,
              context_initialize_ensure, (VALUE)&arg);
    RB_GC_GUARD(arg.op_holder);
    RB_GC_GUARD(arg.snapshot_blob);
    RB_GC_GUARD(arg.maps);
    RB_GC_GUARD(self);
    return Qnil;
}

static VALUE snapshot_alloc(VALUE klass)
{
    VALUE blob, self;
    Snapshot *ss;

    ensure_engine_loaded();
    ss = ruby_xmalloc(sizeof(*ss));
    blob = rb_enc_str_new("", 0, rb_ascii8bit_encoding());
    ss->blob = blob;
    self = TypedData_Wrap_Struct(klass, &snapshot_type, ss);
    RB_GC_GUARD(blob); // see context_alloc
    return self;
}

static VALUE snapshot_initialize_copy(VALUE self, VALUE orig)
{
    Snapshot *ss, *orig_ss;

    if (self == orig)
        return self;
    rb_check_frozen(self);
    TypedData_Get_Struct(self, Snapshot, &snapshot_type, ss);
    TypedData_Get_Struct(orig, Snapshot, &snapshot_type, orig_ss);
    ss->blob = rb_str_dup(orig_ss->blob);
    return self;
}

static void snapshot_free(void *arg)
{
    ruby_xfree(arg);
}

static void snapshot_mark(void *arg)
{
    Snapshot *ss;

    ss = arg;
    rb_gc_mark(ss->blob);
}

static size_t snapshot_size(const void *arg)
{
    const Snapshot *ss;

    ss = arg;
    return sizeof(*ss) + RSTRING_LENINT(ss->blob);
}

struct snapshot_run_arg
{
    VALUE cv;
    Context *c;
    VALUE blob; // Qnil for Snapshot.new, ss->blob for Snapshot#warmup!
    VALUE code;
    int completed;
    int killed;
};

static VALUE snapshot_dispose_ensure(VALUE arg)
{
    struct snapshot_run_arg *a = (void *)arg;
    VALUE saved_exc = Qnil;
    int state, jump_tag = 0;

    // Retry disposal if an async interrupt lands in gate_wait or before
    // rb_nogvl, and preserve async exceptions, throws, and Thread#kill.
    for (;;) {
        if (!a->completed && context_fork_error(a->c))
            break;
        rb_protect(context_dispose, a->cv, &state);
        if (!state)
            break;
        if (a->killed) {
            VALUE err = rb_errinfo();
            bool fatal = context_fork_error(a->c) != NULL ||
                (RB_TYPE_P(err, T_OBJECT) &&
                 (rb_obj_is_kind_of(err, fork_error) ||
                  rb_obj_is_kind_of(err, runtime_error)));
            rb_set_errinfo(Qnil);
            if (fatal)
                break;
            continue;
        }
        if (rb_errinfo() == INT2FIX(state)) {
            a->killed = 1;
            rb_ensure(jump, (VALUE)state, snapshot_dispose_ensure, arg);
            return Qnil;
        }
        VALUE err = rb_errinfo();
        if (RB_TYPE_P(err, T_OBJECT) &&
            (rb_obj_is_kind_of(err, fork_error) ||
             rb_obj_is_kind_of(err, runtime_error))) {
            if (!jump_tag) {
                if (a->completed) {
                    jump_tag = state;
                    saved_exc = err;
                } else {
                    rb_set_errinfo(Qnil);
                }
            } else if (!NIL_P(saved_exc)) {
                rb_set_errinfo(saved_exc);
            }
            break;
        }
        jump_tag = state;
        saved_exc = RB_TYPE_P(err, T_OBJECT) ? err : Qnil;
    }
    if (jump_tag)
        rb_jump_tag(jump_tag);
    return Qnil;
}

static VALUE snapshot_init_body(VALUE arg)
{
    struct snapshot_run_arg *a = (void *)arg;
    Ser s;

    // request is snapsho(T), "code"
    ser_init1(&s, 'T');
    add_string(&s, a->code);
    check_request(&s);
    // response is [arraybuffer, error]
    return rendezvous1(a->c, &s.b, /*transcode_latin1*/0); // don't mangle snapshot binary data
}

static VALUE snapshot_warmup_body(VALUE arg)
{
    struct snapshot_run_arg *a = (void *)arg;
    Ser s;

    // request is (W)armup, [snapshot, "warmup code"]
    ser_init1(&s, 'W');
    ser_array_begin(&s, 2);
    ser_string8(&s, (const uint8_t *)RSTRING_PTR(a->blob), RSTRING_LENINT(a->blob));
    add_string(&s, a->code);
    ser_array_end(&s, 2);
    check_request(&s);
    // response is [arraybuffer, error]
    return rendezvous1(a->c, &s.b, /*transcode_latin1*/0); // don't mangle snapshot binary data
}

static VALUE snapshot_run_body(VALUE arg)
{
    struct snapshot_run_arg *a = (void *)arg;
    VALUE rv;
    int state;

    rv = rb_protect(NIL_P(a->blob) ? snapshot_init_body : snapshot_warmup_body, arg, &state);
    if (state) {
        a->killed = (rb_errinfo() == INT2FIX(state));
        rb_jump_tag(state);
    }
    a->completed = 1;
    return rv;
}

static VALUE snapshot_initialize(int argc, VALUE *argv, VALUE self)
{
    struct snapshot_run_arg run_arg;
    VALUE a, e, code, cv;
    Snapshot *ss;
    Context *c;

    TypedData_Get_Struct(self, Snapshot, &snapshot_type, ss);
    rb_scan_args(argc, argv, "01", &code);
    if (NIL_P(code))
        code = rb_str_new_cstr("");
    Check_Type(code, T_STRING);
    cv = context_alloc(context_class);
    context_initialize(0, NULL, cv);
    TypedData_Get_Struct(cv, Context, &context_type, c);
    run_arg.cv = cv;
    run_arg.c = c;
    run_arg.blob = Qnil;
    run_arg.code = code;
    run_arg.completed = 0;
    run_arg.killed = 0;
    a = rb_ensure(snapshot_run_body, (VALUE)&run_arg,
                  snapshot_dispose_ensure, (VALUE)&run_arg);
    RB_GC_GUARD(cv);
    check_response_type(a, T_ARRAY);
    e = rb_ary_pop(a);
    raise_exception_with_message(snapshot_error, e, NULL);
    a = rb_ary_pop(a);
    check_response_type(a, T_STRING);
    ss->blob = a;
    return Qnil;
}

static VALUE snapshot_warmup(VALUE self, VALUE arg)
{
    struct snapshot_run_arg run_arg;
    VALUE a, e, cv;
    Snapshot *ss;
    Context *c;

    TypedData_Get_Struct(self, Snapshot, &snapshot_type, ss);
    Check_Type(arg, T_STRING);
    cv = context_alloc(context_class);
    context_initialize(0, NULL, cv);
    TypedData_Get_Struct(cv, Context, &context_type, c);
    run_arg.cv = cv;
    run_arg.c = c;
    run_arg.blob = ss->blob;
    run_arg.code = arg;
    run_arg.completed = 0;
    run_arg.killed = 0;
    a = rb_ensure(snapshot_run_body, (VALUE)&run_arg,
                  snapshot_dispose_ensure, (VALUE)&run_arg);
    RB_GC_GUARD(cv);
    check_response_type(a, T_ARRAY);
    e = rb_ary_pop(a);
    raise_exception_with_message(snapshot_error, e, NULL);
    a = rb_ary_pop(a);
    check_response_type(a, T_STRING);
    ss->blob = a;
    return self;
}

static VALUE snapshot_dump(VALUE self)
{
    Snapshot *ss;

    TypedData_Get_Struct(self, Snapshot, &snapshot_type, ss);
    // Callers may mutate the returned String; never expose the blob that
    // Context.new/snapshot_warmup later hand to V8.
    return rb_str_dup(ss->blob);
}

static VALUE snapshot_load(VALUE klass, VALUE blob)
{
    Snapshot *ss;
    VALUE self;
    char err[128];

    ensure_engine_loaded();
    Check_Type(blob, T_STRING);
    if (engine_api.v8_snapshot_validate((const uint8_t *)RSTRING_PTR(blob),
                                        (size_t)RSTRING_LEN(blob), err, sizeof(err))) {
        rb_raise(snapshot_error, "%s", err);
    }
    self = snapshot_alloc(klass);
    TypedData_Get_Struct(self, Snapshot, &snapshot_type, ss);
    ss->blob = rb_str_dup(blob);
    rb_enc_associate(ss->blob, rb_ascii8bit_encoding());
    ENC_CODERANGE_SET(ss->blob, ENC_CODERANGE_VALID);
    return self;
}

static VALUE snapshot_size0(VALUE self)
{
    Snapshot *ss;

    TypedData_Get_Struct(self, Snapshot, &snapshot_type, ss);
    return LONG2FIX(RSTRING_LENINT(ss->blob));
}

static VALUE script_error_cause(VALUE self)
{
    return rb_iv_get(self, "@cause");
}

static const char *engine_api_missing_field(const MiniRacerEngineApi *api)
{
    if (!api->v8_global_init) return "v8_global_init";
    if (!api->v8_thread_init) return "v8_thread_init";
    if (!api->v8_attach) return "v8_attach";
    if (!api->v8_call) return "v8_call";
    if (!api->v8_call_await) return "v8_call_await";
    if (!api->v8_eval) return "v8_eval";
    if (!api->v8_eval_await) return "v8_eval_await";
    if (!api->v8_heap_stats) return "v8_heap_stats";
    if (!api->v8_heap_snapshot) return "v8_heap_snapshot";
    if (!api->v8_perform_microtask_checkpoint) return "v8_perform_microtask_checkpoint";
    if (!api->v8_pump_message_loop) return "v8_pump_message_loop";
    if (!api->v8_snapshot) return "v8_snapshot";
    if (!api->v8_warmup) return "v8_warmup";
    if (!api->v8_snapshot_validate) return "v8_snapshot_validate";
    if (!api->v8_low_memory_notification) return "v8_low_memory_notification";
    if (!api->v8_terminate_execution) return "v8_terminate_execution";
    if (!api->v8_terminate_interrupt) return "v8_terminate_interrupt";
    if (!api->v8_terminate_watchdog) return "v8_terminate_watchdog";
    if (!api->v8_cancel_watchdog_termination) return "v8_cancel_watchdog_termination";
    if (!api->v8_cancel_interrupt_termination) return "v8_cancel_interrupt_termination";
    if (!api->v8_single_threaded_enter) return "v8_single_threaded_enter";
    if (!api->v8_single_threaded_dispose) return "v8_single_threaded_dispose";
    return NULL;
}

static const char *engine_status_message(int status)
{
    switch (status) {
    case MINI_RACER_ENGINE_ERR_INVALID_ARG:      return "invalid handshake arguments";
    case MINI_RACER_ENGINE_ERR_ABI_MISMATCH:     return "ABI version or magic mismatch";
    case MINI_RACER_ENGINE_ERR_SIZE_MISMATCH:    return "API table size mismatch";
    case MINI_RACER_ENGINE_ERR_MISSING_CALLBACK: return "missing host callback";
    case MINI_RACER_ENGINE_ERR_ALREADY_BOUND:    return "engine already bound to another host";
    default:                                     return "unknown error";
    }
}

static VALUE mini_racer_load_engine(VALUE self, VALUE path_val,
                                    VALUE expected_build_id_val,
                                    VALUE expected_v8_version_val)
{
    VALUE path_os, v8_version_str, v8_build_id_str;
    const char *path, *expected_build_id, *expected_v8_version;
    const char *dl_err, *missing;
    mini_racer_v8_get_api_fn get_api;
    MiniRacerHostApi host;
    MiniRacerEngineApi api;
    void *handle, *sym;
    int dlflags, status, already_loaded;

    if (atomic_load_explicit(&engine_loaded, memory_order_acquire))
        rb_raise(rb_eLoadError, "MiniRacer V8 engine is already loaded");

    FilePathValue(path_val);
    path_os = rb_str_encode_ospath(path_val);
    path = StringValueCStr(path_os);
    if (path[0] == '\0')
        rb_raise(rb_eArgError, "MiniRacer engine path must not be empty");
    if (path[0] != '/')
        rb_raise(rb_eArgError, "MiniRacer engine path must be absolute: %s", path);

    Check_Type(expected_build_id_val, T_STRING);
    Check_Type(expected_v8_version_val, T_STRING);
    expected_build_id = StringValueCStr(expected_build_id_val);
    expected_v8_version = StringValueCStr(expected_v8_version_val);

    dlflags = RTLD_NOW | RTLD_LOCAL;
#ifdef RTLD_DEEPBIND
    {
        const char *ld_preload = getenv("LD_PRELOAD");
        if (!ld_preload || (!strstr(ld_preload, "malloc") && !strstr(ld_preload, "asan")))
            dlflags |= RTLD_DEEPBIND;
    }
#endif

    dlerror();
    handle = dlopen(path, dlflags);
    if (!handle) {
        dl_err = dlerror();
        rb_raise(rb_eLoadError, "Failed to load MiniRacer V8 engine %s: %s",
                 path, dl_err ? dl_err : "unknown dlopen error");
    }

    dlerror();
    sym = dlsym(handle, MINI_RACER_ENGINE_GET_API_SYMBOL);
    dl_err = dlerror();
    if (!sym || dl_err) {
        rb_raise(rb_eLoadError, "MiniRacer V8 engine %s does not export %s: %s",
                 path, MINI_RACER_ENGINE_GET_API_SYMBOL,
                 dl_err ? dl_err : "symbol not found");
    }

    memcpy(&get_api, &sym, sizeof(get_api));

    memset(&host, 0, sizeof(host));
    host.magic = MINI_RACER_ENGINE_ABI_MAGIC;
    host.abi_version = MINI_RACER_ENGINE_ABI_VERSION;
    host.struct_size = sizeof(host);
    host.v8_thread_main = host_v8_thread_main;
    host.v8_dispatch = host_v8_dispatch;
    host.v8_reply = host_v8_reply;
    host.v8_roundtrip = host_v8_roundtrip;
    host.v8_callback_freed = host_v8_callback_freed;

    memset(&api, 0, sizeof(api));
    api.magic = MINI_RACER_ENGINE_ABI_MAGIC;
    api.abi_version = MINI_RACER_ENGINE_ABI_VERSION;
    api.struct_size = sizeof(api);

    status = get_api(MINI_RACER_ENGINE_ABI_VERSION, &host, &api);
    if (status != MINI_RACER_ENGINE_OK) {
        rb_raise(rb_eLoadError,
                 "MiniRacer V8 engine handshake failed for %s: %s "
                 "(status=%d, abi=%u, host_size=%zu, engine_size=%zu)",
                 path, engine_status_message(status), status,
                 (unsigned)MINI_RACER_ENGINE_ABI_VERSION, sizeof(host), sizeof(api));
    }

    if (api.magic != MINI_RACER_ENGINE_ABI_MAGIC) {
        rb_raise(rb_eLoadError,
                 "MiniRacer V8 engine magic mismatch for %s: expected 0x%08x, got 0x%08x",
                 path, (unsigned)MINI_RACER_ENGINE_ABI_MAGIC, (unsigned)api.magic);
    }
    if (api.abi_version != MINI_RACER_ENGINE_ABI_VERSION) {
        rb_raise(rb_eLoadError,
                 "MiniRacer V8 engine ABI mismatch for %s: expected %u, got %u",
                 path, (unsigned)MINI_RACER_ENGINE_ABI_VERSION, (unsigned)api.abi_version);
    }
    if (api.struct_size != sizeof(api)) {
        rb_raise(rb_eLoadError,
                 "MiniRacer V8 engine API table size mismatch for %s: expected %zu, got %zu",
                 path, sizeof(api), api.struct_size);
    }
    if (!api.build_id || api.build_id[0] == '\0') {
        rb_raise(rb_eLoadError, "MiniRacer V8 engine %s reported empty build ID", path);
    }
    if (!api.v8_version || api.v8_version[0] == '\0') {
        rb_raise(rb_eLoadError, "MiniRacer V8 engine %s reported empty V8 version", path);
    }
    if ((missing = engine_api_missing_field(&api)) != NULL) {
        rb_raise(rb_eLoadError,
                 "MiniRacer V8 engine %s returned incomplete API table (missing %s)",
                 path, missing);
    }
    if (strcmp(api.build_id, expected_build_id) != 0) {
        rb_raise(rb_eLoadError,
                 "MiniRacer V8 engine build ID mismatch for %s: expected %s, got %s",
                 path, expected_build_id, api.build_id);
    }
    if (strcmp(api.v8_version, expected_v8_version) != 0) {
        rb_raise(rb_eLoadError,
                 "MiniRacer V8 engine V8 version mismatch for %s: expected %s, got %s",
                 path, expected_v8_version, api.v8_version);
    }

    v8_version_str = rb_obj_freeze(rb_utf8_str_new_cstr(api.v8_version));
    v8_build_id_str = rb_obj_freeze(rb_utf8_str_new_cstr(api.build_id));

    pthread_mutex_lock(&engine_mtx);
    already_loaded = (engine_handle != NULL ||
                      atomic_load_explicit(&engine_loaded, memory_order_relaxed));
    if (!already_loaded) {
        engine_handle = handle;
        engine_api = api;
        atomic_store_explicit(&engine_loaded, 1, memory_order_release);
    }
    pthread_mutex_unlock(&engine_mtx);

    if (already_loaded)
        rb_raise(rb_eLoadError, "MiniRacer V8 engine is already loaded");

    rb_define_const(self, "V8_VERSION", v8_version_str);
    rb_define_const(self, "V8_BUILD_ID", v8_build_id_str);

    RB_GC_GUARD(path_os);
    RB_GC_GUARD(expected_build_id_val);
    RB_GC_GUARD(expected_v8_version_val);
    return Qtrue;
}

MINI_RACER_ENGINE_EXPORT
void Init_mini_racer_extension(void);

MINI_RACER_ENGINE_EXPORT
void Init_mini_racer_extension(void)
{
    VALUE c, m, mask;

    mask = rb_hash_new();
    rb_hash_aset(mask, rb_cObject, rb_id2sym(rb_intern("never")));
    rb_block_call(rb_cThread, rb_intern("handle_interrupt"), 1, &mask,
                  load_encodings, Qnil);

    m = rb_define_module("MiniRacer");
    rb_define_private_method(rb_singleton_class(m), "__load_engine", mini_racer_load_engine, 3);

    c = mini_racer_error = rb_define_class_under(m, "Error", rb_eStandardError);
    snapshot_error = rb_define_class_under(m, "SnapshotError", c);
    platform_init_error = rb_define_class_under(m, "PlatformAlreadyInitialized", c);
    context_disposed_error = rb_define_class_under(m, "ContextDisposedError", c);
    pause_timeout_error = rb_define_class_under(m, "PauseTimeoutError", c);
    fork_error = rb_define_class_under(m, "ForkError", c);
    rb_define_singleton_method(m, "pause", mini_racer_pause, -1);

    c = rb_define_class_under(m, "EvalError", c);
    parse_error = rb_define_class_under(m, "ParseError", c);
    memory_error = rb_define_class_under(m, "V8OutOfMemoryError", c);
    script_error = rb_define_class_under(m, "ScriptError", c);
    runtime_error = rb_define_class_under(m, "RuntimeError", c);
    internal_error = rb_define_class_under(m, "InternalError", c);
    terminated_error = rb_define_class_under(m, "ScriptTerminatedError", c);

    rb_define_method(script_error, "cause", script_error_cause, 0);

    c = context_class = rb_define_class_under(m, "Context", rb_cObject);
    rb_define_method(c, "initialize", context_initialize, -1);
    rb_define_method(c, "attach", context_attach, 2);
    rb_define_method(c, "dispose", context_dispose, 0);
    rb_define_method(c, "stop", context_stop, 0);
    rb_define_method(c, "call", context_call, -1);
    rb_define_method(c, "call_await", context_call_await, -1);
    rb_define_method(c, "eval", context_eval, -1);
    rb_define_method(c, "eval_await", context_eval_await, -1);
    rb_define_method(c, "heap_stats", context_heap_stats, 0);
    rb_define_method(c, "heap_snapshot", context_heap_snapshot, 0);
    rb_define_method(c, "perform_microtask_checkpoint", context_perform_microtask_checkpoint, 0);
    rb_define_method(c, "pump_message_loop", context_pump_message_loop, 0);
    rb_define_method(c, "low_memory_notification", context_low_memory_notification, 0);
    rb_define_alloc_func(c, context_alloc);

    c = snapshot_class = rb_define_class_under(m, "Snapshot", rb_cObject);
    rb_define_method(c, "initialize", snapshot_initialize, -1);
    rb_define_private_method(c, "initialize_copy", snapshot_initialize_copy, 1);
    rb_define_method(c, "warmup!", snapshot_warmup, 1);
    rb_define_method(c, "dump", snapshot_dump, 0);
    rb_define_method(c, "size", snapshot_size0, 0);
    rb_define_singleton_method(c, "load", snapshot_load, 1);
    rb_define_alloc_func(c, snapshot_alloc);

    utf8_enc_idx = rb_utf8_encindex();
    usascii_enc_idx = rb_usascii_encindex();
    id_compare_by_identity_p = rb_intern("compare_by_identity?");

    c = rb_define_class_under(m, "Platform", rb_cObject);
    rb_define_singleton_method(c, "set_flags!", platform_set_flags, -1);
    rb_define_private_method(rb_singleton_class(c), "single_threaded?",
                             platform_single_threaded_p, 0);

    date_class = Qnil; // lazy init
    date_time_class = Qnil; // lazy init
    binary_class = Qnil; // lazy init
    // they aren't defined here, so nothing else keeps them alive if ruby code
    // removes the constants
    rb_gc_register_address(&date_class);
    rb_gc_register_address(&date_time_class);
    rb_gc_register_address(&binary_class);
    js_function_class = rb_define_class_under(m, "JavaScriptFunction", rb_cObject);
}
