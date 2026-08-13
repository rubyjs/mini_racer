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

// mostly RO: assigned by platform_set_flag1 while holding |flags_mtx|, read-only
// and accessible without holding locks once V8 initialization starts
static int single_threaded;

// These tell a forked child what it inherited, see v8_check_fork. V8 initializes
// while a ruby thread that creates a context holds the GVL.
static atomic_long v8_init_pid; // process that initialized V8, 0 if none did yet
static atomic_int v8_init_done;

// used like errno values, see raise_errno
enum
{
    FORK_CONTEXT_ERROR = 0x4d01,
    FORK_PLATFORM_ERROR,
    FORK_BUSY_ERROR,
    FORK_INIT_ERROR,
};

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

typedef struct Context
{
    int depth;     // call depth, protected by |rr_mtx|
    int initialized;
    // protected by |mtx|; RW for ruby threads, RO for v8 thread;
    // atomic because ruby threads also read it without holding |mtx|
    // 1=shut down v8, 2=free memory; note that only the v8 thread
    // frees the memory and it intentionally stays around until
    // the ruby object is gc'd, otherwise lifecycle management
    // gets too complicated
    atomic_int quit;
    int verbose_exceptions;
    int64_t idle_gc, max_memory, timeout;
    // the v8 thread frees it when it exits, so in ruby threads hold |mtx| and
    // check for NULL; in single-threaded mode it lasts as long as the ruby object
    struct State *pst;
    VALUE procs;       // array of js -> ruby callbacks
    VALUE exception;   // pending exception or Qnil
    Buf req, res;      // ruby->v8 request/response, mediated by |mtx| and |cv|
    Buf v8_req;        // stable v8-side copy of a request returned by v8_roundtrip
    int res_ready;     // protected by |mtx|; response may be filled before ready
    Buf snapshot;
    pid_t pid;         // to detect forks; protected by the GVL
    pthread_t single_threaded_thr;
    int single_threaded_thr_started; // protected by |mtx|
    // |rr_mtx| stands for "recursive ruby mutex"; it's used to exclude
    // other ruby threads but allow reentrancy from the same ruby thread
    // (think ruby->js->ruby->js calls)
    pthread_mutex_t rr_mtx;
    pthread_mutex_t mtx;
    pthread_cond_t cv;
    struct {
        pthread_mutex_t mtx;
        pthread_cond_t cv;
        pthread_t thread;
        bool active; // dispatch thread only
        bool pump_recovery; // dispatch thread only
        int cancel; // protected by |mtx|
    } wd; // watchdog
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

NORETURN(static void raise_errno(const char *operation, int r));

static void raise_errno(const char *operation, int r)
{
    const char *message;

    switch (r) {
    case FORK_CONTEXT_ERROR:
        message = "inherited default-platform context cannot be used after fork; configure :single_threaded in the parent before creating any Context or Snapshot";
        break;
    case FORK_PLATFORM_ERROR:
        message = "V8's default platform was initialized before fork and cannot be used in the child; configure :single_threaded in the parent before creating any Context or Snapshot";
        break;
    case FORK_BUSY_ERROR:
        message = "inherited single-threaded context was not quiescent at fork and cannot be recovered";
        break;
    case FORK_INIT_ERROR:
        message = "V8 initialization was in progress in another thread at fork and cannot continue in the child";
        break;
    default:
        rb_raise(runtime_error, "%s: %s", operation, strerror(r));
    }
    rb_raise(fork_error, "%s: %s", operation, message);
}

#ifndef __APPLE__
#define MINI_RACER_PAUSE_CLOCK CLOCK_MONOTONIC
#else
#define MINI_RACER_PAUSE_CLOCK CLOCK_REALTIME
#endif

#define MINI_RACER_MAX_PAUSE_TIMEOUT (10.0 * 365.0 * 24.0 * 60.0 * 60.0)

// Number of operations this native thread is inside of. Only the outermost one
// has to pass the pause gate: a callback must be able to use MiniRacer during a
// pause, or the operation that called it never ends.
static __thread int mini_racer_operation_depth;

static struct
{
    pthread_mutex_t mtx; // protects everything except |pid|
    pthread_cond_t cv;
    int pending;         // number of pauses that wait for operations to end
    int held;            // number of pauses in effect, until MiniRacer.resume
    int active;          // number of threads that are inside an operation
    atomic_long pid;     // to detect forks; only changes with the GVL held
} pause_state = {
    .mtx = PTHREAD_MUTEX_INITIALIZER,
};

struct mini_racer_gate_wait
{
    atomic_int interrupted;
    int ends_others, entered;
};

struct mini_racer_pause_wait
{
    atomic_int interrupted;
    int timed, active, result;
    struct timespec deadline;
};

static void mini_racer_pause_state_init(int reset_mutex)
{
    pthread_condattr_t cattr;

    if (reset_mutex) {
        // Forked children inherit the bytes of parent pthread mutexes/conds,
        // but not the parent threads that may have owned or waited on them.
        // POSIX is not kind to reinitializing an already-initialized object;
        // this mirrors Ruby's pragmatic atfork approach and avoids touching
        // parent-owned synchronization state in the child.
        pthread_mutex_init(&pause_state.mtx, NULL);
    }
    pthread_condattr_init(&cattr);
#ifndef __APPLE__
    pthread_condattr_setclock(&cattr, MINI_RACER_PAUSE_CLOCK);
#endif
    pthread_cond_init(&pause_state.cv, &cattr);
    pthread_condattr_destroy(&cattr);
    pause_state.pending = 0;
    pause_state.held = 0;
    pause_state.active = 0;
    atomic_store(&pause_state.pid, (long)getpid());
    mini_racer_operation_depth = 0;
}

static int mini_racer_pause_state_inherited(void)
{
    return atomic_load(&pause_state.pid) != (long)getpid();
}

// called with GVL held, so that only one thread does this
static void mini_racer_pause_recover_after_fork(void)
{
    if (mini_racer_pause_state_inherited())
        mini_racer_pause_state_init(1);
}

static void mini_racer_pause_wakeup_all(void)
{
    pthread_mutex_lock(&pause_state.mtx);
    pthread_cond_broadcast(&pause_state.cv);
    pthread_mutex_unlock(&pause_state.mtx);
}

// Waits while MiniRacer is paused. |ends_others| is for operations that make
// other ones end: a pause that still waits for those must not block them.
// Returns EINTR, without having entered, if it has to wait and |interrupted| is
// set. Whoever sets that has to call mini_racer_pause_wakeup_all next.
static int mini_racer_operation_enter_nogvl(atomic_int *interrupted, int ends_others)
{
    int r;

    if (mini_racer_operation_depth > 0) {
        mini_racer_operation_depth++;
        return 0;
    }
    r = 0;
    pthread_mutex_lock(&pause_state.mtx);
    while (!r && (pause_state.held || (pause_state.pending && !ends_others))) {
        if (atomic_load(interrupted))
            r = EINTR;
        else
            pthread_cond_wait(&pause_state.cv, &pause_state.mtx);
    }
    if (!r) {
        pause_state.active++;
        mini_racer_operation_depth = 1;
    }
    pthread_mutex_unlock(&pause_state.mtx);
    return r;
}

static void *mini_racer_gate_wait_nogvl(void *arg)
{
    struct mini_racer_gate_wait *w;

    w = arg;
    w->entered = !mini_racer_operation_enter_nogvl(&w->interrupted, w->ends_others);
    return NULL;
}

static void mini_racer_gate_wait_ubf(void *arg)
{
    struct mini_racer_gate_wait *w;

    w = arg;
    atomic_store(&w->interrupted, 1);
    mini_racer_pause_wakeup_all();
}

// Called with GVL held. Only raises exceptions if it did not enter, so there's
// nothing to undo then. After it returns, call mini_racer_operation_leave from
// the same native thread, no matter what happens in between.
static void mini_racer_operation_enter(int ends_others)
{
    struct mini_racer_gate_wait w;

    mini_racer_pause_recover_after_fork();
    w.ends_others = ends_others;
    w.entered = 0;
    atomic_init(&w.interrupted, 1); // don't wait, this still holds the GVL
    mini_racer_gate_wait_nogvl(&w);
    while (!w.entered) {
        rb_thread_check_ints(); // see also rendezvous_no_des_body
        atomic_store(&w.interrupted, 0);
        rb_nogvl(mini_racer_gate_wait_nogvl, &w, mini_racer_gate_wait_ubf, &w,
                 RB_NOGVL_INTR_FAIL);
    }
}

static void mini_racer_operation_leave(void)
{
    // a child forked from a callback isn't in the operation that called it
    if (mini_racer_pause_state_inherited())
        return;
    if (mini_racer_operation_depth == 0 || --mini_racer_operation_depth > 0)
        return;
    pthread_mutex_lock(&pause_state.mtx);
    if (--pause_state.active == 0)
        pthread_cond_broadcast(&pause_state.cv);
    pthread_mutex_unlock(&pause_state.mtx);
}

static VALUE mini_racer_operation_leave_ensure(VALUE arg)
{
    (void)arg;
    mini_racer_operation_leave();
    return Qnil;
}

// arg == &(struct rendezvous_nogvl){...}
static void *rendezvous_callback(void *arg);

// note: must be stack-allocated or VALUEs won't be visible to ruby's GC
typedef struct State
{
    VALUE   a, b;
    uint8_t verbatim_keys:1;
} State;

// note: must be stack-allocated or VALUEs won't be visible to ruby's GC
typedef struct DesCtx
{
    State   *tos;
    VALUE   refs; // object refs array
    uint8_t pending_refs; // V8 IDs for the next scalar value
    uint8_t transcode_latin1:1;
    char    err[64];
    State   stack[512];
} DesCtx;

struct rendezvous_nogvl
{
    Context *context;
    Buf *req, *res;
    atomic_int active;
    atomic_int interrupted;
    int started, finished, has_rr_mtx;
    int jump_tag; // set if a callback ended with Thread#kill, throw, etc.
};

struct rendezvous_des
{
    DesCtx *d;
    Buf *res;
};

static void DesCtx_init(DesCtx *c)
{
    c->tos  = c->stack;
    c->refs = rb_ary_new();
    c->pending_refs = 0;
    *c->tos = (State){Qundef, Qundef, /*verbatim_keys*/0};
    *c->err = '\0';
    c->transcode_latin1 = 1; // convert to utf8
}

static void des_ref_next(void *arg)
{
    DesCtx *c = arg;
    c->pending_refs++;
}

static void put(DesCtx *c, VALUE v)
{
    VALUE *a, *b;

    if (*c->err)
        return;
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
            if (!c->tos->verbatim_keys)
                *b = rb_obj_as_string(*b); // always a string, unlike calling to_s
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
    *++c->tos = (State){v, Qundef, /*verbatim_keys*/0};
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

// Ruby loads encodings and converters on first use, inside whatever call needs
// them. An interrupt (Timeout, Thread#raise) landing in that load gets lost and
// can abort the process with a "cfp consistency error". Load the ones needed by
// des_string8 and des_string16 up front, with interrupts deferred.
static VALUE load_encodings(RB_BLOCK_CALL_FUNC_ARGLIST(yielded, data))
{
    latin1_encoding = rb_enc_find("ISO-8859-1");
    utf16le_encoding = rb_enc_find("UTF-16LE");
    // non-ASCII because Ruby skips the converter for plain ASCII strings
    str_to_utf8(rb_enc_str_new("\xE9", 1, latin1_encoding));
    str_to_utf8(rb_enc_str_new("\xE9\0", 2, utf16le_encoding));
    return Qnil;
}

static void des_string8(void *arg, const uint8_t *s, size_t n)
{
    DesCtx *c;
    VALUE v;

    c = arg;
    if (*c->err)
        return;
    if (c->transcode_latin1) {
        v = rb_enc_str_new((char *)s, n, latin1_encoding);
        v = str_to_utf8(v); // cannot fail
    } else {
        v = rb_enc_str_new((char *)s, n, rb_ascii8bit_encoding());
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

// ruby doesn't really have a concept of a byte array so store it as
// an 8-bit string instead; it's either that or a regular array of
// numbers, but the latter is markedly less efficient, storage-wise
static void des_arraybuffer(void *arg, const void *s, size_t n)
{
    put(arg, rb_enc_str_new((char *)s, n, rb_ascii8bit_encoding()));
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
    VALUE error, h, message, stack, cause, newline;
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
    if (NIL_P(message))
        message = rb_str_new_cstr("JS exception");
    if (!NIL_P(stack)) {
        newline = rb_str_new_cstr("\n");
        message = rb_funcall(message, rb_intern("concat"), 2, newline, stack);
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

    Check_Type(v, T_STRING);
    e = rb_enc_get(v);
    p = RSTRING_PTR(v);
    n = RSTRING_LEN(v);
    if (e) {
        if (!strcmp(e->name, "ISO-8859-1"))
            return ser_string8(s, p, n);
        if (!strcmp(e->name, "UTF-16LE"))
            return ser_string16(s, p, n);
    }
    return ser_string(s, p, n);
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

static int serialize1(Ser *s, VALUE refs, VALUE v, int depth)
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
                    if (serialize1(s, refs, rb_ary_entry(v, i), depth + 1))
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
                a = rb_ary_new();
                n = rb_hash_size_num(v);
                rb_hash_aset(refs, obj_id, LONG2FIX(s->next_id));
                rb_hash_foreach(v, collect, a);
                for (i = 0; i < 2*n; i += 2) {
                    t = rb_ary_entry(a, i);
                    switch (TYPE(t)) {
                    case T_FIXNUM:
                    case T_STRING:
                    case T_SYMBOL:
                        continue;
                    }
                    break;
                }
                if (i == 2*n) {
                    ser_object_begin(s);
                    for (i = 0; i < 2*n; i += 2) {
                        if (serialize1(s, refs, rb_ary_entry(a, i+0), depth + 1))
                            return -1;
                        if (serialize1(s, refs, rb_ary_entry(a, i+1), depth + 1))
                            return -1;
                    }
                    ser_object_end(s, n);
                } else {
                    return bail(&s->err, "TODO serialize as Map");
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
        if (date_time_class == CLASS_OF(v)) {
            v = rb_funcall(v, rb_intern("to_time"), 0);
        } else if (date_class == CLASS_OF(v)) {
            v = rb_funcall(v, rb_intern("to_time"), 0);
        }
        if (rb_cTime == CLASS_OF(v)) {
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
        if (rb_respond_to(v, rb_intern("to_time"))) {
            v = rb_funcall(v, rb_intern("to_time"), 0);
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
    return serialize1(s, rb_hash_new(), v, 0);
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

static void host_v8_reply(Context *c, const uint8_t *p, size_t n);

static void *v8_watchdog(void *arg)
{
    struct timespec deadline;
    Context *c;

    c = arg;
    deadline = deadline_ms(c->timeout);
    pthread_mutex_lock(&c->wd.mtx);
    for (;;) {
        if (c->wd.cancel)
            break;
        pthread_cond_timedwait(&c->wd.cv, &c->wd.mtx, &deadline);
        if (c->wd.cancel)
            break;
        if (deadline_exceeded(deadline)) {
            engine_api.v8_terminate_watchdog(c->pst);
            pthread_mutex_unlock(&c->wd.mtx);
            return c; // deadline expired
        }
    }
    pthread_mutex_unlock(&c->wd.mtx);
    return NULL;
}

static bool v8_start_watchdog(Context *c)
{
    int r;

    if (c->timeout <= 0 || c->wd.active) return false;
    r = pthread_create(&c->wd.thread, NULL, v8_watchdog, c);
    if (r) {
        fprintf(stderr, "mini_racer: watchdog: pthread_create: %s\n", strerror(r));
        fflush(stderr);
        return false;
    }
    c->wd.active = true;
    return true;
}

static bool v8_join_watchdog(Context *c)
{
    void *expired = NULL;

    pthread_mutex_lock(&c->wd.mtx);
    c->wd.cancel = 1;
    pthread_cond_signal(&c->wd.cv);
    pthread_mutex_unlock(&c->wd.mtx);
    pthread_join(c->wd.thread, &expired);
    if (expired)
        engine_api.v8_cancel_watchdog_termination(c->pst);
    c->wd.cancel = 0;
    c->wd.active = false;
    return expired != NULL;
}

static void v8_timedwait(Context *c, const uint8_t *p, size_t n,
                         void (*func)(struct State *pst, const uint8_t *p, size_t n))
{
    bool owns_watchdog = v8_start_watchdog(c);
    func(c->pst, p, n);
    if (owns_watchdog && v8_join_watchdog(c) && c->wd.pump_recovery) {
        // Give the callback and the rest of the pump one fresh timeout window.
        // The enclosing pump joins this watchdog, not the nested eval/call.
        v8_start_watchdog(c);
    }
}

static void v8_dispatch_pump(Context *c)
{
    bool owns_recovery = !c->wd.active && !c->wd.pump_recovery;
    if (owns_recovery) c->wd.pump_recovery = true;
    engine_api.v8_pump_message_loop(c->pst);
    if (owns_recovery) {
        if (c->wd.active) v8_join_watchdog(c);
        c->wd.pump_recovery = false;
    }
}

static void dispatch1(Context *c, const uint8_t *p, size_t n)
{
    uint8_t b;

    assert(n > 0);
    switch (*p) {
    case 'A': return engine_api.v8_attach(c->pst, p+1, n-1);
    case 'C': return v8_timedwait(c, p+1, n-1, engine_api.v8_call);
    case 'D': return v8_timedwait(c, p+1, n-1, engine_api.v8_call_await);
    case 'E': return v8_timedwait(c, p+1, n-1, engine_api.v8_eval);
    case 'F': return v8_timedwait(c, p+1, n-1, engine_api.v8_eval_await);
    case 'H': return engine_api.v8_heap_snapshot(c->pst);
    case 'M': return engine_api.v8_perform_microtask_checkpoint(c->pst);
    case 'P': return v8_dispatch_pump(c);
    case 'S': return engine_api.v8_heap_stats(c->pst);
    case 'T': return engine_api.v8_snapshot(c->pst, p+1, n-1);
    case 'W': return engine_api.v8_warmup(c->pst, p+1, n-1);
    case 'L':
        b = 0;
        host_v8_reply(c, &b, 1); // doesn't matter what as long as it's not empty
        return engine_api.v8_low_memory_notification(c->pst);
    }
    fprintf(stderr, "mini_racer: bad request %02x\n", *p);
    fflush(stderr);
}

static void dispatch_buf(Context *c, Buf *req)
{
    Buf local_req;

    // Called with Context.mtx held. Release it while V8 runs so an rb_nogvl
    // UBF can wake the Ruby thread to process interrupts with
    // rb_thread_check_ints(), without forcing termination first. Move the
    // request out first so cancellation cannot free a buffer V8 is reading.
    buf_move(req, &local_req);
    buf_reset(&c->res);
    c->res_ready = 0;
    pthread_mutex_unlock(&c->mtx);
    dispatch1(c, local_req.buf, local_req.len);
    pthread_mutex_lock(&c->mtx);
    buf_reset(&local_req);
    c->res_ready = 1;
    pthread_cond_signal(&c->cv);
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
            if (c->idle_gc > 0) {
                deadline = deadline_ms(c->idle_gc);
                pthread_cond_timedwait(&c->cv, &c->mtx, &deadline);
                // |res_ready| means that a ruby thread can still access |pst|
                if (deadline_exceeded(deadline) && !issued_idle_gc && !c->res_ready) {
                    pthread_mutex_unlock(&c->mtx); // can take long
                    engine_api.v8_low_memory_notification(c->pst);
                    pthread_mutex_lock(&c->mtx);
                    issued_idle_gc = true;
                }
            } else {
                pthread_cond_wait(&c->cv, &c->mtx);
            }
            continue; // new request, spurious wakeup or quit signal
        }
        dispatch(c);
        issued_idle_gc = false;
        pthread_cond_signal(&c->cv);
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
}

// only called when inside v8_call, v8_eval (and their await variants),
// or v8_pump_message_loop
static void host_v8_roundtrip(Context *c, const uint8_t **p, size_t *n)
{
    pthread_mutex_lock(&c->mtx);
    buf_reset(&c->v8_req);
    if (c->res.len)
        c->res_ready = 1;
    pthread_cond_signal(&c->cv);
    while (!c->req.len && !atomic_load(&c->quit))
        pthread_cond_wait(&c->cv, &c->mtx);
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

static void host_v8_reply(Context *c, const uint8_t *p, size_t n)
{
    pthread_mutex_lock(&c->mtx);
    buf_put(&c->res, p, n);
    pthread_mutex_unlock(&c->mtx);
}

static void v8_once_init_cb(void)
{
    Buf local_flags;
    int is_single_threaded;

    atomic_store(&v8_init_pid, (long)getpid());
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
    atomic_store(&v8_init_done, 1);
}

static void v8_once_init(void)
{
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, v8_once_init_cb);
}

// Returns an error if this process can't create contexts. The default platform
// has worker threads, which don't exist in a forked child, and V8 can't be
// initialized twice. The single-threaded platform has none.
static int v8_check_fork(void)
{
    long pid;

    pid = atomic_load(&v8_init_pid);
    if (!pid || pid == (long)getpid())
        return 0;
    if (!atomic_load(&v8_init_done))
        return FORK_INIT_ERROR;
    return single_threaded ? 0 : FORK_PLATFORM_ERROR;
}

static void *v8_thread_start(void *arg)
{
    Context *c;

    c = arg;
    barrier_wait(&c->early_init);
    v8_once_init();
    engine_api.v8_thread_init(c, c->snapshot.buf, c->snapshot.len, c->max_memory, c->verbose_exceptions);
    pthread_mutex_lock(&c->mtx);
    while (c->quit < 2)
        pthread_cond_wait(&c->cv, &c->mtx);
    context_destroy(c);
    return NULL;
}

static VALUE deserialize1(DesCtx *d, const uint8_t *p, size_t n)
{
    char err[64];

    if (des(&err, p, n, d))
        rb_raise(runtime_error, "%s", err);
    if (*d->err)
        rb_raise(runtime_error, "%s", d->err);
    if (d->tos != d->stack) // should not happen
        rb_raise(runtime_error, "parse stack not empty");
    return d->tos->a;
}

static VALUE deserialize(VALUE arg)
{
    struct rendezvous_des *a;
    Buf *b;

    a = (void *)arg;
    b = a->res;
    return deserialize1(a->d, b->buf, b->len);
}

// called with |rr_mtx| and GVL held; can raise exception
static VALUE rendezvous_callback_do(VALUE arg)
{
    struct rendezvous_nogvl *a;
    VALUE func, args;
    Context *c;
    DesCtx d;
    Buf *b;
    long id;

    a = (void *)arg;
    b = a->res;
    c = a->context;
    assert(b->len > 0);
    assert(*b->buf == 'c');
    DesCtx_init(&d);
    args = deserialize1(&d, b->buf+1, b->len-1); // skip 'c' marker
    func = rb_ary_pop(args); // callback id
    if (!RB_INTEGER_TYPE_P(func))
        rb_raise(runtime_error, "bad callback id");
    id = NUM2LONG(func);
    if (id < 0 || id >= RARRAY_LEN(c->procs))
        rb_raise(runtime_error, "bad callback id");
    func = rb_ary_entry(c->procs, id);
    return rb_funcall2(func, rb_intern("call"), RARRAY_LENINT(args), RARRAY_PTR(args));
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

// called after rb_protect caught something
static VALUE callback_exception(struct rendezvous_nogvl *a, int state)
{
    VALUE exception = rb_errinfo();
    if (RB_TYPE_P(exception, T_OBJECT) &&
        rb_obj_is_kind_of(exception, rb_eException)) {
        rb_set_errinfo(Qnil);
        return exception;
    }
    // JS must not go on after Thread#kill, throw, etc., like it can after an
    // exception. rendezvous_no_des_body stops it and continues the jump. That
    // needs errinfo as it is now, so don't touch it, or run ruby code, until then.
    a->jump_tag = state;
    return Qnil;
}

static VALUE callback_internal_error(VALUE message)
{
    return rb_exc_new_cstr(internal_error, (const char *)message);
}

// called with |rr_mtx| and GVL held; |mtx| is unlocked
// callback data is in |a->res|, serialized result goes in |a->req|
static void *rendezvous_callback(void *arg)
{
    struct rendezvous_nogvl *a;
    struct callback_serialize_args args;
    const char *err;
    Context *c;
    int exc;
    VALUE r;
    Ser s;

    a = arg;
    c = a->context;
    r = rb_protect(rendezvous_callback_do, (VALUE)a, &exc);
    if (exc) {
        c->exception = callback_exception(a, exc);
        goto fail;
    }
    ser_init1(&s, 'c'); // callback reply
    args.ser = &s;
    args.value = r;
    r = rb_protect(callback_serialize, (VALUE)&args, &exc);
    if (exc) {
        // A Ruby conversion hook, Check_Type(), or stack overflow escaped
        // serialize().  Keep the V8 thread waiting for a reply and turn it
        // into a normal callback exception instead.
        c->exception = callback_exception(a, exc);
        ser_reset(&s);
        goto fail;
    }
    if (NUM2INT(r)) {
        VALUE exception = rb_protect(callback_internal_error,
                                     (VALUE)s.err, &exc);
        if (exc) {
            c->exception = callback_exception(a, exc);
        } else {
            c->exception = exception;
        }
        ser_reset(&s);
        goto fail;
    }
out:
    buf_move(&s.b, a->req);
    return NULL;
fail:
    ser_init0(&s);   // ruby exception pending
    w_byte(&s, 'e'); // send ruby error message to v8 thread
    r = Qnil;
    if (!NIL_P(c->exception)) {
        VALUE original_exception = c->exception;
        r = rb_protect(callback_exception_to_s, c->exception, &exc);
        if (exc) {
            callback_exception(a, exc);
            r = Qnil;
        }
        // to_s can re-enter the context and consume c->exception. Keep the
        // original callback exception for the eventual Ruby-side re-raise.
        c->exception = original_exception;
    }
    if (NIL_P(r)) {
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
    Context *c;

    c = arg;
    pthread_mutex_lock(&c->mtx);
    for (;;) {
        while (!c->req.len && atomic_load(&c->quit) < 1)
            pthread_cond_wait(&c->cv, &c->mtx);
        if (atomic_load(&c->quit) >= 1)
            break;
        engine_api.v8_single_threaded_enter(c->pst, c, dispatch);
        pthread_cond_signal(&c->cv);
    }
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
    if (c->pid == pid)
        return 0;
    if (!c->single_threaded_thr_started)
        goto out;
    if (c->depth || c->req.len || c->res.len)
        return FORK_BUSY_ERROR;

    if ((r = pthread_condattr_init(&cattr)))
        return r;
#ifndef __APPLE__
    pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC);
#endif
    r = pthread_cond_init(&c->cv, &cattr);
    pthread_condattr_destroy(&cattr);
    if (r)
        return r;

    c->single_threaded_thr_started = 0;
out:
    c->pid = pid;
    return 0;
}

// The v8 thread of an inherited context doesn't exist in this process and the
// locks and V8 state it left behind can't be touched. Called with GVL held.
static int context_inherited_default(Context *c)
{
    return !single_threaded && c->pid != getpid();
}

// Returns an error if this process can't use |c|. Called with GVL held.
static int context_recover_after_fork(Context *c)
{
    if (single_threaded)
        return single_threaded_recover_after_fork(c);
    return context_inherited_default(c) ? FORK_CONTEXT_ERROR : 0;
}

// called with |mtx| held
static int single_threaded_runner_start(Context *c)
{
    pthread_attr_t attr;
    int r;

    if (c->single_threaded_thr_started)
        return 0;
    if ((r = pthread_attr_init(&attr)))
        return r;
    // V8 uses almost 1 MiB, more than the default on macOS and with musl
    pthread_attr_setstacksize(&attr, 2<<20); // 2 MiB
    r = pthread_create(&c->single_threaded_thr, &attr, single_threaded_runner, c);
    pthread_attr_destroy(&attr);
    if (!r)
        c->single_threaded_thr_started = 1;
    return r;
}

static void rendezvous_release(struct rendezvous_nogvl *a)
{
    Context *c;

    atomic_store(&a->active, 0);
    if (!a->has_rr_mtx)
        return;
    c = a->context;
    c->depth--;
    a->has_rr_mtx = 0;
    pthread_mutex_unlock(&c->rr_mtx);
    mini_racer_operation_leave();
}

static inline void *rendezvous_nogvl(void *arg)
{
    struct rendezvous_nogvl *a;
    Context *c;
    int r;

    a = arg;
    c = a->context;
    if (!a->started) {
        if ((r = mini_racer_operation_enter_nogvl(&a->interrupted, 0)))
            return (void *)(intptr_t)r;
        pthread_mutex_lock(&c->rr_mtx);
        a->has_rr_mtx = 1;
        if (c->depth > 0 && c->depth%50 == 0) { // TODO stop steep recursion
            fprintf(stderr, "mini_racer: deep js->ruby->js recursion, depth=%d\n", c->depth);
            fflush(stderr);
        }
        c->depth++;
        a->started = 1;
    }

next:
    atomic_store(&a->active, 1);
    pthread_mutex_lock(&c->mtx);
    if (atomic_load(&c->quit)) {
        buf_reset(a->req);
        pthread_mutex_unlock(&c->mtx);
        a->finished = 1;
        rendezvous_release(a);
        return (void *)(intptr_t)ECANCELED;
    }
    if (a->req->len) {
        assert(c->req.len == 0);
        assert(!c->res_ready);
        buf_move(a->req, &c->req); // v8 thread takes ownership of req
        if (single_threaded) {
            r = single_threaded_runner_start(c);
            if (r) {
                buf_move(&c->req, a->req);
                pthread_mutex_unlock(&c->mtx);
                a->finished = 1;
                rendezvous_release(a);
                return (void *)(intptr_t)r;
            }
        }
        pthread_cond_signal(&c->cv);
    }
    while (!c->res_ready && !atomic_load(&a->interrupted) && !atomic_load(&c->quit))
        pthread_cond_wait(&c->cv, &c->mtx);
    if (!c->res_ready && atomic_load(&a->interrupted)) {
        atomic_store(&a->active, 0);
        pthread_mutex_unlock(&c->mtx);
        return (void *)(intptr_t)EINTR;
    }
    if (atomic_load(&c->quit)) { // the response can be from interrupted JS
        buf_reset(a->req);
        pthread_mutex_unlock(&c->mtx);
        a->finished = 1;
        rendezvous_release(a);
        return (void *)(intptr_t)ECANCELED;
    }
    buf_move(&c->res, a->res);
    c->res_ready = 0;
    pthread_cond_broadcast(&c->cv);
    pthread_mutex_unlock(&c->mtx);
    atomic_store(&a->active, 0);
    if (*a->res->buf == 'c') { // js -> ruby callback?
        rb_thread_call_with_gvl(rendezvous_callback, a);
        buf_reset(a->res);
        if (a->jump_tag)
            return (void *)(intptr_t)EINTR;
        if (atomic_load(&c->quit)) {
            buf_reset(a->req);
            a->finished = 1;
            rendezvous_release(a);
            return (void *)(intptr_t)ECANCELED;
        }
        goto next;
    }
    a->finished = 1;
    rendezvous_release(a);
    return NULL;
}

static void rendezvous_ubf(void *arg)
{
    struct rendezvous_nogvl *a;
    Context *c;

    a = arg;
    if (!atomic_load(&a->active))
        return;
    c = a->context;
    // without the lock, the wakeup gets lost if the thread is about to wait
    pthread_mutex_lock(&c->mtx);
    atomic_store(&a->interrupted, 1);
    pthread_cond_broadcast(&c->cv);
    pthread_mutex_unlock(&c->mtx);
    mini_racer_pause_wakeup_all(); // it can also be waiting for the pause to end
}

static void *rendezvous_cancel_nogvl(void *arg)
{
    // Reply to any pending JS->Ruby callback with an 'e' marker plus message
    // so V8 throws, unwinds, and reaches its normal termination cleanup.
    static const uint8_t terminated[] = "eterminated";
    struct rendezvous_nogvl *a;
    Context *c;

    a = arg;
    c = a->context;
    atomic_store(&a->active, 0);
    pthread_mutex_lock(&c->mtx);
    if (c->pst)
        engine_api.v8_terminate_interrupt(c->pst);
    if (a->req->len) // v8 still waits for the callback that set |jump_tag|
        buf_move(a->req, &c->req);
    pthread_cond_broadcast(&c->cv);
    while (!atomic_load(&c->quit)) {
        while (!c->res_ready && !atomic_load(&c->quit))
            pthread_cond_wait(&c->cv, &c->mtx);
        if (!c->res_ready)
            break;
        if (c->res.len && *c->res.buf != 'c')
            break;
        buf_reset(&c->res);
        c->res_ready = 0;
        buf_reset(&c->req);
        buf_put(&c->req, terminated, sizeof(terminated) - 1);
        pthread_cond_signal(&c->cv);
    }
    // Leave |v8_req| alone. If another thread disposed the context, v8 can still
    // be reading it, and has to stay terminated so that the v8 thread exits.
    buf_reset(&c->req);
    buf_reset(&c->res);
    c->res_ready = 0;
    if (!atomic_load(&c->quit))
        engine_api.v8_cancel_interrupt_termination(c->pst);
    pthread_cond_broadcast(&c->cv);
    pthread_mutex_unlock(&c->mtx);
    a->finished = 1;
    rendezvous_release(a);
    return NULL;
}

static VALUE rendezvous_no_des_body(VALUE arg)
{
    struct rendezvous_nogvl *a;
    void *r;

    a = (void *)arg;
    for (;;) {
        // Let the UBF wake this wait without deciding why Ruby interrupted it.
        // Back under the GVL, rb_thread_check_ints() runs signal traps and
        // raises real asynchronous exceptions (Timeout, Thread#raise, kill).
        atomic_store(&a->interrupted, 0);
        atomic_store(&a->active, 1);
        r = rb_nogvl(rendezvous_nogvl, a, rendezvous_ubf, a, RB_NOGVL_INTR_FAIL);
        atomic_store(&a->active, 0);
        if (a->jump_tag)
            rb_jump_tag(a->jump_tag); // rendezvous_no_des_ensure stops v8
        if (a->finished || (r && (int)(intptr_t)r != EINTR))
            return LONG2NUM((long)(intptr_t)r);
        rb_thread_check_ints();
    }
}

static VALUE rendezvous_cancel(VALUE arg)
{
    rb_nogvl(rendezvous_cancel_nogvl, (void *)arg, NULL, NULL, 0);
    return Qnil;
}

static VALUE rendezvous_no_des_ensure(VALUE arg)
{
    struct rendezvous_nogvl *a;
    int state, jump_tag;

    a = (void *)arg;
    jump_tag = 0;
    // rb_nogvl raises pending interrupts before it calls the function. Retry
    // until it did, or |rr_mtx| stays locked, and then continue the last one.
    while (a->started && !a->finished) {
        rb_protect(rendezvous_cancel, arg, &state);
        if (state)
            jump_tag = state;
    }
    buf_reset(a->req);
    if (jump_tag)
        rb_jump_tag(jump_tag);
    return Qnil;
}

static void rendezvous_no_des(Context *c, Buf *req, Buf *res)
{
    int r;
    VALUE rv;
    struct rendezvous_nogvl a;

    if (!c->initialized) {
        buf_reset(req);
        rb_raise(mini_racer_error, "uninitialized context");
    }
    if (atomic_load(&c->quit)) {
        buf_reset(req);
        rb_raise(context_disposed_error, "disposed context");
    }
    if ((r = context_recover_after_fork(c))) {
        buf_reset(req);
        goto fail;
    }
    mini_racer_pause_recover_after_fork();
    a.context = c;
    a.req = req;
    a.res = res;
    atomic_init(&a.active, 0);
    atomic_init(&a.interrupted, 0);
    a.started = 0;
    a.finished = 0;
    a.has_rr_mtx = 0;
    a.jump_tag = 0;
    rv = rb_ensure(rendezvous_no_des_body, (VALUE)&a,
                   rendezvous_no_des_ensure, (VALUE)&a);
    r = NUM2INT(rv);
    if (r == ECANCELED)
        rb_raise(context_disposed_error, "disposed context");
    if (!r)
        return;
fail:
    raise_errno("MiniRacer operation", r);
}

// send request to & receive reply from v8 thread; takes ownership of |req|
// can raise exceptions and longjmp away but won't leak |req|
static VALUE rendezvous1(Context *c, Buf *req, DesCtx *d)
{
    VALUE r;
    Buf res;
    int exc;

    rendezvous_no_des(c, req, &res); // takes ownership of |req|
    r = c->exception;
    c->exception = Qnil;
    // if js land didn't handle exception from ruby callback, re-raise it now
    if (res.len == 1 && *res.buf == 'e') {
        if (NIL_P(r))
            rb_raise(context_disposed_error, "disposed context");
        rb_exc_raise(r);
    }
    r = rb_protect(deserialize, (VALUE)&(struct rendezvous_des){d, &res}, &exc);
    buf_reset(&res);
    // Thread#kill and throw are not exception objects. Propagate the original
    // Ruby jump after releasing the wire buffer, including for ordinary raises.
    if (exc)
        rb_jump_tag(exc);
    return r;
}

static VALUE rendezvous(Context *c, Buf *req)
{
    DesCtx d;

    DesCtx_init(&d);
    return rendezvous1(c, req, &d);
}

static void raise_exception_with_message(VALUE klass, VALUE e)
{
    long n;
    VALUE message, stack = Qnil;

    if (RB_TYPE_P(e, T_ARRAY)) {
        stack = rb_ary_entry(e, 1);
        e = rb_ary_entry(e, 0);
    }
    if (NIL_P(e))
        return;
    e = StringValue(e);
    n = RSTRING_LEN(e);
    if (n == 0 || RSTRING_PTR(e)[0] == NO_ERROR)
        return;
    message = rb_str_subseq(e, 1, n - 1);
    if (!NIL_P(stack)) {
        if (klass == runtime_error) {
            VALUE args[] = {message, stack};
            rb_exc_raise(rb_class_new_instance(2, args, klass));
        }
        // SnapshotError retains its existing combined message/stack format.
        if (RSTRING_LEN(stack)) {
            rb_str_cat_cstr(message, "\n");
            rb_str_append(message, stack);
        }
    }
    rb_exc_raise(rb_exc_new_str(klass, message));
}

static void handle_exception(VALUE e)
{
    const char *s;
    VALUE klass, message;
    long n;

    if (NIL_P(e))
        return;
    message = RB_TYPE_P(e, T_ARRAY) ? rb_ary_entry(e, 0) : e;
    message = StringValue(message);
    n = RSTRING_LEN(message);
    if (n == 0)
        return;
    s = RSTRING_PTR(message);
    switch ((unsigned char)*s) {
    case NO_ERROR:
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
        rb_raise(internal_error, "bad error class %02x", (unsigned char)*s);
    }
    raise_exception_with_message(klass, e);
}

static VALUE context_alloc(VALUE klass)
{
    pthread_mutexattr_t mattr;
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
    c->exception = Qnil;
    c->procs = procs;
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
    cause = "pthread_mutexattr_init";
    if ((r = pthread_mutexattr_init(&mattr)))
        goto fail1;
    pthread_mutexattr_settype(&mattr, PTHREAD_MUTEX_RECURSIVE);
    cause = "pthread_mutex_init";
    r = pthread_mutex_init(&c->rr_mtx, &mattr);
    pthread_mutexattr_destroy(&mattr);
    if (r)
        goto fail1;
    if (pthread_mutex_init(&c->mtx, NULL))
        goto fail2;
    cause = "pthread_cond_init";
    if ((r = pthread_cond_init(&c->cv, &cattr)))
        goto fail3;
    cause = "pthread_mutex_init";
    if ((r = pthread_mutex_init(&c->wd.mtx, NULL)))
        goto fail4;
    cause = "pthread_cond_init";
    if (pthread_cond_init(&c->wd.cv, &cattr))
        goto fail5;
    cause = "barrier_init";
    if ((r = barrier_init(&c->early_init, 2)))
        goto fail6;
    cause = "barrier_init";
    if ((r = barrier_init(&c->late_init, 2)))
        goto fail7;
    pthread_condattr_destroy(&cattr);
    self = TypedData_Wrap_Struct(klass, &context_type, c);
    RB_GC_GUARD(procs); // allocating |self| can run the gc, which can't see |c| yet
    return self;
fail7:
    barrier_destroy(&c->early_init);
fail6:
    pthread_cond_destroy(&c->wd.cv);
fail5:
    pthread_mutex_destroy(&c->wd.mtx);
fail4:
    pthread_cond_destroy(&c->cv);
fail3:
    pthread_mutex_destroy(&c->mtx);
fail2:
    pthread_mutex_destroy(&c->rr_mtx);
fail1:
    pthread_condattr_destroy(&cattr);
fail0:
    free(c);
    rb_raise(runtime_error, "%s: %s", cause, strerror(r));
    return Qnil; // pacify compiler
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
    if (c->single_threaded_thr_started) {
        pthread_mutex_lock(&c->mtx);
        atomic_store(&c->quit, 2);
        pthread_cond_signal(&c->cv);
        pthread_mutex_unlock(&c->mtx);
        pthread_join(c->single_threaded_thr, NULL);
    }
    if (c->pst)
        engine_api.v8_single_threaded_dispose(c->pst);
    pthread_mutex_lock(&c->mtx);
    context_destroy(c);
    return NULL;
}

static void context_free(void *arg)
{
    Context *c;

    c = arg;
    if (!c->initialized) {
        pthread_mutex_lock(&c->mtx);
        context_destroy(c);
        return;
    }
    if (context_inherited_default(c)) {
        context_abandon(c);
    } else if (single_threaded) {
        // Free synchronously. A detached cleanup thread can race normal Ruby
        // process shutdown and trip glibc malloc corruption checks while V8 is
        // tearing down single-threaded contexts.
        context_free_do(c);
    } else {
        pthread_mutex_lock(&c->mtx);
        c->quit = 2; // 2 = v8 thread frees
        pthread_cond_signal(&c->cv);
        pthread_mutex_unlock(&c->mtx);
    }
}

static void context_abandon(Context *c)
{
    buf_reset(&c->snapshot);
    buf_reset(&c->req);
    buf_reset(&c->res);
    buf_reset(&c->v8_req);
    free(c);
}

// can run on the v8 thread, don't call into ruby; see also context_alloc
static void context_destroy(Context *c)
{
    pthread_mutex_unlock(&c->mtx);
    pthread_mutex_destroy(&c->mtx);
    pthread_cond_destroy(&c->cv);
    barrier_destroy(&c->early_init);
    barrier_destroy(&c->late_init);
    pthread_mutex_destroy(&c->wd.mtx);
    pthread_cond_destroy(&c->wd.cv);
    buf_reset(&c->snapshot);
    buf_reset(&c->req);
    buf_reset(&c->res);
    buf_reset(&c->v8_req);
    free(c);
}

static void context_mark(void *arg)
{
    Context *c;

    c = arg;
    rb_gc_mark(c->procs);
    rb_gc_mark(c->exception);
}

static size_t context_size(const void *arg)
{
    const Context *c = arg;
    return sizeof(*c);
}

static VALUE context_attach(VALUE self, VALUE name, VALUE proc)
{
    Context *c;
    VALUE e;
    Ser s;
    long id;

    TypedData_Get_Struct(self, Context, &context_type, c);
    if (!c->initialized)
        rb_raise(mini_racer_error, "uninitialized context");
    id = RARRAY_LEN(c->procs);
    if (id > INT32_MAX)
        rb_raise(runtime_error, "too many callbacks");
    // request is (A)ttach, [name, id] array
    ser_init1(&s, 'A');
    ser_array_begin(&s, 2);
    add_string(&s, name);
    ser_int(&s, id);
    ser_array_end(&s, 2);
    rb_ary_push(c->procs, proc);
    // response is an exception or undefined
    e = rendezvous(c, &s.b);
    handle_exception(e);
    return Qnil;
}

static void *context_dispose_do(void *arg)
{
    Context *c;
    int busy;

    c = arg;
    // |rr_mtx| is recursive. If we get it while |depth| > 0, then we're inside a
    // callback of this context, and v8 can't stop before that callback returns.
    if (!pthread_mutex_trylock(&c->rr_mtx)) {
        busy = c->depth > 0;
        pthread_mutex_unlock(&c->rr_mtx);
        if (busy)
            return (void *)(intptr_t)EBUSY;
    }
    pthread_mutex_lock(&c->mtx);
    if (!atomic_load(&c->quit)) { // else another thread got here first
        atomic_store(&c->quit, 1);
        if (c->pst)
            engine_api.v8_terminate_execution(c->pst);
        pthread_cond_broadcast(&c->cv); // both sides can be waiting
        if (c->single_threaded_thr_started) {
            pthread_mutex_unlock(&c->mtx);
            pthread_join(c->single_threaded_thr, NULL);
            pthread_mutex_lock(&c->mtx);
            c->single_threaded_thr_started = 0;
            pthread_cond_broadcast(&c->cv);
        }
    }
    // no thread may be left when this returns, or it's not safe to fork
    while (c->single_threaded_thr_started)
        pthread_cond_wait(&c->cv, &c->mtx);
    pthread_mutex_unlock(&c->mtx);
    return NULL;
}

static VALUE context_dispose_body(VALUE arg)
{
    Context *c;
    void *p;
    int r;

    c = (void *)arg;
    if ((r = context_recover_after_fork(c)))
        goto fail;
    // no unblock function: it already stops v8, so it doesn't wait for long
    p = rb_thread_call_without_gvl(context_dispose_do, c, NULL, NULL);
    r = (int)(intptr_t)p;
    if (!r)
        return Qnil;
fail:
    raise_errno("context dispose", r);
    return Qnil; // pacify compiler
}

static VALUE context_dispose(VALUE self)
{
    Context *c;

    TypedData_Get_Struct(self, Context, &context_type, c);
    if (!c->initialized || context_inherited_default(c)) {
        atomic_store(&c->quit, 1); // there's nothing to stop in this process
        return Qnil;
    }
    mini_racer_operation_enter(1);
    rb_ensure(context_dispose_body, (VALUE)c, mini_racer_operation_leave_ensure, Qnil);
    RB_GC_GUARD(self); // other threads can run the gc while this one waits
    return Qnil;
}

static VALUE context_stop(VALUE self)
{
    Context *c;
    int r;

    TypedData_Get_Struct(self, Context, &context_type, c);
    if (!c->initialized)
        rb_raise(mini_racer_error, "uninitialized context");
    if (atomic_load(&c->quit))
        rb_raise(context_disposed_error, "disposed context");
    if ((r = context_recover_after_fork(c)))
        raise_errno("context stop", r);
    // can't deadlock: the v8 thread doesn't hold |mtx| while it runs JS
    pthread_mutex_lock(&c->mtx);
    if (c->pst)
        engine_api.v8_terminate_execution(c->pst);
    pthread_mutex_unlock(&c->mtx);
    return Qnil;
}

static VALUE context_call_common(int argc, VALUE *argv, VALUE self, char op)
{
    VALUE name, args;
    VALUE a, e;
    Context *c;
    Ser s;

    TypedData_Get_Struct(self, Context, &context_type, c);
    rb_scan_args(argc, argv, "1*", &name, &args);
    Check_Type(name, T_STRING);
    rb_ary_unshift(args, name);
    // request is (C)all or (D) call_await, [name, args...] array
    ser_init1(&s, op);
    if (serialize(&s, args)) {
        ser_reset(&s);
        rb_raise(runtime_error, "Context.call: %s", s.err);
    }
    // response is [result, err] array
    a = rendezvous(c, &s.b); // takes ownership of |s.b|
    e = rb_ary_pop(a);
    handle_exception(e);
    return rb_ary_pop(a);
}

static VALUE context_call(int argc, VALUE *argv, VALUE self)
{
    return context_call_common(argc, argv, self, 'C');
}

static VALUE context_call_await(int argc, VALUE *argv, VALUE self)
{
    return context_call_common(argc, argv, self, 'D');
}

static VALUE context_eval_common(int argc, VALUE *argv, VALUE self, char op)
{
    VALUE a, e, source, filename, kwargs;
    bool is_module;
    Context *c;
    Ser s;

    TypedData_Get_Struct(self, Context, &context_type, c);
    filename = Qnil;
    is_module = false;
    rb_scan_args(argc, argv, "1:", &source, &kwargs);
    Check_Type(source, T_STRING);
    if (!NIL_P(kwargs)) {
        filename = rb_hash_aref(kwargs, rb_id2sym(rb_intern("filename")));
        is_module = RTEST(rb_hash_aref(kwargs, rb_id2sym(rb_intern("module"))));
    }
    if (is_module && op != 'F')
        rb_raise(rb_eArgError, "module: true requires eval_await");
    if (NIL_P(filename))
        filename = rb_str_new_cstr("<eval>");
    Check_Type(filename, T_STRING);
    // request is (E)val or (F) eval_await, [filename, source, is_module] array
    ser_init1(&s, op);
    ser_array_begin(&s, 3);
    add_string(&s, filename);
    add_string(&s, source);
    ser_bool(&s, is_module);
    ser_array_end(&s, 3);
    // response is [result, errname] array
    a = rendezvous(c, &s.b); // takes ownership of |s.b|
    e = rb_ary_pop(a);
    handle_exception(e);
    return rb_ary_pop(a);
}

static VALUE context_eval(int argc, VALUE *argv, VALUE self)
{
    return context_eval_common(argc, argv, self, 'E');
}

static VALUE context_eval_await(int argc, VALUE *argv, VALUE self)
{
    return context_eval_common(argc, argv, self, 'F');
}

static VALUE context_heap_stats(VALUE self)
{
    VALUE a, h, k, v;
    Context *c;
    int i, n;
    Buf b;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&b);
    buf_putc(&b, 'S');     // (S)tats, returns object
    h = rendezvous(c, &b); // takes ownership of |b|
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

static VALUE context_heap_snapshot(VALUE self)
{
    Buf req, res;
    Context *c;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&req);
    buf_putc(&req, 'H');              // (H)eap snapshot, returns plain bytes
    rendezvous_no_des(c, &req, &res); // takes ownership of |req|
    return rb_ensure(heap_snapshot_to_str, (VALUE)&res,
                     buf_reset_ensure, (VALUE)&res);
}

static VALUE context_perform_microtask_checkpoint(VALUE self)
{
    Context *c;
    Buf b;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&b);
    buf_putc(&b, 'M');        // (M)icrotask checkpoint, returns nil
    return rendezvous(c, &b); // takes ownership of |b|
}

static VALUE context_pump_message_loop(VALUE self)
{
    Context *c;
    Buf b;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&b);
    buf_putc(&b, 'P');        // (P)ump, returns bool
    return rendezvous(c, &b); // takes ownership of |b|
}

static VALUE context_low_memory_notification(VALUE self)
{
    Buf req, res;
    Context *c;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&req);
    buf_putc(&req, 'L');              // (L)ow memory notification, returns nothing
    rendezvous_no_des(c, &req, &res); // takes ownership of |req|
    buf_reset(&res);
    return Qnil;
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
    // don't touch |flags_mtx| if it's possibly inherited from the parent process
    if (atomic_load(&v8_init_pid))
        return 0;
    pthread_mutex_lock(&flags_mtx);
    if (!flags.buf)
        buf_init(&flags);
    ok = (*flags.buf != 1);
    if (ok) {
        buf_put(&flags, p, 1+strlen(p)); // include trailing \0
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

static VALUE platform_fork_safety_status(VALUE klass)
{
    const char *status;

    (void)klass;
    if (v8_check_fork() == FORK_INIT_ERROR)
        status = "inherited_initialization";
    else if (single_threaded)
        status = "single_threaded";
    else if (atomic_load(&v8_init_pid))
        status = "default_initialized";
    else
        status = "default";
    return ID2SYM(rb_intern(status));
}

static struct timespec mini_racer_pause_deadline(double timeout)
{
    struct timespec t;
    double seconds;

    clock_gettime(MINI_RACER_PAUSE_CLOCK, &t);
    t.tv_nsec += (long)(modf(timeout, &seconds) * 1e9);
    t.tv_sec += (time_t)seconds;
    if (t.tv_nsec >= 1000000000L) {
        t.tv_nsec -= 1000000000L;
        t.tv_sec++;
    }
    return t;
}

static void *mini_racer_pause_nogvl(void *arg)
{
    struct mini_racer_pause_wait *w;
    int r;

    w = arg;
    r = 0;
    pthread_mutex_lock(&pause_state.mtx);
    pause_state.pending++;
    while (!r && pause_state.active > 0) {
        if (atomic_load(&w->interrupted))
            r = EINTR;
        else if (w->timed)
            r = pthread_cond_timedwait(&pause_state.cv, &pause_state.mtx, &w->deadline);
        else
            r = pthread_cond_wait(&pause_state.cv, &pause_state.mtx);
    }
    pause_state.pending--;
    w->active = pause_state.active;
    if (w->active) {
        pthread_cond_broadcast(&pause_state.cv); // gave up
    } else {
        pause_state.held++;
        r = 0; // the last operation can end just in time
    }
    pthread_mutex_unlock(&pause_state.mtx);
    w->result = r;
    return NULL;
}

static void mini_racer_pause_ubf(void *arg)
{
    struct mini_racer_pause_wait *w;

    w = arg;
    atomic_store(&w->interrupted, 1);
    mini_racer_pause_wakeup_all();
}

static double mini_racer_parse_pause_timeout(int argc, VALUE *argv, int *timed)
{
    VALUE kwargs, vals[1];
    ID keys[1];
    double timeout;

    rb_scan_args(argc, argv, ":", &kwargs);
    *timed = 0;
    if (NIL_P(kwargs))
        return 0;
    keys[0] = rb_intern("timeout");
    rb_get_kwargs(kwargs, keys, 0, 1, vals);
    if (vals[0] == Qundef || NIL_P(vals[0]))
        return 0;
    if (!RTEST(rb_obj_is_kind_of(vals[0], rb_cNumeric)))
        rb_raise(rb_eArgError, "timeout must be a number");
    timeout = NUM2DBL(vals[0]);
    if (!isfinite(timeout) || timeout < 0 || timeout > MINI_RACER_MAX_PAUSE_TIMEOUT)
        rb_raise(rb_eArgError, "timeout must be a finite number between 0 and 10 years");
    *timed = 1;
    return timeout;
}

// returns 0 if there is no pause to end
static int mini_racer_pause_end(void)
{
    int paused;

    if (mini_racer_pause_state_inherited()) {
        mini_racer_pause_state_init(1); // ends all pauses that the child inherited
        return 1;
    }
    pthread_mutex_lock(&pause_state.mtx);
    paused = pause_state.held > 0;
    if (paused && --pause_state.held == 0)
        pthread_cond_broadcast(&pause_state.cv);
    pthread_mutex_unlock(&pause_state.mtx);
    return paused;
}

static VALUE mini_racer_resume(VALUE self)
{
    (void)self;
    if (!mini_racer_pause_end())
        rb_raise(runtime_error, "MiniRacer.resume called without a matching pause");
    return Qnil;
}

static VALUE mini_racer_pause_yield(VALUE arg)
{
    (void)arg;
    return rb_yield(Qnil);
}

static VALUE mini_racer_pause_ensure(VALUE arg)
{
    (void)arg;
    mini_racer_pause_end(); // the block can have called MiniRacer.resume
    return Qnil;
}

static VALUE mini_racer_pause(int argc, VALUE *argv, VALUE self)
{
    struct mini_racer_pause_wait w;
    double timeout;

    (void)self;
    mini_racer_pause_recover_after_fork();
    if (mini_racer_operation_depth > 0)
        rb_raise(runtime_error, "cannot pause MiniRacer from inside an active MiniRacer operation");

    timeout = mini_racer_parse_pause_timeout(argc, argv, &w.timed);
    if (w.timed)
        w.deadline = mini_racer_pause_deadline(timeout);
    for (;;) {
        atomic_init(&w.interrupted, 0);
        w.active = 0;
        w.result = EINTR; // rb_nogvl doesn't call us if an interrupt is pending
        // RB_NOGVL_INTR_FAIL because rb_nogvl must not raise an exception after
        // the pause began: nobody would end it.
        rb_nogvl(mini_racer_pause_nogvl, &w, mini_racer_pause_ubf, &w,
                 RB_NOGVL_INTR_FAIL);
        if (w.result != EINTR)
            break;
        rb_thread_check_ints(); // see also rendezvous_no_des_body
    }
    if (w.result == ETIMEDOUT)
        rb_raise(pause_timeout_error, "MiniRacer.pause timed out waiting for %d active operation%s",
                 w.active, w.active == 1 ? "" : "s");
    if (w.result)
        rb_raise(runtime_error, "MiniRacer.pause: %s", strerror(w.result));
    if (rb_block_given_p())
        return rb_ensure(mini_racer_pause_yield, Qnil, mini_racer_pause_ensure, Qnil);
    return Qtrue;
}

struct context_initialize_args
{
    int argc;
    VALUE *argv;
    VALUE self;
};

static VALUE context_initialize_body(VALUE arg)
{
    struct context_initialize_args *args;
    VALUE kwargs, a, k, v;
    pthread_attr_t attr;
    const char *cause;
    pthread_t thr;
    Snapshot *ss;
    Context *c;
    char *s;
    int r;

    args = (void *)arg;
    TypedData_Get_Struct(args->self, Context, &context_type, c);
    if (c->initialized)
        rb_raise(mini_racer_error, "context already initialized");
    if (atomic_load(&c->quit))
        rb_raise(context_disposed_error, "disposed context");
    rb_scan_args(args->argc, args->argv, ":", &kwargs);
    if (NIL_P(kwargs))
        goto init;
    a = rb_ary_new();
    rb_hash_foreach(kwargs, collect, a);
    while (RARRAY_LENINT(a)) {
        v = rb_ary_pop(a);
        k = rb_ary_pop(a);
        Check_Type(k, T_SYMBOL); // Context.new(**{"timeout" => 1}) is valid ruby
        k = rb_sym2str(k);
        s = RSTRING_PTR(k);
        if (!strcmp(s, "ensure_gc_after_idle")) {
            Check_Type(v, T_FIXNUM);
            c->idle_gc = FIX2LONG(v);
            if (c->idle_gc < 0 || c->idle_gc > INT32_MAX)
                rb_raise(rb_eArgError, "bad ensure_gc_after_idle");
        } else if (!strcmp(s, "max_memory")) {
            Check_Type(v, T_FIXNUM);
            c->max_memory = FIX2LONG(v);
            if (c->max_memory < 0 || c->max_memory >= UINT32_MAX)
                rb_raise(rb_eArgError, "bad max_memory");
        } else if (!strcmp(s, "marshal_stack_depth")) { // backcompat, ignored
            Check_Type(v, T_FIXNUM);
        } else if (!strcmp(s, "timeout")) {
            Check_Type(v, T_FIXNUM);
            c->timeout = FIX2LONG(v);
            if (c->timeout < 0 || c->timeout > INT32_MAX)
                rb_raise(rb_eArgError, "bad timeout");
        } else if (!strcmp(s, "snapshot")) {
            if (NIL_P(v))
                continue;
            TypedData_Get_Struct(v, Snapshot, &snapshot_type, ss);
            if (buf_put(&c->snapshot, RSTRING_PTR(ss->blob), RSTRING_LENINT(ss->blob)))
                rb_raise(runtime_error, "out of memory");
        } else if (!strcmp(s, "verbose_exceptions")) {
            c->verbose_exceptions = !(v == Qfalse || v == Qnil);
        } else {
            rb_raise(runtime_error, "bad keyword: %s", s);
        }
    }
init:
    if ((r = v8_check_fork()))
        raise_errno("Context.initialize", r);
    c->pid = getpid();
    if (single_threaded) {
        v8_once_init();
        c->pst = engine_api.v8_thread_init(c, c->snapshot.buf, c->snapshot.len,
                                           c->max_memory, c->verbose_exceptions);
        if (!c->pst)
            rb_raise(runtime_error, "Context.initialize: failed to initialize V8 state");
        c->initialized = 1;
    } else {
        cause = "pthread_attr_init";
        if ((r = pthread_attr_init(&attr)))
            goto fail;
        pthread_attr_setstacksize(&attr, 2<<20); // 2 MiB
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        // v8 thread takes ownership of |c|
        cause = "pthread_create";
        r = pthread_create(&thr, &attr, v8_thread_start, c);
        pthread_attr_destroy(&attr);
        if (r)
            goto fail;
        c->initialized = 1;
        barrier_wait(&c->early_init);
        barrier_wait(&c->late_init);
    }
    return Qnil;
fail:
    rb_raise(runtime_error, "Context.initialize: %s: %s", cause, strerror(r));
    return Qnil; // pacify compiler
}

static VALUE context_initialize(int argc, VALUE *argv, VALUE self)
{
    struct context_initialize_args args;

    args.argc = argc;
    args.argv = argv;
    args.self = self;
    mini_racer_operation_enter(0);
    return rb_ensure(context_initialize_body, (VALUE)&args,
                     mini_racer_operation_leave_ensure, Qnil);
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

static VALUE snapshot_initialize(int argc, VALUE *argv, VALUE self)
{
    VALUE a, e, code, cv;
    Snapshot *ss;
    Context *c;
    DesCtx d;
    Ser s;

    TypedData_Get_Struct(self, Snapshot, &snapshot_type, ss);
    rb_scan_args(argc, argv, "01", &code);
    if (NIL_P(code))
        code = rb_str_new_cstr("");
    Check_Type(code, T_STRING);
    cv = context_alloc(context_class);
    context_initialize(0, NULL, cv);
    TypedData_Get_Struct(cv, Context, &context_type, c);
    // request is snapsho(T), "code"
    ser_init1(&s, 'T');
    add_string(&s, code);
    // response is [arraybuffer, error]
    DesCtx_init(&d);
    d.transcode_latin1 = 0; // don't mangle snapshot binary data
    a = rendezvous1(c, &s.b, &d);
    e = rb_ary_pop(a);
    context_dispose(cv);
    raise_exception_with_message(snapshot_error, e);
    ss->blob = rb_ary_pop(a);
    return Qnil;
}

static VALUE snapshot_warmup(VALUE self, VALUE arg)
{
    VALUE a, e, cv;
    Snapshot *ss;
    Context *c;
    DesCtx d;
    Ser s;

    TypedData_Get_Struct(self, Snapshot, &snapshot_type, ss);
    Check_Type(arg, T_STRING);
    cv = context_alloc(context_class);
    context_initialize(0, NULL, cv);
    TypedData_Get_Struct(cv, Context, &context_type, c);
    // request is (W)armup, [snapshot, "warmup code"]
    ser_init1(&s, 'W');
    ser_array_begin(&s, 2);
    ser_string8(&s, (const uint8_t *)RSTRING_PTR(ss->blob), RSTRING_LENINT(ss->blob));
    add_string(&s, arg);
    ser_array_end(&s, 2);
    // response is [arraybuffer, error]
    DesCtx_init(&d);
    d.transcode_latin1 = 0; // don't mangle snapshot binary data
    a = rendezvous1(c, &s.b, &d);
    e = rb_ary_pop(a);
    context_dispose(cv);
    raise_exception_with_message(snapshot_error, e);
    ss->blob = rb_ary_pop(a);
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
    mini_racer_pause_state_init(0);
    rb_define_private_method(rb_singleton_class(m), "__load_engine", mini_racer_load_engine, 3);

    c = mini_racer_error = rb_define_class_under(m, "Error", rb_eStandardError);
    snapshot_error = rb_define_class_under(m, "SnapshotError", c);
    platform_init_error = rb_define_class_under(m, "PlatformAlreadyInitialized", c);
    context_disposed_error = rb_define_class_under(m, "ContextDisposedError", c);
    pause_timeout_error = rb_define_class_under(m, "PauseTimeoutError", c);
    fork_error = rb_define_class_under(m, "ForkError", c);

    rb_define_singleton_method(m, "pause", mini_racer_pause, -1);
    rb_define_singleton_method(m, "resume", mini_racer_resume, 0);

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
    rb_define_method(c, "warmup!", snapshot_warmup, 1);
    rb_define_method(c, "dump", snapshot_dump, 0);
    rb_define_method(c, "size", snapshot_size0, 0);
    rb_define_singleton_method(c, "load", snapshot_load, 1);
    rb_define_alloc_func(c, snapshot_alloc);

    c = rb_define_class_under(m, "Platform", rb_cObject);
    rb_define_singleton_method(c, "set_flags!", platform_set_flags, -1);
    rb_define_private_method(rb_singleton_class(c), "_fork_safety_status",
                             platform_fork_safety_status, 0);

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
