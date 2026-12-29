// Built only in a disposable subprocess. Use the real adapter and engine without
// adding a fault injection API to the gem. The child runs just one context.
#include "mini_racer_extension.c"
#include <signal.h>
#include <sched.h>

static Context *target;
static void (*real_eval)(struct State *, const uint8_t *, size_t);
static struct timespec original_deadline;
static bool injected;

static void eval_then_expire(struct State *pst, const uint8_t *p, size_t n)
{
    Context *c = target;
    real_eval(pst, p, n);

    // The reply is complete, but v8_timedwait hasn't stopped the watchdog.
    // Reproduce the waiting Ruby thread winning the mutex at this point.
    pthread_mutex_lock(&c->mtx);
    if (c->pst == pst && c->wd.active && !c->wd.expired) {
        original_deadline = c->wd.deadline;
        c->wd.deadline = (struct timespec){0};
        context_enforce_timeout(c);
        injected = c->wd.expired;
    }
    pthread_mutex_unlock(&c->mtx);
}

static VALUE eval_with_late_timeout(VALUE self, VALUE source)
{
    TypedData_Get_Struct(self, Context, &context_type, target);
    injected = false;
    real_eval = engine_api.v8_eval;
    engine_api.v8_eval = eval_then_expire;
    struct timespec earliest = deadline_ms(target->timeout);
    VALUE result = context_eval(1, &source, self);
    engine_api.v8_eval = real_eval;
    if (!injected) rb_raise(rb_eRuntimeError, "watchdog did not expire after reply");
    if (!timespec_le(earliest, original_deadline))
        rb_raise(rb_eRuntimeError, "eval did not get its full timeout");
    return result;
}

// A callback or trap has the waiting Ruby thread. Move only the deadline;
// the real rendezvous code must notice it when the thread re-enters V8.
static VALUE pass_deadline(VALUE self)
{
    Context *c;
    TypedData_Get_Struct(self, Context, &context_type, c);
    pthread_mutex_lock(&c->mtx);
    bool armed = c->wd.active && !c->wd.expired;
    if (armed) c->wd.deadline = (struct timespec){0};
    pthread_mutex_unlock(&c->mtx);
    if (!armed) rb_raise(rb_eRuntimeError, "watchdog not armed");
    return Qnil;
}

// Hold the serialized reply until the signal trap or interrupting thread is
// ready. This barrier is used once in a fresh child, with a single context.
static Barrier reply_gate;
static atomic_bool at_gate;
static bool send_signal;

static void hold_reply(struct State *pst, const uint8_t *p, size_t n)
{
    real_eval(pst, p, n);
    engine_api.v8_eval = real_eval;
    atomic_store(&at_gate, true);
    if (send_signal) kill(getpid(), SIGUSR1);
    barrier_wait(&reply_gate);
}

static VALUE hold_next_reply(VALUE self, VALUE signal)
{
    if (barrier_init(&reply_gate, 2)) rb_raise(rb_eRuntimeError, "barrier_init");
    send_signal = RTEST(signal);
    real_eval = engine_api.v8_eval;
    engine_api.v8_eval = hold_reply;
    return Qnil;
}

// Thread#raise only schedules the interrupt. Publishing the reply then could
// let the caller consume it without ever requesting V8 termination. Release
// the reply from the cancellation path itself, after the real request.
static void (*real_terminate_interrupt)(struct State *);

static void terminate_then_release(struct State *pst)
{
    real_terminate_interrupt(pst);
    engine_api.v8_terminate_interrupt = real_terminate_interrupt;
    barrier_wait(&reply_gate);
}

static VALUE release_on_interrupt(VALUE self)
{
    real_terminate_interrupt = engine_api.v8_terminate_interrupt;
    engine_api.v8_terminate_interrupt = terminate_then_release;
    return Qnil;
}

static VALUE reply_blocked(VALUE self)
{
    return atomic_load(&at_gate) ? Qtrue : Qfalse;
}

static VALUE release_reply(VALUE self)
{
    barrier_wait(&reply_gate);
    return Qnil;
}

// With the GVL held, let dispatch publish the reply. The caller may consume
// it without the GVL but cannot decode it before we queue the interrupt.
static VALUE interrupt_at_reply(VALUE self, VALUE thread, VALUE exception)
{
    Context *c;
    TypedData_Get_Struct(self, Context, &context_type, c);
    while (!atomic_load(&at_gate)) rb_thread_schedule();
    barrier_wait(&reply_gate);
    struct timespec limit = deadline_ms(10000);
    for (;;) {
        pthread_mutex_lock(&c->mtx);
        bool published = c->res_ready || !c->calls;
        pthread_mutex_unlock(&c->mtx);
        if (published) break;
        if (deadline_exceeded(limit)) rb_raise(rb_eRuntimeError, "reply not published");
        sched_yield();
    }
    return rb_funcall(thread, rb_intern("raise"), 1, exception);
}

static VALUE reply_ready(VALUE self)
{
    Context *c;
    TypedData_Get_Struct(self, Context, &context_type, c);
    pthread_mutex_lock(&c->mtx);
    int ready = c->res_ready;
    pthread_mutex_unlock(&c->mtx);
    return ready ? Qtrue : Qfalse;
}

static void (*real_single_threaded_enter)(struct State *, struct Context *,
                                          void (*)(struct Context *));
static Barrier pre_eval_gate;
static atomic_bool at_pre_eval_gate;

static void hold_before_eval_cb(struct State *pst, const uint8_t *p, size_t n)
{
    engine_api.v8_eval = real_eval;
    atomic_store(&at_pre_eval_gate, true);
    barrier_wait(&pre_eval_gate);
    real_eval(pst, p, n);
}

static void hold_before_enter_cb(struct State *pst, struct Context *c,
                                 void (*f)(struct Context *))
{
    engine_api.v8_single_threaded_enter = real_single_threaded_enter;
    // single_threaded_runner holds |c->mtx| here; release it so the stopper
    // thread can call Context#stop before v8_single_threaded_enter locks V8.
    pthread_mutex_unlock(&c->mtx);
    atomic_store(&at_pre_eval_gate, true);
    barrier_wait(&pre_eval_gate);
    pthread_mutex_lock(&c->mtx);
    real_single_threaded_enter(pst, c, f);
}

static VALUE hold_before_next_eval(VALUE self)
{
    (void)self;
    if (barrier_init(&pre_eval_gate, 2)) rb_raise(rb_eRuntimeError, "barrier_init");
    atomic_store(&at_pre_eval_gate, false);
    if (single_threaded) {
        real_single_threaded_enter = engine_api.v8_single_threaded_enter;
        engine_api.v8_single_threaded_enter = hold_before_enter_cb;
    } else {
        real_eval = engine_api.v8_eval;
        engine_api.v8_eval = hold_before_eval_cb;
    }
    return Qnil;
}

static VALUE pre_eval_blocked(VALUE self)
{
    (void)self;
    return atomic_load(&at_pre_eval_gate) ? Qtrue : Qfalse;
}

static VALUE release_pre_eval(VALUE self)
{
    (void)self;
    barrier_wait(&pre_eval_gate);
    return Qnil;
}

MINI_RACER_ENGINE_EXPORT void Init_native_races(void)
{
    Init_mini_racer_extension();
    rb_define_method(context_class, "pass_deadline", pass_deadline, 0);
    rb_define_method(context_class, "hold_next_reply", hold_next_reply, 1);
    rb_define_method(context_class, "interrupt_at_reply", interrupt_at_reply, 2);
    rb_define_method(context_class, "release_on_interrupt", release_on_interrupt, 0);
    rb_define_method(context_class, "reply_blocked?", reply_blocked, 0);
    rb_define_method(context_class, "release_reply", release_reply, 0);
    rb_define_method(context_class, "reply_ready?", reply_ready, 0);
    rb_define_method(context_class, "eval_with_late_timeout", eval_with_late_timeout, 1);
    rb_define_method(context_class, "hold_before_next_eval", hold_before_next_eval, 0);
    rb_define_method(context_class, "pre_eval_blocked?", pre_eval_blocked, 0);
    rb_define_method(context_class, "release_pre_eval", release_pre_eval, 0);
}
