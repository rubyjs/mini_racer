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

// mostly RO: assigned once by platform_set_flag1 while holding |flags_mtx|,
// from then on read-only and accessible without holding locks
static int single_threaded;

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

typedef struct Context
{
    int depth;          // call depth, protected by |rr_mtx|
    int dispatch_depth; // dispatch thread only
    bool warning_active; // dispatch thread only
    int initialized;
    // protected by |mtx|; RW for ruby threads, RO for v8 thread;
    // atomic because ruby threads also read it without holding |mtx|
    // 1=shut down v8, 2=free memory; note that only the v8 thread
    // frees the memory and it intentionally stays around until
    // the ruby object is gc'd, otherwise lifecycle management
    // gets too complicated
    atomic_int quit;
    int options;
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
    pthread_t single_threaded_thr;
    pid_t single_threaded_pid; // to detect forks; protected by the GVL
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

// MiniRacer.pause keeps other threads out of V8, so that it's safe to fork.
//
// This needs no locks because the GVL protects it. Fork happens with the GVL held,
// and so does everything that isn't an Operation, like Context.new. Operations
// release the GVL, but start and end with it. They, and pauses, are on the C stack
// of the ruby thread that's inside of them.
typedef struct Operation
{
    VALUE thread;
    struct Operation *next;
} Operation;

typedef struct Pause
{
    VALUE thread;
    double deadline;
    int held; // 0 while it still waits for operations to end
} Pause;

static struct
{
    pid_t pid;
    Operation *operations;
    Pause *pause; // only one thread at a time, NULL if none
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
    if (ends_others && !gate.pause->held)
        return 0;
    // the pause waits for an operation that called back into ruby, so let it finish
    return !gate_inside_operation(thread);
}

// Can raise exceptions, but only before it added |op|.
static void gate_enter(Operation *op, int ends_others)
{
    op->thread = rb_thread_current();
    while (gate_is_closed(op->thread, ends_others))
        gate_wait();
    op->next = gate.operations;
    gate.operations = op;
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

static VALUE gate_leave_ensure(VALUE arg)
{
    gate_leave((Operation *)arg);
    return Qnil;
}

static double monotonic_now(void)
{
    struct timespec t;

    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static VALUE pause_body(VALUE arg)
{
    Pause *p;

    p = (void *)arg;
    for (;;) {
        gate_after_fork(); // a signal handler can fork
        if (!gate.pause)
            gate.pause = p;
        if (gate.pause->thread == p->thread && !gate.operations)
            break;
        if (monotonic_now() >= p->deadline)
            rb_raise(pause_timeout_error, "timed out waiting for MiniRacer operations to end");
        gate_wait();
    }
    gate.pause->held = 1;
    return rb_yield(Qnil);
}

static VALUE pause_ensure(VALUE arg)
{
    gate_after_fork();
    if (gate.pause == (void *)arg) // else it's nested, or didn't get its turn
        gate.pause = NULL;
    return Qnil;
}

static VALUE mini_racer_pause(int argc, VALUE *argv, VALUE self)
{
    VALUE kwargs, timeout;
    double seconds;
    ID id;
    Pause p;

    (void)self;
    rb_need_block();
    rb_scan_args(argc, argv, ":", &kwargs);
    id = rb_intern("timeout");
    rb_get_kwargs(kwargs, &id, 0, 1, &timeout);
    p.thread = rb_thread_current();
    p.deadline = HUGE_VAL;
    p.held = 0;
    if (timeout != Qundef && !NIL_P(timeout)) {
        seconds = NUM2DBL(timeout);
        if (!(seconds >= 0)) // or NaN
            rb_raise(rb_eArgError, "timeout must not be negative");
        p.deadline = monotonic_now() + seconds;
    }
    gate_after_fork();
    if (gate_inside_operation(p.thread))
        rb_raise(runtime_error, "cannot pause MiniRacer from inside a MiniRacer callback");
    return rb_ensure(pause_body, (VALUE)&p, pause_ensure, (VALUE)&p);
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
    Operation op;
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

enum Warning { WARN_WATCHDOG, WARN_BAD_REQUEST, WARN_RECURSION };

static void host_v8_reply(Context *c, const uint8_t *p, size_t n);
static void v8_warn(Context *c, enum Warning kind, int value);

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
        v8_warn(c, WARN_WATCHDOG, r);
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

// Called for a JS -> Ruby callback or a native diagnostic.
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

// Dispatch threads can't call Ruby. Use the existing callback path so even a
// failed watchdog is reported before running JS, and a logger can re-enter.
static void v8_warn(Context *c, enum Warning kind, int value)
{
    const uint8_t *p;
    size_t n;
    Buf saved;

    // Re-entering this context from the logger can hit the same failure.
    if (c->warning_active) return;
    c->warning_active = true;

    // Restarting the watchdog during pump recovery may already have a reply.
    pthread_mutex_lock(&c->mtx);
    buf_move(&c->res, &saved);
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
    buf_move(&saved, &c->res);
    pthread_mutex_unlock(&c->mtx);
    c->warning_active = false;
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

static void *v8_thread_start(void *arg)
{
    Context *c;

    c = arg;
    barrier_wait(&c->early_init);
    v8_once_init();
    engine_api.v8_thread_init(c, c->snapshot.buf, c->snapshot.len, c->max_memory, c->options);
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

// Box even a captured nil, so nil itself can signal a failed conversion.
static VALUE decode_error_value(VALUE bytes)
{
    DesCtx d;
    VALUE value;

    DesCtx_init(&d);
    value = deserialize1(&d, (const uint8_t *)RSTRING_PTR(bytes), RSTRING_LEN(bytes));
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
        return deserialize1(a->d, p, n);
    memcpy(&size, p + 1, sizeof(size));
    p += 1 + sizeof(size);
    n -= 1 + sizeof(size);
    if (size > n)
        rb_raise(runtime_error, "input too short");
    r = deserialize1(a->d, p, size);
    add_error_value(r, p + size, n - size);
    return r;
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

static bool is_callback(const Buf *b)
{
    return b->len && (*b->buf == 'c' || *b->buf == 'w');
}

static VALUE log_warning(VALUE arg)
{
    Buf *b = (Buf *)arg;
    VALUE m = rb_const_get(rb_cObject, rb_intern("MiniRacer"));
    VALUE message;
    int value;

    assert(b->len == 2 + sizeof(value));
    memcpy(&value, b->buf+2, sizeof(value));
    switch (b->buf[1]) {
    case WARN_WATCHDOG:
        message = rb_sprintf("mini_racer: watchdog: pthread_create: %s", strerror(value));
        break;
    case WARN_BAD_REQUEST:
        message = rb_sprintf("mini_racer: bad request %02x", value);
        break;
    case WARN_RECURSION:
        message = rb_sprintf("mini_racer: deep js->ruby->js recursion, depth=%d", value);
        break;
    default:
        rb_raise(internal_error, "bad warning type");
    }
    return rb_funcall(m, rb_intern("log_warning"), 1, message);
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
    if (*a->res->buf == 'w') {
        // A warning is not a JS call. Just acknowledge it, or unwind on a jump.
        VALUE saved = c->exception;
        rb_protect(log_warning, (VALUE)a->res, &a->jump_tag);
        c->exception = saved;
        buf_putc(a->req, a->jump_tag ? 'e' : 'c');
        return NULL;
    }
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
    if (c->single_threaded_pid == pid)
        return 0;
    if (!c->single_threaded_thr_started)
        goto out;
    if (c->depth || c->req.len || c->res.len)
        return EBUSY;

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
}

static inline void *rendezvous_nogvl(void *arg)
{
    struct rendezvous_nogvl *a;
    Context *c;
    int r;

    a = arg;
    c = a->context;
    if (!a->started) {
        pthread_mutex_lock(&c->rr_mtx);
        a->has_rr_mtx = 1;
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
    if (is_callback(a->res)) {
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
        if (c->res.len && !is_callback(&c->res))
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
    gate_enter(&a->op, /*ends_others*/0);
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
    gate_leave(&a->op);
    buf_reset(a->req);
    if (jump_tag)
        rb_jump_tag(jump_tag);
    return Qnil;
}

static void rendezvous_no_des(Context *c, Buf *req, Buf *res)
{
    const char *err;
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
    if ((err = context_fork_error(c))) {
        buf_reset(req);
        rb_raise(fork_error, "%s", err);
    }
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
    if (r)
        rb_raise(runtime_error, "single-threaded runner: %s", strerror(r));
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

static void raise_exception_with_message(VALUE klass, VALUE e, VALUE source_maps)
{
    long n;
    VALUE exc, message, stack = Qnil, value = Qundef;

    if (RB_TYPE_P(e, T_ARRAY)) {
        if (RARRAY_LEN(e) > 2) // see add_error_value
            value = rb_ary_entry(e, 2);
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
    if (klass == runtime_error && !NIL_P(stack)) {
        VALUE args[] = {message, stack, source_maps};
        exc = rb_class_new_instance(NIL_P(source_maps) ? 2 : 3, args, klass);
    } else {
        // SnapshotError retains its existing combined message/stack format.
        if (!NIL_P(stack) && RSTRING_LEN(stack)) {
            rb_str_cat_cstr(message, "\n");
            rb_str_append(message, stack);
        }
        exc = rb_exc_new_str(klass, message);
    }
    if (value != Qundef)
        rb_iv_set(exc, "@error_value", value);
    rb_exc_raise(exc);
}

static void handle_exception(VALUE self, VALUE e)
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
    raise_exception_with_message(klass, e, rb_ivar_get(self, rb_intern("@source_maps")));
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
    if (default_platform_inherited()) {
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
    handle_exception(self, e);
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
    void *p;

    // no unblock function: it already stops v8, so it doesn't wait for long
    p = rb_thread_call_without_gvl(context_dispose_do, (void *)arg, NULL, NULL);
    return INT2FIX((int)(intptr_t)p);
}

static VALUE context_dispose(VALUE self)
{
    const char *err;
    VALUE maps;
    Operation op;
    Context *c;
    int r;

    TypedData_Get_Struct(self, Context, &context_type, c);
    if (!c->initialized || default_platform_inherited()) {
        atomic_store(&c->quit, 1);
        return Qnil;
    }
    if ((err = context_fork_error(c)))
        rb_raise(fork_error, "%s", err);
    gate_enter(&op, /*ends_others*/1);
    r = FIX2INT(rb_ensure(context_dispose_body, (VALUE)c, gate_leave_ensure, (VALUE)&op));
    RB_GC_GUARD(self); // other threads can run the gc while this one waits
    if (r)
        rb_raise(runtime_error, "context dispose: %s", strerror(r));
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
    handle_exception(self, e);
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
    if (NIL_P(filename)) {
        filename = rb_str_new_cstr("<eval>");
    } else {
        VALUE maps = rb_ivar_get(self, rb_intern("@source_maps"));
        Check_Type(filename, T_STRING);
        if (!NIL_P(maps) && !atomic_load(&c->quit)) {
            source = rb_funcall(maps, rb_intern("register"), 2, filename, source);
            Check_Type(source, T_STRING);
        }
    }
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
    handle_exception(self, e);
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

static VALUE context_run_jobs(VALUE self, char op)
{
    Context *c;
    Buf b;
    VALUE result;

    TypedData_Get_Struct(self, Context, &context_type, c);
    buf_init(&b);
    buf_putc(&b, op);
    result = rendezvous(c, &b); // nil or bool, [result, err] on rejection
    if (RB_TYPE_P(result, T_ARRAY))
        handle_exception(self, rb_ary_pop(result));
    return result;
}

static VALUE context_perform_microtask_checkpoint(VALUE self)
{
    return context_run_jobs(self, 'M');
}

static VALUE context_pump_message_loop(VALUE self)
{
    return context_run_jobs(self, 'P');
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

static VALUE context_initialize(int argc, VALUE *argv, VALUE self)
{
    VALUE kwargs, a, k, v;
    pthread_attr_t attr;
    const char *cause, *err;
    pthread_t thr;
    Snapshot *ss;
    Context *c;
    char *s;
    int r;

    TypedData_Get_Struct(self, Context, &context_type, c);
    if (c->initialized)
        rb_raise(mini_racer_error, "context already initialized");
    if (atomic_load(&c->quit))
        rb_raise(context_disposed_error, "disposed context");
    rb_scan_args(argc, argv, ":", &kwargs);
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
            if (RTEST(v)) c->options |= MINI_RACER_VERBOSE_EXCEPTIONS;
        } else if (!strcmp(s, "raise_on_unhandled_rejection")) {
            if (RTEST(v)) c->options |= MINI_RACER_RAISE_ON_UNHANDLED_REJECTION;
        } else if (!strcmp(s, "capture_error_values")) {
            if (v != Qtrue && v != Qfalse)
                rb_raise(rb_eArgError, "capture_error_values must be true or false");
            if (v == Qtrue) c->options |= MINI_RACER_CAPTURE_ERROR_VALUES;
        } else if (!strcmp(s, "source_maps")) {
            if (v != Qtrue && v != Qfalse)
                rb_raise(rb_eArgError, "source_maps must be true or false");
            if (v == Qtrue) {
                VALUE klass = rb_const_get(context_class, rb_intern("SourceMaps"));
                rb_ivar_set(self, rb_intern("@source_maps"), rb_class_new_instance(0, NULL, klass));
            }
        } else {
            rb_raise(runtime_error, "bad keyword: %s", s);
        }
    }
init:
    if ((err = context_fork_error(c)))
        rb_raise(fork_error, "%s", err);
    if (single_threaded) {
        v8_once_init();
        c->pst = engine_api.v8_thread_init(c, c->snapshot.buf, c->snapshot.len,
                                           c->max_memory, c->options);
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
        default_platform_pid = getpid();
    }
    return Qnil;
fail:
    rb_raise(runtime_error, "Context.initialize: %s: %s", cause, strerror(r));
    return Qnil; // pacify compiler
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
    raise_exception_with_message(snapshot_error, e, Qnil);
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
    raise_exception_with_message(snapshot_error, e, Qnil);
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
    rb_define_method(c, "warmup!", snapshot_warmup, 1);
    rb_define_method(c, "dump", snapshot_dump, 0);
    rb_define_method(c, "size", snapshot_size0, 0);
    rb_define_singleton_method(c, "load", snapshot_load, 1);
    rb_define_alloc_func(c, snapshot_alloc);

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
