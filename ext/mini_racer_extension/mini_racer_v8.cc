#include "v8.h"
#include "v8-external-memory-accounter.h"
#include "v8-profiler.h"
#include "v8-value-serializer-version.h"
#include "libplatform/libplatform.h"
#include "src/base/platform/memory-protection-key.h"
#include "mini_racer_v8.h"
#include "mini_racer_wire.h"
#include <atomic>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>
#include <cassert>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#ifdef __linux__
#include <sys/random.h>
#endif

static_assert(v8::CurrentValueSerializerFormatVersion() ==
                  MINI_RACER_WIRE_FORMAT_VERSION,
              "Update serde.c and MINI_RACER_WIRE_FORMAT_VERSION for V8 "
              "ValueSerializer format changes");

constexpr v8::ExternalPointerTypeTag kCallbackExternalTag = 1;
static_assert(kCallbackExternalTag < v8::kFirstInternalExternalPointerTypeTag,
              "Callback external pointer tag must be in embedder range");

// note: the filter function gets called inside the safe context,
// i.e., the context that has not been tampered with by user JS
// isMap, isSet, and isPassthrough are native functions that also work on
// objects from the user JS context, without looking at anything that user JS
// can change
static const char safe_context_script_source[] = R"js(
;(function(isMap, isSet, isPassthrough) {
    const sentinel = {}
    return function filter(root) {
        const seen = new WeakMap()
        return (function walk(v) {
            if (typeof v === "function")
                return sentinel
            if (typeof v !== "object" || v === null)
                return v
            if (isPassthrough(v))
                return v
            if (seen.has(v))
                return seen.get(v)
            if (isMap(v)) {
                const m = new Map()
                seen.set(v, m)
                for (let [k, t] of Map.prototype.entries.call(v)) {
                    // Walk object keys so nested functions and cycles are filtered;
                    // function keys themselves remain uncloneable.
                    if (typeof k === "object" && k !== null)
                        k = walk(k)
                    t = walk(t)
                    if (t !== sentinel)
                        m.set(k, t)
                }
                return m
            } else if (isSet(v)) {
                const s = new Set()
                seen.set(v, s)
                for (let t of Set.prototype.values.call(v)) {
                    t = walk(t)
                    if (t !== sentinel)
                        s.add(t)
                }
                return s
            } else {
                const o = Array.isArray(v) ? [] : {}
                seen.set(v, o)
                const pds = Object.getOwnPropertyDescriptors(v)
                for (const [k, d] of Object.entries(pds)) {
                    if (!d.enumerable)
                        continue
                    let t = d.value
                    if (d.get) {
                        // *not* d.get.call(...), may have been tampered with
                        t = Function.prototype.call.call(d.get, v, k)
                    }
                    t = walk(t)
                    if (t !== sentinel)
                        Object.defineProperty(o, k, {value: t, enumerable: true})
                }
                return o
            }
        })(root)
    }
})
)js";

// Exists for as long as JS can call the function that v8_attach made for it.
struct Callback
{
    struct State *st;
    int32_t id;
    size_t index; // in State.callbacks
    v8::Global<v8::External> handle; // weak, see callback_collected()
};

enum : unsigned
{
    NON_WATCHDOG_TERMINATION = 1,
    WATCHDOG_TERMINATION = 2,
    INTERRUPT_TERMINATION = 4, // only ends the innermost call, not enclosing ones
};

// NOTE: do *not* use thread_locals to store state. In single-threaded
// mode, V8 runs on the same thread as Ruby and the Ruby runtime clobbers
// thread-locals when it context-switches threads. Ruby 3.4.0 has a new
// API rb_thread_lock_native_thread() that pins the thread but I don't
// think we're quite ready yet to drop support for older versions, hence
// this inelegant "everything" struct.
struct State
{
    v8::Isolate *isolate;
    // declaring as Local is safe because we take special care
    // to ensure it's rooted in a HandleScope before being used
    v8::Local<v8::Context> context;
    v8::Persistent<v8::Context> persistent_context;         // single-thread mode only
    // extra context for when we need access to built-ins like Array
    // and want to be sure they haven't been tampered with by JS code;
    // creating it takes as long as creating |context| and most programs don't
    // need it, so it's empty until the first call of get_safe_context()
    v8::Global<v8::Context> safe_context;
    v8::Global<v8::Function> safe_context_function; // see get_filter()
    v8::StartupData snapshot_blob; // V8 reads it again for |safe_context|
    v8::Global<v8::Value> ruby_exception; // in the innermost call, see JavascriptCallScope
    std::vector<v8::Global<v8::Promise>> rejected_promises;
    size_t handled_rejections; // about how many of those have a handler by now
    Context *ruby_context;
    int64_t max_memory;
    int err_reason;
    // TerminateExecution() while idle doesn't make IsExecutionTerminating() true
    std::atomic<unsigned> terminate_requested;
    // Armed before checking terminate_requested so a concurrent terminator
    // either gets observed or posts a task. Uses sequential consistency.
    std::atomic<bool> waiting_for_task;
    // Tracks reentrant call/eval dispatches so nested await calls can fail
    // instead of deadlocking and nested pumps preserve outer termination.
    // Attach getters/setters can reenter JS too. See is_nested().
    int javascript_call_depth;
    int attach_depth;
    int pump_depth;               // call_depth() of the innermost pump, or 0
    v8::Global<v8::Value> pump_exception; // what that pump's task threw
    bool has_message_listener;
    bool warning_active;
    bool defer_warnings;
    size_t replaced_functions;    // since the last collect_replaced_callbacks()
    bool verbose_exceptions;
    bool capture_error_values;
    bool memory_error_raised; // and the last GC found that the heap is still too large
    bool in_external_memory_check;
    int near_heap_limit_bumps;
    uint64_t external_memory_check_gen;
    uint64_t pending_external_memory_check_gen;
    std::atomic<bool> allocator_enforcing;
    std::atomic<size_t> allocated_external_bytes;
    std::atomic<uint64_t> external_alloc_count;
    std::atomic<uint64_t> gc_epoch;
    std::atomic<uint64_t> rejected_alloc_gc_epoch;
    std::atomic<bool> external_allocation_oom;
    std::atomic<bool> external_allocation_rejected;
    uint64_t checked_external_alloc_count;
    uint64_t checked_v8_external_memory;
    uint64_t checked_heap_bytes;
    uint64_t eval_start_heap_bytes;
    std::mutex snapshot_isolate_mtx;
    v8::Isolate *snapshot_isolate;
    std::vector<Callback*> callbacks;
    std::vector<std::string> pending_warnings;
    // Destroyed after the isolate and before the external-memory atomics above.
    std::unique_ptr<v8::ArrayBuffer::Allocator> allocator;
    inline ~State();
};

namespace {

int call_depth(const State& st) { return st.javascript_call_depth + st.attach_depth; }

// Whether what comes next is part of another call, eval, pump, checkpoint or attach.
bool is_nested(const State& st) { return call_depth(st) > 0; }

void v8_check_external_memory(v8::Isolate*, void *data);

// Isolate-thread only; never call from ArrayBuffer::Allocator methods.
void request_external_memory_check(State& st)
{
    uint64_t prev = st.pending_external_memory_check_gen;
    st.pending_external_memory_check_gen = st.external_memory_check_gen;
    if (prev == 0)
        st.isolate->RequestInterrupt(v8_check_external_memory, &st);
}

// Makes JS throw a RangeError if it asks for a buffer that is too large.
class CappedArrayBufferAllocator : public v8::ArrayBuffer::Allocator
{
public:
    explicit CappedArrayBufferAllocator(size_t max_allocation_size)
        : inner_(v8::ArrayBuffer::Allocator::NewDefaultAllocator()),
          max_allocation_size_(
              max_allocation_size < inner_->MaxAllocationSize()
                  ? max_allocation_size : inner_->MaxAllocationSize())
    {
    }

    void *Allocate(size_t length) override { return inner_->Allocate(length); }
    void *AllocateUninitialized(size_t length) override { return inner_->AllocateUninitialized(length); }
    void Free(void *data, size_t length) override { inner_->Free(data, length); }
    size_t MaxAllocationSize() const override { return max_allocation_size_; }
    v8::PageAllocator *GetPageAllocator() override { return inner_->GetPageAllocator(); }

protected:
    std::unique_ptr<v8::ArrayBuffer::Allocator> inner_;

private:
    size_t max_allocation_size_;
};

// Also counts all buffers together toward max_memory.
class BoundedArrayBufferAllocator final : public CappedArrayBufferAllocator
{
public:
    BoundedArrayBufferAllocator(size_t max_allocation_size,
                                size_t memory_limit,
                                State *st)
        : CappedArrayBufferAllocator(max_allocation_size),
          memory_limit_(memory_limit),
          st_(st)
    {
    }

    void *Allocate(size_t length) override { return allocate_impl(length, true); }
    void *AllocateUninitialized(size_t length) override { return allocate_impl(length, false); }

    void Free(void *data, size_t length) override
    {
        if (data && length > 0)
            st_->allocated_external_bytes.fetch_sub(length, std::memory_order_relaxed);
        inner_->Free(data, length);
    }

private:
    // Never reject small allocations (V8's JSTypedArray::GetBuffer aborts on
    // nullptr when materializing on-heap TypedArrays <= 64 bytes).
    static constexpr size_t kSmallAllocationPassthroughBytes = 256;

    void *allocate_impl(size_t length, bool initialized)
    {
        if (!try_reserve(length)) return nullptr;
        void *p = initialized ? inner_->Allocate(length)
                              : inner_->AllocateUninitialized(length);
        if (!p) {
            if (length > 0)
                st_->allocated_external_bytes.fetch_sub(length, std::memory_order_relaxed);
            return nullptr;
        }
        if (length > kSmallAllocationPassthroughBytes &&
            st_->rejected_alloc_gc_epoch.load(std::memory_order_relaxed) != 0) {
            st_->rejected_alloc_gc_epoch.store(0, std::memory_order_relaxed);
            st_->external_allocation_oom.store(false, std::memory_order_relaxed);
        }
        return p;
    }

    // Pure atomic gating (never calls into V8); returning nullptr lets V8's
    // AllocateExternalBackingStore run GC, sweep dead buffers, and retry.
    bool try_reserve(size_t length)
    {
        if (length == 0) return true;
        if (!st_->allocator_enforcing.load(std::memory_order_acquire) ||
            length <= kSmallAllocationPassthroughBytes) {
            st_->external_alloc_count.fetch_add(1, std::memory_order_relaxed);
            st_->allocated_external_bytes.fetch_add(length, std::memory_order_relaxed);
            return true;
        }
        // Single buffer > max_memory (e.g. when a snapshot raised MaxAllocationSize):
        // reject without setting external_allocation_oom so V8 throws RangeError
        // for JS allocations, while deserialization checks external_allocation_rejected.
        if (length > memory_limit_) {
            st_->external_allocation_rejected.store(true, std::memory_order_relaxed);
            return false;
        }

        size_t cur = st_->allocated_external_bytes.load(std::memory_order_relaxed);
        for (;;) {
            if (cur > memory_limit_ - length) {
                st_->external_allocation_rejected.store(true, std::memory_order_relaxed);
                uint64_t epoch = st_->gc_epoch.load(std::memory_order_acquire);
                uint64_t prev_epoch =
                    st_->rejected_alloc_gc_epoch.exchange(epoch, std::memory_order_acq_rel);
                if (prev_epoch != 0 && prev_epoch != epoch)
                    st_->external_allocation_oom.store(true, std::memory_order_release);
                return false;
            }
            if (st_->allocated_external_bytes.compare_exchange_weak(
                    cur, cur + length,
                    std::memory_order_acq_rel, std::memory_order_relaxed)) {
                st_->external_alloc_count.fetch_add(1, std::memory_order_relaxed);
                return true;
            }
        }
    }

    size_t memory_limit_;
    State *st_;
};

// deliberately leaked on program exit,
// not safe to destroy after main() returns
v8::Platform *platform;

// V8 write-protects JIT code with a memory protection key on CPUs that have
// them. A thread inherits its access from the one that created it, so threads
// that are older than V8 have none, and crash when V8 as much as reads there.
// V8 doesn't handle this itself. Call it before V8 runs on a thread of unknown
// origin: a ruby thread, or one that a ruby thread created.
void allow_reading_jit_code()
{
#if V8_HAS_PKU_JIT_WRITE_PROTECT
    using v8::base::MemoryProtectionKey;
    // null if the CPU, the kernel or libc doesn't support protection keys
    if (auto *allocator = platform->GetThreadIsolatedAllocator())
        MemoryProtectionKey::SetPermissionsForKey(
            allocator->Pkey(), MemoryProtectionKey::kDisableWrite);
#endif
}

// The platform keeps each isolate's queued tasks under its address, which the
// next isolate can be given. Drop them while the address is still taken, or a
// new context runs the leftovers of a dead one before its own tasks. This has
// to come after Deinitialize() because teardown itself can post tasks.
void dispose_isolate(v8::Isolate *isolate)
{
    isolate->Deinitialize();
    v8::platform::NotifyIsolateShutdown(platform, isolate);
    v8::Isolate::Free(isolate);
}

// Tells values that V8 can't clone from exceptions that user JS throws.
class SerializerDelegate final : public v8::ValueSerializer::Delegate
{
public:
    SerializerDelegate(v8::Isolate *isolate, size_t max_size)
        : isolate_(isolate), max_size_(max_size) {}

    bool uncloneable() const { return uncloneable_; }

    void ThrowDataCloneError(v8::Local<v8::String> message) override
    {
        uncloneable_ = !out_of_memory_; // V8 reports both this way
        isolate_->ThrowException(v8::Exception::Error(message));
    }

    v8::Maybe<uint32_t> GetSharedArrayBufferId(v8::Isolate *isolate,
                                               v8::Local<v8::SharedArrayBuffer>) override
    {
        ThrowDataCloneError(v8::String::NewFromUtf8Literal(
            isolate, "#<SharedArrayBuffer> could not be cloned."));
        return v8::Nothing<uint32_t>();
    }

    // V8 writes a corrupt message if this returns nothing without throwing.
    v8::Maybe<uint32_t> GetWasmModuleTransferId(v8::Isolate *isolate,
                                                v8::Local<v8::WasmModuleObject>) override
    {
        ThrowDataCloneError(v8::String::NewFromUtf8Literal(
            isolate, "#<Module> could not be cloned."));
        return v8::Nothing<uint32_t>();
    }

    void *ReallocateBufferMemory(void *old_buffer, size_t size, size_t *actual_size) override
    {
        void *p = nullptr;
        if (size <= max_size_)
            p = Delegate::ReallocateBufferMemory(old_buffer, size, actual_size);
        out_of_memory_ = !p;
        return p;
    }

private:
    v8::Isolate *isolate_;
    size_t max_size_;
    bool out_of_memory_ = false;
    bool uncloneable_ = false;
};

struct Serialized
{
    uint8_t *data = nullptr;
    size_t   size = 0;
    bool     uncloneable = false; // why there is no |data|

    Serialized() = default;
    Serialized(const Serialized&) = delete;
    Serialized& operator=(const Serialized&) = delete;
    Serialized& operator=(Serialized&& other) noexcept
    {
        if (this != &other) {
            free(data);
            data = other.data;
            size = other.size;
            uncloneable = other.uncloneable;
            other.data = nullptr;
            other.size = 0;
        }
        return *this;
    }

    Serialized(State& st, v8::Local<v8::Value> v,
               size_t max_size = std::numeric_limits<size_t>::max())
    {
        SerializerDelegate delegate(st.isolate, max_size);
        v8::ValueSerializer ser(st.isolate, &delegate);
        ser.WriteHeader();
        if (!ser.WriteValue(st.context, v).FromMaybe(false)) {
            uncloneable = delegate.uncloneable();
            return; // exception pending
        }
        auto pair = ser.Release();
        data = pair.first;
        size = pair.second;
    }

    ~Serialized()
    {
        free(data);
    }
};

void append_bytes(std::vector<char>& out, const char *p, size_t n)
{
    out.insert(out.end(), p, p + n);
}

void append_literal(std::vector<char>& out, const char *s)
{
    append_bytes(out, s, strlen(s));
}

bool append_utf8(std::vector<char>& out, const v8::String::Utf8Value& s)
{
    if (!*s) return false;
    append_bytes(out, *s, s.length());
    return true;
}

void append_format(std::vector<char>& out, const char *fmt, ...)
{
    char buf[128];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    if (static_cast<size_t>(n) < sizeof(buf)) {
        append_bytes(out, buf, n);
        return;
    }

    std::vector<char> tmp(static_cast<size_t>(n) + 1);
    va_start(ap, fmt);
    vsnprintf(tmp.data(), tmp.size(), fmt, ap);
    va_end(ap);
    append_bytes(out, tmp.data(), n);
}

v8::Local<v8::String> string_from_bytes(v8::Isolate *isolate, const std::vector<char>& bytes)
{
    v8::Local<v8::String> s;
    auto type = v8::NewStringType::kNormal;
    if (bytes.size() <= static_cast<size_t>(std::numeric_limits<int>::max()) &&
        v8::String::NewFromUtf8(isolate, bytes.data(), type,
                                static_cast<int>(bytes.size())).ToLocal(&s)) {
        return s;
    }

    char fallback[] = {
        bytes.empty() ? static_cast<char>(INTERNAL_ERROR) : bytes[0],
        'u', 'n', 'e', 'x', 'p', 'e', 'c', 't', 'e', 'd', ' ', 'e', 'r', 'r', 'o', 'r'
    };
    if (v8::String::NewFromUtf8(isolate, fallback, type, static_cast<int>(sizeof(fallback))).ToLocal(&s)) return s;
    return v8::String::Empty(isolate);
}

void set_error_message(std::vector<char>& out, int cause, const char *message)
{
    out.clear();
    out.push_back(static_cast<char>(cause));
    append_literal(out, message);
}

bool set_error_message(std::vector<char>& out, int cause, const v8::String::Utf8Value& message)
{
    out.clear();
    out.push_back(static_cast<char>(cause));
    return append_utf8(out, message);
}

void set_fallback_error(State& st, v8::TryCatch *try_catch, int cause,
                        std::vector<char>& out)
{
    v8::String::Utf8Value s(st.isolate, try_catch->Exception());
    if (!*s || !set_error_message(out, cause, s)) {
        set_error_message(out, cause, "unexpected failure");
    }
}

bool read_path_key(State& st, const char *&p, const char *pe,
                   v8::Local<v8::String> *key, bool *last)
{
    const char *dot;
    size_t n;

    if (p > pe) return false;
    dot = static_cast<const char*>(memchr(p, '.', pe - p));
    *last = (dot == nullptr);
    n = *last ? static_cast<size_t>(pe - p) : static_cast<size_t>(dot - p);
    if (n > static_cast<size_t>(std::numeric_limits<int>::max())) return false;
    auto type = v8::NewStringType::kNormal;
    if (!v8::String::NewFromUtf8(st.isolate, p, type, static_cast<int>(n)).ToLocal(key)) return false;
    p = *last ? pe : dot + 1;
    return true;
}

bool bubble_up_ruby_exception(State& st, v8::TryCatch *try_catch)
{
    auto exception = try_catch->Exception();
    if (exception.IsEmpty()) return false;
    auto ruby_exception = v8::Local<v8::Value>::New(st.isolate, st.ruby_exception);
    if (ruby_exception.IsEmpty()) return false;
    if (!ruby_exception->SameValue(exception)) return false;
    // signal that the ruby thread should reraise the exception
    // that it caught earlier when executing a js->ruby callback
    uint8_t c = 'e';
    v8_reply(st.ruby_context, &c, 1);
    return true;
}

// Tells ruby that there is a response, but that it doesn't fit in memory.
void reply_too_big(State& st)
{
    uint8_t c = TOO_BIG;
    v8_reply(st.ruby_context, &c, 1);
}

bool confirm_external_memory_exceeded(State& st, bool require_external_growth);
void trigger_memory_error(State& st);
bool throw_unhandled_rejection(State& st);
v8::MaybeLocal<v8::Context> get_safe_context(State& st);
v8::MaybeLocal<v8::Function> get_filter(State& st, v8::Local<v8::Context> safe_context);

bool serialize_reply(State& st, v8::Local<v8::Value> v, Serialized *out)
{
    v8::TryCatch try_catch(st.isolate);
    *out = Serialized(st, v);
    // Only filter what V8 can't clone. If a getter threw, calling it again doubles
    // the work, for each level when it's nested (getter->ruby->eval->getter).
    if (out->uncloneable) {
        *out = Serialized();
        auto recv = v8::Undefined(st.isolate);
        v8::Local<v8::Context> safe_context;
        v8::Local<v8::Function> filter;
        if (get_safe_context(st).ToLocal(&safe_context) &&
            get_filter(st, safe_context).ToLocal(&filter) &&
            filter->Call(safe_context, recv, 1, &v).ToLocal(&v))
            *out = Serialized(st, v);
    }
    if (out->data) return true;
    if (!try_catch.HasTerminated() &&
        (st.terminate_requested.load() || st.isolate->IsExecutionTerminating())) {
        if (st.terminate_requested.load())
            st.isolate->TerminateExecution();
        return false;
    }
    try_catch.ReThrow();
    return false;
}

struct ReplyChecks
{
    bool memory;
    bool rejections;
};

// throws JS exception on serialization error
bool reply(State& st, v8::Local<v8::Value> v, ReplyChecks checks = {},
           bool *uncloneable = nullptr, const Serialized *error_value = nullptr)
{
    Serialized serialized;
    if (!serialize_reply(st, v, &serialized)) {
        if (uncloneable) *uncloneable = serialized.uncloneable;
        return false;
    }
    if (checks.memory &&
        confirm_external_memory_exceeded(st, /*require_external_growth=*/true)) {
        trigger_memory_error(st);
        return false;
    }
    // Serializing the result can run getters and their microtasks.
    if (checks.rejections && throw_unhandled_rejection(st)) return false;
    // Follows the response instead of being a part of it, so that Ruby still gets
    // the error if it can't decode the value. See deserialize() on the Ruby side.
    bool has_error_value = error_value && error_value->data;
    if (has_error_value) {
        uint32_t size = static_cast<uint32_t>(serialized.size);
        uint8_t header[1 + sizeof(size)] = {'v'}; // value marker
        memcpy(&header[1], &size, sizeof(size));
        v8_reply(st.ruby_context, header, sizeof(header));
    }
    v8_reply(st.ruby_context, serialized.data, serialized.size);
    if (has_error_value)
        v8_reply(st.ruby_context, error_value->data, error_value->size);
    return true;
}

bool reply(State& st, v8::Local<v8::Value> result, v8::Local<v8::Value> err,
           ReplyChecks checks = {}, const Serialized *error_value = nullptr)
{
    v8::TryCatch try_catch(st.isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    v8::Local<v8::Value> fields[] = {result, err};
    auto response = v8::Array::New(st.isolate, fields, 2);
    bool uncloneable = false;
    if (reply(st, response, checks, &uncloneable, error_value)) return true;
    if (st.terminate_requested.load() || !try_catch.CanContinue()) {
        if (try_catch.HasCaught())
            try_catch.ReThrow();
        return false;
    }
    if (!uncloneable) {
        try_catch.ReThrow();
        return false;
    }
    v8::String::Utf8Value s(st.isolate, try_catch.Exception());
    const char *message = *s ? *s : "unexpected failure";
    // return an {"error": "foo could not be cloned"} object
    auto error = v8::Object::New(st.isolate);
    auto key = v8::String::NewFromUtf8Literal(st.isolate, "error");
    v8::Local<v8::String> val;
    if (!v8::String::NewFromUtf8(st.isolate, message).ToLocal(&val)) {
        val = v8::String::NewFromUtf8Literal(st.isolate, "unexpected error");
    }
    // Not Set(), that can call setters on Array.prototype or Object.prototype.
    error->CreateDataProperty(st.context, key, val).Check();
    response->CreateDataProperty(st.context, 0, error).Check();
    if (!reply(st, response, checks)) {
        if (!st.terminate_requested.load() && try_catch.HasCaught())
            try_catch.ReThrow();
        return false;
    }
    return true;
}

// For small values that don't run JS when they're serialized. That can still fail if
// a termination interrupts it. |nested| means that it is for an enclosing call.
void reply_retry(State& st, v8::Local<v8::Value> response, bool nested)
{
    v8::TryCatch try_catch(st.isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    bool ok = reply(st, response);
    bool terminated = false;
    while (!ok && (try_catch.HasTerminated() || st.isolate->IsExecutionTerminating())) {
        terminated = true;
        if (!nested) {
            st.terminate_requested.store(0);
            st.err_reason = NO_ERROR;
        }
        st.isolate->CancelTerminateExecution();
        try_catch.Reset();
        ok = reply(st, response);
    }
    if (!ok) reply_too_big(st);
    if (terminated && nested) st.isolate->TerminateExecution();
}

v8::Local<v8::Value> sanitize(State& st, v8::Local<v8::Value> v)
{
    // punch through proxies
    while (v->IsProxy()) v = v8::Proxy::Cast(*v)->GetTarget();
    // V8's serializer doesn't accept symbols
    if (v->IsSymbol()) return v8::Symbol::Cast(*v)->Description(st.isolate);
    // TODO(bnoordhuis) replace this hack with something more principled
    if (v->IsFunction()) {
        auto type = v8::NewStringType::kNormal;
        const size_t size = sizeof(js_function_marker) / sizeof(*js_function_marker);
        return v8::String::NewFromTwoByte(st.isolate, js_function_marker, type, size).ToLocalChecked();
    }
    if (v->IsWeakMap() || v->IsWeakSet() || v->IsMapIterator() || v->IsSetIterator()) {
        bool is_key_value;
        v8::Local<v8::Array> array;
        if (v8::Object::Cast(*v)->PreviewEntries(&is_key_value).ToLocal(&array)) {
            return array;
        }
    }
    return v;
}

// Reading the exception's stack property can run user JS. |stack_property| is for
// callers that need it too.
v8::Local<v8::Value> to_error(State& st, v8::TryCatch *try_catch, int cause,
                              v8::Local<v8::Value> *stack_property = nullptr)
{
    std::vector<char> buf;

    if (cause == NO_ERROR) {
        return v8::String::Empty(st.isolate);
    } else if (cause == MEMORY_ERROR || cause == TERMINATED_ERROR) {
        set_error_message(buf, cause,
                          cause == MEMORY_ERROR ? "out of memory" : "terminated");
        return string_from_bytes(st.isolate, buf);
    } else if (cause == PARSE_ERROR) {
        auto message = try_catch->Message();
        if (!message.IsEmpty()) {
            v8::String::Utf8Value s(st.isolate, message->Get());
            v8::String::Utf8Value name(st.isolate, message->GetScriptResourceName());
            if (*s && *name) {
                buf.push_back(static_cast<char>(cause));
                append_utf8(buf, s);
                append_literal(buf, " at ");
                append_utf8(buf, name);
                auto line = message->GetLineNumber(st.context).FromMaybe(0);
                auto column = message->GetStartColumn(st.context).FromMaybe(0);
                append_format(buf, ":%d:%d", line, column);
                return string_from_bytes(st.isolate, buf);
            }
        }
        set_fallback_error(st, try_catch, cause, buf);
    } else {
        v8::Local<v8::Value> t;
        if (try_catch->StackTrace(st.context).ToLocal(&t)) {
            if (stack_property) *stack_property = t;
            v8::String::Utf8Value s(st.isolate, t);
            if (*s) {
                if (cause == RUNTIME_ERROR) {
                    auto exception_message = try_catch->Message();
                    auto captured = exception_message.IsEmpty()
                        ? v8::String::Empty(st.isolate) : exception_message->Get();
                    v8::String::Utf8Value message(st.isolate, captured);
                    // Use V8's captured text without calling exception.toString().
                    const char *text = *message;
                    size_t length = text ? message.length() : 0;
                    static const char prefix[] = "Uncaught ";
                    if (length >= sizeof(prefix)-1 &&
                        !memcmp(text, prefix, sizeof(prefix)-1)) {
                        text += sizeof(prefix)-1;
                        length -= sizeof(prefix)-1;
                    }
                    size_t slen = s.length();
                    bool matched = !exception_message.IsEmpty() && text &&
                        slen >= length && !memcmp(*s, text, length) &&
                        (slen == length || (*s)[length] == '\n');
                    if (!matched) {
                        // Custom stack headers may differ from V8's captured
                        // text. Retain their legacy first-line formatting.
                        const char *nl = static_cast<const char*>(memchr(*s, '\n', slen));
                        text = *s;
                        length = nl ? static_cast<size_t>(nl - *s) : slen;
                    }
                    buf.push_back(static_cast<char>(cause));
                    append_bytes(buf, text, length);
                    auto error = string_from_bytes(st.isolate, buf);
                    // A matching header can contain any number of message
                    // newlines; only the remaining stack belongs in backtrace.
                    size_t offset = length < slen ? length + 1 : slen;
                    buf.clear();
                    append_bytes(buf, *s + offset, slen - offset);
                    auto stack = string_from_bytes(st.isolate, buf);
                    v8::Local<v8::Value> fields[] = {error, stack};
                    return v8::Array::New(st.isolate, fields, 2);
                }
                buf.push_back(static_cast<char>(cause));
                append_utf8(buf, s);
            } else {
                set_fallback_error(st, try_catch, cause, buf);
            }
        } else {
            set_fallback_error(st, try_catch, cause, buf);
        }
    }
    return string_from_bytes(st.isolate, buf);
}

#ifdef __linux__
// V8 needs 8 random bytes several times per context. On its own it opens /dev/urandom
// and reads 4 kB each time, which is a noticeable part of what a new context costs.
bool random_bytes(unsigned char *buf, size_t len)
{
    // V8 still does that if this fails, for example early during boot.
    return getrandom(buf, len, GRND_NONBLOCK) == static_cast<ssize_t>(len);
}
#endif

extern "C" void v8_global_init(const char *flags, size_t len, int is_single_threaded)
{
    single_threaded = is_single_threaded ? 1 : 0;
#ifdef __linux__
    v8::V8::SetEntropySource(random_bytes);
#endif
    // This phase can remove the interrupt check from the wrong loop, such as one
    // that creates a new Array(1000) each time around. Nothing can stop that loop
    // then: not a timeout, Context#stop or max_memory. Set before the caller's
    // flags so that they can turn it back on.
    // TODO: drop once V8 fixes LoopStackCheckElisionReducer
    v8::V8::SetFlagsFromString("--no-turboshaft-loop-unrolling");
    if (flags && len > 0) {
        const char *s = flags;
        const char *end = flags + len;
        while (s < end) {
            const void *nul = memchr(s, '\0', static_cast<size_t>(end - s));
            size_t flag_len = nul
                ? static_cast<size_t>(static_cast<const char*>(nul) - s)
                : static_cast<size_t>(end - s);
            if (flag_len > 0) {
                v8::V8::SetFlagsFromString(s, flag_len);
            }
            s += flag_len + (nul ? 1 : 0);
        }
    }
    v8::V8::InitializeICU();
    if (single_threaded) {
        // V8's own controller locks a mutex the first time it sees each kind of trace
        // event, even though nobody records them. If a thread runs its first script
        // while ruby forks, the child could wait for that mutex forever.
        platform = v8::platform::NewSingleThreadedDefaultPlatform(
            v8::platform::IdleTaskSupport::kDisabled,
            v8::platform::InProcessStackDumping::kDisabled,
            std::make_unique<v8::TracingController>()).release();
    } else {
        platform = v8::platform::NewDefaultPlatform().release();
    }
    v8::V8::InitializePlatform(platform);
    v8::V8::Initialize();
}

struct MemoryUsage
{
    uint64_t heap;
    uint64_t v8_external;
    uint64_t external;

    bool exceeds(int64_t limit) const
    {
        if (limit <= 0)
            return false;
        uint64_t cap = static_cast<uint64_t>(limit);
        return heap > cap || external > cap - heap;
    }
};

MemoryUsage measure_memory(State& st)
{
    v8::HeapStatistics s;
    st.isolate->GetHeapStatistics(&s);
    // V8's HeapStatistics only counts ArrayBuffer backing stores. Wasm
    // memory is charged separately, even before JS accesses memory.buffer.
    // Despite its name, this is V8's public read-only isolate-wide counter.
    int64_t registered = v8::ExternalMemoryAccounter::
        GetTotalAmountOfExternalAllocatedMemoryForTesting(st.isolate);
    uint64_t buffers = s.external_memory();
    uint64_t v8_external = registered > 0 ? static_cast<uint64_t>(registered) : 0;
    uint64_t allocated = st.allocated_external_bytes.load(std::memory_order_relaxed);
    // Only the ArrayBuffer part overlaps our allocator. Keep the larger of
    // those two counts (resizable vs. shared) and add the managed memory once.
    uint64_t managed = v8_external > buffers ? v8_external - buffers : 0;
    uint64_t external = managed + (allocated > buffers ? allocated : buffers);
    return {static_cast<uint64_t>(s.used_heap_size()), v8_external, external};
}

void trigger_memory_error(State& st)
{
    if (st.pending_external_memory_check_gen)
        st.external_memory_check_gen++;
    st.err_reason = MEMORY_ERROR;
    st.memory_error_raised = true;
    st.terminate_requested.fetch_or(NON_WATCHDOG_TERMINATION);
    st.isolate->TerminateExecution();
}

// V8 calls this right before aborting the process with a fatal OOM ("Reached
// heap limit" or "Ineffective mark-compacts near heap limit"). Grant temporary
// headroom and terminate JS so Ruby receives V8OutOfMemoryError instead of
// SIGTRAP. Cap the bumps so an uninterruptible native loop cannot grow the
// heap without bound.
size_t v8_near_heap_limit_callback(void *data,
                                   size_t current_heap_limit,
                                   size_t initial_heap_limit)
{
    State& st = *static_cast<State*>(data);
    trigger_memory_error(st);
    constexpr int kMaxNearHeapLimitBumps = 4;
    if (st.near_heap_limit_bumps >= kMaxNearHeapLimitBumps)
        return current_heap_limit;
    st.near_heap_limit_bumps++;
    size_t bump = initial_heap_limit / 4;
    if (bump < (32ULL << 20)) bump = 32ULL << 20;
    if (bump > (256ULL << 20)) bump = 256ULL << 20;
    if (current_heap_limit > std::numeric_limits<size_t>::max() - bump)
        return std::numeric_limits<size_t>::max();
    return current_heap_limit + bump;
}

// Permit a small fixed heap margin for script compilation during post-OOM
// recovery or tiny-max_memory / oversized-snapshot evals, without allowing
// large or repeated stair-step growth while already over limit.
constexpr uint64_t kRecoveryHeapAllowance = 1ULL << 20;

bool heap_grew_past_recovery_allowance(const State& st, uint64_t heap)
{
    uint64_t cap = static_cast<uint64_t>(st.max_memory);
    if (heap <= st.checked_heap_bytes)
        return false;
    if ((st.memory_error_raised || st.checked_heap_bytes > cap) &&
        heap - st.checked_heap_bytes <= kRecoveryHeapAllowance)
        return false;
    return true;
}

bool confirm_external_memory_exceeded(State& st, bool require_external_growth)
{
    if (st.max_memory <= 0 ||
        st.terminate_requested.load() ||
        st.isolate->IsExecutionTerminating()) {
        return false;
    }
    if (st.external_allocation_oom.exchange(false, std::memory_order_acq_rel)) {
        st.rejected_alloc_gc_epoch.store(0, std::memory_order_relaxed);
        return true;
    }
    MemoryUsage usage = measure_memory(st);
    uint64_t alloc_count = st.external_alloc_count.load(std::memory_order_relaxed);
    uint64_t cap = static_cast<uint64_t>(st.max_memory);
    if (!usage.exceeds(st.max_memory)) {
        st.memory_error_raised = false;
        st.checked_external_alloc_count = alloc_count;
        st.checked_v8_external_memory = usage.v8_external;
        st.checked_heap_bytes = usage.heap;
        return false;
    }
    if (usage.external == 0) {
        // Pure-heap growth that bypassed GC (e.g. a single large Large Object
        // Space allocation). Skip after a prior OOM (to allow recovery evals)
        // or when heap has not grown past the baseline/cap (tiny max_memory
        // and oversized snapshot baselines).
        if (!heap_grew_past_recovery_allowance(st, usage.heap))
            return false;
    } else if (require_external_growth &&
               usage.heap > cap &&
               alloc_count == st.checked_external_alloc_count &&
               usage.v8_external <= st.checked_v8_external_memory) {
        // Skip LowMemoryNotification at reply time when heap alone is over limit
        // and neither external memory nor pure heap grew materially.
        if (!heap_grew_past_recovery_allowance(st, usage.heap))
            return false;
    }
    st.external_memory_check_gen++;
    st.in_external_memory_check = true;
    st.isolate->LowMemoryNotification();
    st.in_external_memory_check = false;
    usage = measure_memory(st);
    alloc_count = st.external_alloc_count.load(std::memory_order_relaxed);
    if (!usage.exceeds(st.max_memory)) {
        st.memory_error_raised = false;
        st.checked_heap_bytes = usage.heap;
        st.checked_external_alloc_count = alloc_count;
        st.checked_v8_external_memory = usage.v8_external;
        return false;
    }
    // Set the post-GC baseline on the first OOM or if memory decreased, but
    // never ratchet it upward while already over limit.
    if (!st.memory_error_raised || usage.heap < st.checked_heap_bytes)
        st.checked_heap_bytes = usage.heap;
    return true;
}

void v8_check_external_memory(v8::Isolate*, void *data)
{
    State& st = *static_cast<State*>(data);
    uint64_t pending_gen = st.pending_external_memory_check_gen;
    st.pending_external_memory_check_gen = 0;
    if (pending_gen != st.external_memory_check_gen)
        return;
    if (confirm_external_memory_exceeded(st, /*require_external_growth=*/false))
        trigger_memory_error(st);
}

void v8_gc_callback(v8::Isolate*, v8::GCType, v8::GCCallbackFlags, void *data)
{
    State& st = *static_cast<State*>(data);
    st.gc_epoch.fetch_add(1, std::memory_order_release);
    if (st.in_external_memory_check)
        return;
    MemoryUsage usage = measure_memory(st);
    uint64_t cap = static_cast<uint64_t>(st.max_memory);
    if (usage.heap <= cap || !st.memory_error_raised || usage.heap < st.checked_heap_bytes)
        st.checked_heap_bytes = usage.heap;
    if (usage.v8_external < st.checked_v8_external_memory)
        st.checked_v8_external_memory = usage.v8_external;
    if (usage.heap > cap) {
        // While idle, this ends the next evaluation. That could be the one that frees
        // the memory, so don't do it if there was an error already. During a recovery
        // evaluation, an incremental or minor GC may also run before JS drops the
        // oversized reference; allow small overhead within kRecoveryHeapAllowance
        // above the evaluation's starting heap without letting the heap grow
        // unboundedly. Attach can run JS too, in getters and setters.
        uint64_t baseline = st.eval_start_heap_bytes > st.checked_heap_bytes
            ? st.eval_start_heap_bytes : st.checked_heap_bytes;
        bool grew_during_recovery = usage.heap > baseline &&
            usage.heap - baseline > kRecoveryHeapAllowance;
        if (!st.memory_error_raised || (is_nested(st) && grew_during_recovery)) {
            trigger_memory_error(st);
        }
        return;
    }
    st.memory_error_raised = false;
    // Only queue interrupts inside active eval/call/pump/attach so idle GC does not
    // leave a stale interrupt for a later recovery evaluation.
    if (is_nested(st) &&
        (st.external_allocation_oom.load(std::memory_order_acquire) ||
         (usage.external > 0 && usage.exceeds(st.max_memory)))) {
        request_external_memory_check(st);
    }
}

// Context embedder data slot for the function that new_context() calls. Slot 0 has
// a special meaning for V8's debugger.
constexpr int kSnapshotRestoreSlot = 1;

// Creates a context. If it comes from a snapshot whose script defined properties
// that V8 adds itself, puts back the script's version (see snapshot_guard_source).
v8::Local<v8::Context> new_context(v8::Isolate *isolate)
{
    auto context = v8::Context::New(isolate);
    if (context.IsEmpty()) return context;
    if (context->GetNumberOfEmbedderDataFields() > kSnapshotRestoreSlot) {
        // The caller's scope can last as long as the context.
        v8::HandleScope handle_scope(isolate);
        auto undefined = v8::Undefined(isolate);
        auto restore = context->GetEmbedderDataV2(kSnapshotRestoreSlot).As<v8::Function>();
        // Can't throw: V8 adds these properties as configurable ones.
        // Execution can still be terminated (for example during Snapshot#warmup!).
        if (restore->Call(context, undefined, 0, nullptr).IsEmpty())
            return {};
        // Let go of it, because it keeps the script's versions alive.
        context->SetEmbedderDataV2(kSnapshotRestoreSlot, undefined);
    }
    return context;
}

// Where a snapshot keeps the context for new_safe_context().
constexpr size_t kSafeContextIndex = 0;

uint32_t read_le32(const uint8_t *p)
{
    return static_cast<uint32_t>(p[0])
         | static_cast<uint32_t>(p[1]) << 8
         | static_cast<uint32_t>(p[2]) << 16
         | static_cast<uint32_t>(p[3]) << 24;
}

// Creates a context that no snapshot script has run in, unlike Context::New(). Like
// that one it returns an empty handle if it fails.
v8::Local<v8::Context> new_safe_context(v8::Isolate *isolate, const v8::StartupData& blob)
{
    // Not using a snapshot, or one from a version that didn't add this context.
    if (!blob.raw_size ||
        read_le32(reinterpret_cast<const uint8_t*>(blob.data)) <= 1 + kSafeContextIndex)
        return v8::Context::New(isolate);
    return v8::Context::FromSnapshot(isolate, kSafeContextIndex)
        .FromMaybe(v8::Local<v8::Context>());
}

void is_map(const v8::FunctionCallbackInfo<v8::Value>& info)
{
    info.GetReturnValue().Set(info[0]->IsMap());
}

void is_set(const v8::FunctionCallbackInfo<v8::Value>& info)
{
    info.GetReturnValue().Set(info[0]->IsSet());
}

void is_passthrough(const v8::FunctionCallbackInfo<v8::Value>& info)
{
    v8::Local<v8::Value> v = info[0];
    bool ok = v->IsDate() || v->IsRegExp() || v->IsBooleanObject() ||
              v->IsNumberObject() || v->IsStringObject() ||
              v->IsBigIntObject();
    if (!ok && v->IsNativeError()) {
        auto isolate = info.GetIsolate();
        auto ctx = isolate->GetCurrentContext();
        auto cause_key = v8::String::NewFromUtf8Literal(isolate, "cause");
        ok = !v.As<v8::Object>()->HasRealNamedProperty(ctx, cause_key).FromMaybe(true);
    } else if (!ok && v->IsArrayBuffer()) {
        auto buf = v.As<v8::ArrayBuffer>();
        ok = !buf->WasDetached() &&
             buf->ByteLength() <= std::numeric_limits<uint32_t>::max();
    } else if (!ok && v->IsArrayBufferView()) {
        auto view = v.As<v8::ArrayBufferView>();
        if (!view->HasBuffer()) {
            ok = true;
        } else {
            auto buf = view->Buffer();
            ok = !buf->IsSharedArrayBuffer() && !buf->WasDetached() &&
                 buf->ByteLength() <= std::numeric_limits<uint32_t>::max();
        }
    }
    info.GetReturnValue().Set(ok);
}

// This and get_filter() can run at any time, even with hardly any stack left or when
// JS has to end. If they return nothing, an exception or a termination is pending.
v8::MaybeLocal<v8::Context> get_safe_context(State& st)
{
    if (!st.safe_context.IsEmpty()) return st.safe_context.Get(st.isolate);
    auto context = new_safe_context(st.isolate, st.snapshot_blob);
    if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) {
        if (st.terminate_requested.load())
            st.isolate->TerminateExecution();
        return {};
    }
    if (context.IsEmpty()) {
        // V8 runs a script for flags like --expose-gc, but doesn't throw if it fails.
        auto message = v8::String::NewFromUtf8Literal(
            st.isolate, "Maximum call stack size exceeded");
        st.isolate->ThrowException(v8::Exception::RangeError(message));
        return {};
    }
    st.safe_context.Reset(st.isolate, context);
    return context;
}

v8::MaybeLocal<v8::Function> get_filter(State& st, v8::Local<v8::Context> safe_context)
{
    if (!st.safe_context_function.IsEmpty()) return st.safe_context_function.Get(st.isolate);
    v8::Isolate::SuppressMicrotaskExecutionScope no_microtasks(st.isolate); // of the user
    v8::Context::Scope context_scope(safe_context);
    auto source = v8::String::NewFromUtf8Literal(st.isolate, safe_context_script_source);
    auto filename = v8::String::NewFromUtf8Literal(st.isolate, "safe_context_script.js");
    v8::ScriptOrigin origin(filename);
    v8::Local<v8::Script> script;
    v8::Local<v8::Value> function_v;
    v8::Local<v8::Function> functions[3];
    if (!v8::Script::Compile(safe_context, source, &origin).ToLocal(&script) ||
        !script->Run(safe_context).ToLocal(&function_v) ||
        !v8::Function::New(safe_context, is_map).ToLocal(&functions[0]) ||
        !v8::Function::New(safe_context, is_set).ToLocal(&functions[1]) ||
        !v8::Function::New(safe_context, is_passthrough).ToLocal(&functions[2])) return {};
    auto recv = v8::Undefined(st.isolate);
    v8::Local<v8::Value> args[] = {functions[0], functions[1], functions[2]};
    if (!function_v.As<v8::Function>()->Call(safe_context, recv, 3, args)
             .ToLocal(&function_v)) return {};
    st.safe_context_function.Reset(st.isolate, function_v.As<v8::Function>());
    return function_v.As<v8::Function>();
}

constexpr uint32_t kStateSlot = 0;

void promise_rejected(v8::PromiseRejectMessage message)
{
    auto isolate = v8::Isolate::GetCurrent();
    State& st = *static_cast<State*>(isolate->GetData(kStateSlot));
    auto& pending = st.rejected_promises;
    if (message.GetEvent() == v8::kPromiseRejectWithNoHandler) {
        pending.emplace_back(isolate, message.GetPromise());
        return;
    }
    if (message.GetEvent() != v8::kPromiseHandlerAddedAfterReject) return;
    // Drop the common reject().catch(...) case immediately, and others too if there are
    // few promises to look at.
    constexpr size_t kMaxScan = 32;
    if (pending.empty()) return;
    if (pending.back() == message.GetPromise()) {
        pending.pop_back();
        return;
    }
    if (pending.size() <= kMaxScan) {
        for (size_t i = pending.size(); i-- > 0; ) {
            if (pending[i] == message.GetPromise()) {
                pending.erase(pending.begin() + i);
                break;
            }
        }
        return;
    }
    // With more of them, wait until about half can go. That keeps the total work linear.
    st.handled_rejections++;
    if (st.handled_rejections < 2 * kMaxScan ||
        st.handled_rejections < pending.size() / 2) return;
    st.handled_rejections = 0;
    size_t kept = 0;
    for (auto& handle : pending) {
        v8::HandleScope scope(isolate);
        // V8 calls this before it adds the handler.
        if (handle == message.GetPromise() || handle.Get(isolate)->HasHandler()) continue;
        if (&pending[kept] != &handle) pending[kept] = std::move(handle);
        kept++;
    }
    pending.resize(kept);
}

// A handler can be installed by a later microtask or by JS that resumes after
// a nested Ruby callback. Only the outermost dispatch can report a rejection.
bool throw_unhandled_rejection(State& st)
{
    if (st.rejected_promises.empty() || call_depth(st) != 1 ||
        st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) return false;
    auto pending = std::move(st.rejected_promises);
    st.rejected_promises.clear();
    st.handled_rejections = 0;
    for (auto& handle : pending) {
        v8::HandleScope scope(st.isolate);
        auto promise = handle.Get(st.isolate);
        if (!promise->HasHandler()) {
            st.isolate->ThrowException(promise->Result());
            return true;
        }
    }
    return false;
}

extern "C" State *v8_thread_init(Context *c, const uint8_t *snapshot_buf,
                                 size_t snapshot_len, int64_t max_memory,
                                 int options)
{
    allow_reading_jit_code();
    State *pst = new State{};
    State& st = *pst;
    st.external_memory_check_gen = 1;
    st.gc_epoch.store(1, std::memory_order_relaxed);
    st.verbose_exceptions = options & MINI_RACER_VERBOSE_EXCEPTIONS;
    st.capture_error_values = options & MINI_RACER_CAPTURE_ERROR_VALUES;
    st.ruby_context = c;
    v8::Isolate::CreateParams params;
    if (max_memory > 0) {
        size_t size_max = std::numeric_limits<size_t>::max();
        uint64_t mm = static_cast<uint64_t>(max_memory);
        size_t memory_limit = mm < size_max ? static_cast<size_t>(mm) : size_max;
        size_t alloc_limit = snapshot_len > memory_limit ? snapshot_len : memory_limit;
        st.allocator.reset(
            new BoundedArrayBufferAllocator(alloc_limit, memory_limit, pst));
        // V8's default old-generation limit can be smaller than a large
        // max_memory (e.g. >1 GiB); raise it while keeping headroom in the
        // 4 GiB pointer-compression cage for NearHeapLimitCallback recovery.
        constexpr uint64_t kLargeMaxMemoryThreshold = 1ULL << 30;
        constexpr size_t kMaxConfiguredOldGen = 3ULL << 30;
        if (mm > kLargeMaxMemoryThreshold) {
            size_t old_gen = memory_limit < kMaxConfiguredOldGen
                ? memory_limit : kMaxConfiguredOldGen;
            params.constraints.set_max_old_generation_size_in_bytes(old_gen);
        }
    } else {
        st.allocator.reset(v8::ArrayBuffer::Allocator::NewDefaultAllocator());
    }
    params.array_buffer_allocator = st.allocator.get();
    if (snapshot_len) {
        st.snapshot_blob.data = reinterpret_cast<const char*>(snapshot_buf);
        st.snapshot_blob.raw_size = snapshot_len;
        params.snapshot_blob = &st.snapshot_blob;
    }
    st.isolate = v8::Isolate::New(params);
    st.max_memory = max_memory;
    {
        v8::Locker locker(st.isolate);
        v8::Isolate::Scope isolate_scope(st.isolate);
        v8::HandleScope handle_scope(st.isolate);
        st.context = new_context(st.isolate);
        v8::Context::Scope context_scope(st.context);
        st.isolate->SetData(kStateSlot, pst);
        if (options & MINI_RACER_RAISE_ON_UNHANDLED_REJECTION) {
            st.isolate->SetPromiseRejectCallback(promise_rejected);
        }
        // Enable GC and allocator enforcement only after internal setup
        // completes so that oversized snapshots cannot terminate it.
        if (st.max_memory > 0) {
            st.checked_heap_bytes = measure_memory(st).heap;
            st.isolate->AddGCEpilogueCallback(v8_gc_callback, pst);
            st.allocator_enforcing.store(true, std::memory_order_release);
        }
        st.isolate->AddNearHeapLimitCallback(v8_near_heap_limit_callback, pst);
        st.isolate->AutomaticallyRestoreInitialHeapLimit(0.5);
        if (single_threaded) {
            st.persistent_context.Reset(st.isolate, st.context);
            return pst; // intentionally returning early and keeping alive
        }
        v8_thread_main(c, pst);
    }
    delete pst;
    return nullptr;
}

// Public v8::Isolate::TerminateExecution() only schedules a stack-guard
// interrupt. When returning from an API callback on an interrupt, trigger a
// stack-guard check right away so the uncatchable termination exception is
// already pending and straight-line JS or try/catch cannot run after it.
void terminate_now(State& st)
{
    st.isolate->TerminateExecution();
    if (st.isolate->IsExecutionTerminating()) return;
    v8::HandleScope handle_scope(st.isolate);
    auto ctx = st.context.IsEmpty() ? st.isolate->GetCurrentContext() : st.context;
    if (ctx.IsEmpty()) return;
    auto gap = v8::String::NewFromUtf8Literal(st.isolate, " ");
    if (!v8::JSON::Stringify(ctx, v8::Null(st.isolate), gap).IsEmpty() &&
        !st.isolate->IsExecutionTerminating()) {
        v8::Local<v8::Script> script;
        auto source = v8::String::NewFromUtf8Literal(st.isolate, "for(;;);");
        if (v8::Script::Compile(ctx, source).ToLocal(&script))
            (void)script->Run(ctx);
    }
}

// Fails with a RangeError if that leaves hardly any stack for what comes next. A
// callback can use this context, and V8 needs stack to serialize the response,
// even if that's just an error.
[[gnu::noinline]] void serialize_callback_request(State& st, v8::Local<v8::Value> v,
                                                  Serialized *out)
{
    char reserved[32 << 10];
    serialize_reply(st, v, out);
    asm volatile("" : : "r"(reserved) : "memory"); // else it's optimized out
}

void v8_api_callback(const v8::FunctionCallbackInfo<v8::Value>& info)
{
    auto ext = v8::External::Cast(*info.DataV2());
    Callback *cb = static_cast<Callback*>(ext->Value(kCallbackExternalTag));
    State& st = *cb->st;
    v8::LocalVector<v8::Value> values(st.isolate); // [args..., callback id]
    for (int i = 0, n = info.Length(); i < n; i++)
        values.push_back(sanitize(st, info[i]));
    values.push_back(v8::Int32::New(st.isolate, cb->id));
    auto request = v8::Array::New(st.isolate, values.data(), values.size());
    {
        Serialized serialized;
        serialize_callback_request(st, request, &serialized);
        if (!serialized.data) return; // exception pending
        uint8_t marker = 'c'; // callback marker
        v8_reply(st.ruby_context, &marker, 1);
        v8_reply(st.ruby_context, serialized.data, serialized.size);
    }
    const uint8_t *p;
    size_t n;
    for (;;) {
        v8_roundtrip(st.ruby_context, &p, &n);
        if (*p == 'c') // callback reply
            break;
        if (*p == TOO_BIG) { // the request, so ruby didn't get it
            st.isolate->ThrowException(v8::Exception::RangeError(
                v8::String::NewFromUtf8Literal(
                    st.isolate, "callback arguments are too big or out of memory")));
            return;
        }
        if (*p == 'e') { // ruby exception pending
            if (st.terminate_requested.load() & INTERRUPT_TERMINATION) {
                terminate_now(st);
                return;
            }
            v8::Local<v8::String> message;
            auto type = v8::NewStringType::kNormal;
            if (n - 1 > static_cast<size_t>(std::numeric_limits<int>::max()) ||
                !v8::String::NewFromUtf8(st.isolate,
                                         reinterpret_cast<const char*>(p+1),
                                         type, static_cast<int>(n-1)).ToLocal(&message)) {
                message = v8::String::NewFromUtf8Literal(st.isolate, "Ruby exception");
            }
            auto exception = v8::Exception::Error(message);
            st.ruby_exception.Reset(st.isolate, exception);
            st.isolate->ThrowException(exception);
            return;
        }
        v8_dispatch(st.ruby_context);
    }
    st.external_allocation_rejected.store(false, std::memory_order_relaxed);
    v8::ValueDeserializer des(st.isolate, p+1, n-1);
    des.ReadHeader(st.context).Check();
    v8::Local<v8::Value> result;
    if (!des.ReadValue(st.context).ToLocal(&result)) {
        if (st.max_memory > 0 &&
            (st.external_allocation_rejected.exchange(false, std::memory_order_relaxed) ||
             (n - 1) > static_cast<size_t>(st.max_memory))) {
            trigger_memory_error(st);
        }
        return; // exception or termination pending
    }
    info.GetReturnValue().Set(result);
}

struct JavascriptCallScope
{
    State& st;
    int& depth;
    // Ruby keeps the exception of a callback for the call that the callback is part of,
    // and drops it when that call returns. JS can still have the object that stands for
    // it, but in any other call that's just an error.
    v8::Global<v8::Value> outer_ruby_exception;

    explicit JavascriptCallScope(State& st, bool attach = false)
        : st(st), depth(attach ? st.attach_depth : st.javascript_call_depth),
          outer_ruby_exception(std::move(st.ruby_exception)) { depth++; }

    ~JavascriptCallScope()
    {
        depth--;
        st.ruby_exception = std::move(outer_ruby_exception);
        if (is_nested(st)) return;
        // Discard rejections masked by a synchronous exception, rejected await
        // or termination.
        st.rejected_promises.clear();
        st.handled_rejections = 0;
        st.pending_warnings.clear();
    }
};

struct OutermostEvalMemoryScope
{
    State& st;
    bool active;
    bool had_memory_error;

    OutermostEvalMemoryScope(State& st, bool outermost)
        : st(st), active(outermost), had_memory_error(st.memory_error_raised)
    {
        if (active && st.max_memory > 0 && st.memory_error_raised)
            st.eval_start_heap_bytes = measure_memory(st).heap;
        reset();
    }

    ~OutermostEvalMemoryScope()
    {
        if (active) {
            if (st.max_memory > 0 && !had_memory_error && st.memory_error_raised) {
                // Capture the settled post-OOM heap once JS actually stops, so a
                // recovery eval isn't terminated by a GC that runs before JS frees memory.
                st.checked_heap_bytes = measure_memory(st).heap;
            }
            st.eval_start_heap_bytes = 0;
        }
        reset();
    }

    void reset()
    {
        if (!active) return;
        if (st.pending_external_memory_check_gen)
            st.external_memory_check_gen++;
        st.near_heap_limit_bumps = 0;
        st.external_allocation_oom.store(false, std::memory_order_relaxed);
        st.external_allocation_rejected.store(false, std::memory_order_relaxed);
        st.rejected_alloc_gc_epoch.store(0, std::memory_order_relaxed);
    }
};

void throw_nested_await_call(State& st)
{
    // V8 does not run microtask checkpoints recursively. A nested await call
    // from an attached Ruby callback can therefore deadlock, so reject it
    // before entering JavaScript.
    auto message = v8::String::NewFromUtf8Literal(
        st.isolate, "nested call_await/eval_await is not supported");
    st.isolate->ThrowException(v8::Exception::Error(message));
}

void ensure_message_listener(State& st);
bool flush_pending_warnings(State& st);

struct DeferWarningsScope
{
    State& st;
    bool prev;

    explicit DeferWarningsScope(State& st) : st(st), prev(st.defer_warnings)
    {
        st.defer_warnings = true;
    }

    ~DeferWarningsScope()
    {
        st.defer_warnings = prev;
    }
};

// awaits |*result| if it's a promise; false means an exception is pending
bool await_promise(State& st, v8::Local<v8::Value> *result)
{
    if (!(*result)->IsPromise()) return true;
    if (!st.verbose_exceptions)
        ensure_message_listener(st);
    auto promise = result->As<v8::Promise>();
    for (;;) {
        if (!st.terminate_requested.load() && !st.isolate->IsExecutionTerminating()) {
            {
                DeferWarningsScope defer(st);
                v8::MicrotasksScope::PerformCheckpoint(st.isolate);
            }
            if (!st.pending_warnings.empty() && !flush_pending_warnings(st))
                return false;
        }
        switch (promise->State()) {
        case v8::Promise::kFulfilled:
            *result = promise->Result();
            return true;
        case v8::Promise::kRejected:
            st.isolate->ThrowException(promise->Result());
            return false;
        case v8::Promise::kPending:
            break;
        }
        if (confirm_external_memory_exceeded(st, /*require_external_growth=*/false)) {
            trigger_memory_error(st);
            return false;
        }
        // This turn is over. Don't block on a pending promise if another
        // promise was rejected and no microtask handled it.
        if (throw_unhandled_rejection(st)) return false;
        st.waiting_for_task.store(true);
        if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) {
            st.waiting_for_task.store(false);
            return false;
        }
        // blocks until the next task; a concurrent v8_terminate_execution
        // observes waiting_for_task and posts one to end the wait
        {
            DeferWarningsScope defer(st);
            v8::platform::PumpMessageLoop(
                platform, st.isolate,
                v8::platform::MessageLoopBehavior::kWaitForWork);
        }
        st.waiting_for_task.store(false);
        if (!st.pending_warnings.empty() && !flush_pending_warnings(st))
            return false;
    }
}

// Let the caller handle a pending stop before V8 runs Promise jobs. Otherwise
// a checkpoint at the API boundary can overwrite a captured Ruby exception
// with the termination exception before we have a chance to report it.
template <typename Run>
v8::MaybeLocal<v8::Value> run_with_checkpoint(State& st, bool nested, Run run)
{
    if (nested) return run();
    auto policy = st.isolate->GetMicrotasksPolicy();
    st.isolate->SetMicrotasksPolicy(v8::MicrotasksPolicy::kExplicit);
    auto result = run();
    st.isolate->SetMicrotasksPolicy(policy);
    if (!st.terminate_requested.load() && !st.isolate->IsExecutionTerminating())
        v8::MicrotasksScope::PerformCheckpoint(st.isolate);
    return result;
}

// Nested calls report termination but leave it pending for the enclosing call.
// Outermost calls consume it as before.
bool suspend_termination(State& st, bool nested, int& cause)
{
    unsigned requests = nested ? st.terminate_requested.load()
                               : st.terminate_requested.exchange(0);
    if (!requests && !st.isolate->IsExecutionTerminating()) return false;
    st.isolate->CancelTerminateExecution();
    cause = st.err_reason ? st.err_reason : TERMINATED_ERROR;
    if (!nested) {
        st.err_reason = NO_ERROR;
        // V8 skips its automatic checkpoint when execution terminates. Re-arm
        // termination so queued JS cannot run unbounded during the reply. V8
        // drops the queue once it observes the interrupt; native jobs without
        // an interrupt check may complete first.
        // Keep this termination out of the caller's exception handler.
        v8::TryCatch cleanup(st.isolate);
        st.isolate->TerminateExecution();
        v8::MicrotasksScope::PerformCheckpoint(st.isolate);
        st.isolate->CancelTerminateExecution();
    }
    return nested;
}

void restore_termination(State& st, bool suspended)
{
    if (suspended)
        st.isolate->TerminateExecution();
}

// V8 forgets about a termination once it ended a microtask checkpoint or a task. If those
// were nested, the enclosing call has to end too.
void rearm_termination(State& st, bool nested)
{
    if (nested && st.terminate_requested.load())
        st.isolate->TerminateExecution();
}

void handle_external_allocation_oom(State& st, bool nested, int& cause,
                                    bool& preserve_termination)
{
    if (cause == MEMORY_ERROR || cause == TERMINATED_ERROR)
        return;
    if (!st.external_allocation_oom.exchange(false, std::memory_order_acq_rel))
        return;
    st.rejected_alloc_gc_epoch.store(0, std::memory_order_relaxed);
    if (nested) {
        trigger_memory_error(st);
        preserve_termination =
            suspend_termination(st, nested, cause) || preserve_termination;
    } else {
        cause = MEMORY_ERROR;
        st.memory_error_raised = true;
    }
}

// V8 calls this during garbage collection when nothing refers to the callback's
// external value anymore, including the function that has it.
void callback_collected(const v8::WeakCallbackInfo<Callback>& info)
{
    Callback *cb = info.GetParameter();
    State& st = *cb->st;
    st.callbacks[cb->index] = st.callbacks.back();
    st.callbacks[cb->index]->index = cb->index;
    st.callbacks.pop_back();
    v8_callback_freed(st.ruby_context, cb->id);
    delete cb; // V8 requires that this resets the handle
}

// Returns nothing if an exception is pending. In any case, ruby gets to know when it can
// let go of its side of the callback.
v8::MaybeLocal<v8::Function> new_callback(State& st, int32_t id)
{
    auto cb = new Callback{&st, id, 0, {}};
    auto ext = v8::External::New(st.isolate, cb, kCallbackExternalTag);
    // Not any earlier, because that can run the GC, and callback_collected().
    cb->index = st.callbacks.size();
    st.callbacks.push_back(cb);
    // Not a weak handle to the function: V8 can call the callback without it.
    cb->handle.Reset(st.isolate, ext);
    cb->handle.SetWeak(cb, callback_collected, v8::WeakCallbackType::kParameter);
    return v8::Function::New(st.context, v8_api_callback, ext);
}

// When a program attaches a new callback under the same name again and again, V8 hardly
// allocates anything, so it wouldn't free the old ones. But each of them can keep a lot
// of memory alive in ruby.
void collect_replaced_callbacks(State& st)
{
    constexpr size_t kMinReplaced = 16;
    constexpr size_t kHeapPerReplaced = 256 << 10;
    if (st.replaced_functions < kMinReplaced) return;
    // A larger heap takes longer to collect, so do it less often.
    v8::HeapStatistics s;
    st.isolate->GetHeapStatistics(&s);
    if (st.replaced_functions < s.used_heap_size() / kHeapPerReplaced) return;
    st.replaced_functions = 0;
    // Usually a single full GC, while LowMemoryNotification() does several.
    st.isolate->MemoryPressureNotification(v8::MemoryPressureLevel::kCritical);
}

// Ends an attach like finish_evaluation() does for a call or eval, but the response is
// just the error.
void finish_attach(State& st, v8::TryCatch *try_catch, bool nested, int cause)
{
    if (!cause && !try_catch->HasCaught() && throw_unhandled_rejection(st))
        cause = RUNTIME_ERROR;
    for (;;) {
        bool preserve_termination = suspend_termination(st, nested, cause);
        if (bubble_up_ruby_exception(st, try_catch)) {
            restore_termination(st, preserve_termination);
            return;
        }
        handle_external_allocation_oom(st, nested, cause, preserve_termination);
        if (!cause && try_catch->HasCaught()) cause = RUNTIME_ERROR;
        auto err = to_error(st, try_catch, cause);
        // Error formatting can run user JS, see finish_evaluation().
        if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) {
            preserve_termination =
                suspend_termination(st, nested, cause) || preserve_termination;
            err = to_error(st, try_catch, cause);
        }
        ReplyChecks checks{};
        checks.memory = cause == NO_ERROR || cause == RUNTIME_ERROR;
        if (!reply(st, err, checks)) {
            if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) continue;
            // The message was too big.
            auto fallback = v8::String::NewFromUtf8Literal(st.isolate, "Iout of memory");
            static_assert(INTERNAL_ERROR == 'I');
            reply_retry(st, fallback, nested);
        }
        restore_termination(st, preserve_termination);
        return;
    }
}

void attach(State& st, const uint8_t *data, size_t size)
{
    bool nested = is_nested(st);
    JavascriptCallScope call_scope(st, /*attach=*/true);
    OutermostEvalMemoryScope memory_scope(st, !nested);
    v8::TryCatch try_catch(st.isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    v8::HandleScope handle_scope(st.isolate);
    int32_t id; // of the callback, followed by the name
    memcpy(&id, data, sizeof(id));
    v8::ValueDeserializer des(st.isolate, data + sizeof(id), size - sizeof(id));
    des.ReadHeader(st.context).Check();
    int cause = INTERNAL_ERROR;
    bool has_callback = false;
    {
        v8::Local<v8::Value> name_v;
        if (!des.ReadValue(st.context).ToLocal(&name_v)) goto fail;
        v8::Local<v8::String> name;
        if (!name_v->ToString(st.context).ToLocal(&name)) goto fail;
        cause = RUNTIME_ERROR;
        // support foo.bar.baz paths
        v8::String::Utf8Value path(st.isolate, name);
        if (!*path) goto fail;
        const char *p = *path;
        const char *pe = p + path.length();
        v8::Local<v8::Object> obj = st.context->Global();
        v8::Local<v8::String> key;
        for (;;) {
            bool last;
            if (!read_path_key(st, p, pe, &key, &last)) goto fail;
            if (last) break;
            v8::Local<v8::Value> val;
            if (!obj->Get(st.context, key).ToLocal(&val)) goto fail;
            if (!val->IsObject() && !val->IsFunction()) {
                val = v8::Object::New(st.isolate);
                if (!obj->Set(st.context, key, val).FromMaybe(false)) goto fail;
            }
            obj = val.As<v8::Object>();
        }
        v8::Local<v8::Value> old;
        if (obj->TryGetWithNoSideEffects(st.context, key).ToLocal(&old) && old->IsFunction())
            st.replaced_functions++;
        v8::Local<v8::Function> function;
        has_callback = true;
        if (!new_callback(st, id).ToLocal(&function)) goto fail;
        if (!obj->Set(st.context, key, function).FromMaybe(false)) goto fail;
    }
    cause = NO_ERROR;
fail:
    if (!has_callback) v8_callback_freed(st.ruby_context, id);
    finish_attach(st, &try_catch, nested, cause);
}

// response is err or empty string
extern "C" void v8_attach(State *pst, const uint8_t *data, size_t size)
{
    State& st = *pst;
    attach(st, data, size);
    // Not while JS runs. There, garbage collection happens on its own, and max_memory
    // can turn it into an error.
    if (!is_nested(st))
        collect_replaced_callbacks(st);
}

// Limits for capture_error_values. Ruby can't decode anything nested deeper.
constexpr int kMaxErrorValueDepth = 96;
constexpr size_t kMaxErrorValueNodes = 100000;
constexpr int kMaxErrorValueSize = 16 << 20;

// Copies a thrown value to plain objects that V8 can serialize without running
// user JS: no getters, no proxy traps and no Error.prepareStackTrace. The copies
// are from the safe context, where user JS can't have tampered with anything.
struct ErrorValueCopier
{
    State& st;
    v8::Local<v8::Context> safe_context;
    v8::Local<v8::Value> stack;           // the thrown error's, can be empty
    v8::Local<v8::Value> error_prototype; // of the user's context
    v8::Local<v8::Map> copies;            // for cycles and shared references
    size_t budget = kMaxErrorValueNodes;

    bool spend(size_t n)
    {
        if (n > budget || st.terminate_requested.load()) return false;
        budget -= n;
        return true;
    }

    // Also true for old-style errors, whose prototype inherits from Error's.
    bool is_error(v8::Local<v8::Object> object)
    {
        if (object->IsNativeError()) return true;
        for (int i = 0; i < kMaxErrorValueDepth; i++) {
            auto prototype = object->GetPrototype(); // null for proxies
            if (prototype == error_prototype) return true;
            if (!prototype->IsObject()) break;
            object = prototype.As<v8::Object>();
        }
        return false;
    }

    // An empty result or false means to give up on the whole value.
    v8::MaybeLocal<v8::Value> copy(v8::Local<v8::Value> v, int depth)
    {
        if (depth > kMaxErrorValueDepth || !spend(1)) return {};
        if (v->IsProxy()) return v8::Undefined(st.isolate);
        if (v->IsSharedArrayBuffer() || v->IsWasmModuleObject()) return {};
        if (v->IsSymbol() || v->IsFunction()) v = sanitize(st, v);
        // V8 flattens a string before it finds out that it's too long.
        auto string = v->IsStringObject() ? v.As<v8::StringObject>()->ValueOf().As<v8::Value>() : v;
        if (string->IsString() && string.As<v8::String>()->Length() > kMaxErrorValueSize) return {};
        // Ruby raises an exception for this one.
        if (v->IsDate() && std::isnan(v.As<v8::Date>()->ValueOf())) return {};
        // V8 doesn't look at the properties of these.
        if (!v->IsObject() || v->IsDate() || v->IsRegExp() ||
            v->IsArrayBuffer() || v->IsArrayBufferView() || v->IsBooleanObject() ||
            v->IsNumberObject() || v->IsStringObject() || v->IsBigIntObject()) return v;
        v8::Local<v8::Value> seen;
        if (!copies->Get(safe_context, v).ToLocal(&seen)) return {};
        if (seen->IsObject()) return seen;
        v8::Local<v8::Object> to;
        if (v->IsMap()) {
            to = v8::Map::New(st.isolate);
        } else if (v->IsArray() || v->IsSet()) {
            to = v8::Array::New(st.isolate); // what Ruby makes of a Set
        } else {
            to = v8::Object::New(st.isolate);
        }
        if (copies->Set(safe_context, v, to).IsEmpty()) return {};
        bool ok;
        if (v->IsMap()) {
            ok = copy_entries(v.As<v8::Map>(), to.As<v8::Map>(), depth + 1);
        } else if (v->IsSet()) {
            auto set = v.As<v8::Set>();
            ok = spend(set->Size()) && copy_properties(set->AsArray(), to, depth + 1);
        } else {
            auto from = v.As<v8::Object>();
            ok = (v->IsArray() || !is_error(from) || copy_error_fields(from, to, depth + 1)) &&
                copy_properties(from, to, depth + 1);
        }
        if (!ok) return {};
        return to;
    }

    bool copy_entries(v8::Local<v8::Map> from, v8::Local<v8::Map> to, int depth)
    {
        if (!spend(2 * from->Size())) return false;
        auto entries = from->AsArray();
        for (uint32_t i = 0, n = entries->Length(); i < n; i += 2) {
            v8::Local<v8::Value> key, value;
            if (!entries->Get(st.context, i).ToLocal(&key)) return false;
            // JS compares object keys by identity. Ruby hashes their contents,
            // potentially visiting exponentially many paths through a shared graph
            // after the execution timeout has ended.
            if (key->IsObject()) return false;
            if (!entries->Get(st.context, i + 1).ToLocal(&value)) return false;
            if (!copy(key, depth).ToLocal(&key)) return false;
            if (!copy(value, depth).ToLocal(&value)) return false;
            if (to->Set(safe_context, key, value).IsEmpty()) return false;
        }
        return true;
    }

    // Most of these aren't enumerable, and name is usually inherited.
    bool copy_error_fields(v8::Local<v8::Object> from, v8::Local<v8::Object> to, int depth)
    {
        auto name = v8::String::NewFromUtf8Literal(st.isolate, "name");
        auto message = v8::String::NewFromUtf8Literal(st.isolate, "message");
        auto stack_key = v8::String::NewFromUtf8Literal(st.isolate, "stack");
        auto cause = v8::String::NewFromUtf8Literal(st.isolate, "cause");
        auto errors = v8::String::NewFromUtf8Literal(st.isolate, "errors");
        if (!copy_property(from, name, to, depth)) return false;
        if (!copy_property(from, message, to, depth)) return false;
        // V8 formats a stack with a getter, so nested errors usually go without.
        if (depth == 1 && !stack.IsEmpty() && stack->IsString() &&
            !to->CreateDataProperty(safe_context, stack_key, stack).FromMaybe(false)) return false;
        for (auto key : {stack_key, cause, errors}) {
            if (from->HasRealNamedProperty(st.context, key).FromMaybe(false) &&
                !copy_property(from, key, to, depth)) return false;
        }
        return true;
    }

    bool copy_properties(v8::Local<v8::Object> from, v8::Local<v8::Object> to, int depth)
    {
        // Enumerating a huge dense array can itself exhaust the V8 heap. Bound
        // its length, not the numeric keys a plain object happens to contain.
        if (from->IsArray() && from.As<v8::Array>()->Length() > budget) return false;
        auto filter = static_cast<v8::PropertyFilter>(v8::ONLY_ENUMERABLE | v8::SKIP_SYMBOLS);
        v8::Local<v8::Array> keys;
        if (!from->GetOwnPropertyNames(st.context, filter,
                                       v8::KeyConversionMode::kConvertToString)
                 .ToLocal(&keys)) return false;
        if (!spend(keys->Length())) return false;
        for (uint32_t i = 0, n = keys->Length(); i < n; i++) {
            v8::Local<v8::Value> key;
            if (!keys->Get(st.context, i).ToLocal(&key)) return false;
            if (!copy_property(from, key.As<v8::Name>(), to, depth)) return false;
        }
        return true;
    }

    // Skips getters and proxies.
    bool copy_property(v8::Local<v8::Object> from, v8::Local<v8::Name> key,
                       v8::Local<v8::Object> to, int depth)
    {
        v8::Local<v8::Value> value;
        if (!from->TryGetWithNoSideEffects(st.context, key).ToLocal(&value) || value->IsProxy()) {
            if (!to->IsArray()) return true;
            value = v8::Undefined(st.isolate); // keeps the elements after it in place
        }
        return copy(value, depth).ToLocal(&value) &&
            to->CreateDataProperty(safe_context, key, value).FromMaybe(false);
    }
};

// Leaves |out| empty if the thrown value can't be copied.
void capture_error_value(State& st, v8::Local<v8::Value> exception,
                         v8::Local<v8::Value> stack, Serialized *out)
{
    if (exception->IsProxy() || st.terminate_requested.load() ||
        st.isolate->IsExecutionTerminating()) return;
    // In this order, or the caller's TryCatch sees a termination too.
    v8::TryCatch try_catch(st.isolate);
    v8::Isolate::SuppressMicrotaskExecutionScope no_microtasks(st.isolate);
    v8::HandleScope handle_scope(st.isolate);
    auto error = v8::Exception::Error(v8::String::Empty(st.isolate)).As<v8::Object>();
    v8::Local<v8::Context> safe_context;
    if (!get_safe_context(st).ToLocal(&safe_context)) return;
    v8::Context::Scope context_scope(safe_context);
    ErrorValueCopier copier{st, safe_context, stack, error->GetPrototype(),
                            v8::Map::New(st.isolate)};
    v8::Local<v8::Value> copy;
    if (copier.copy(exception, 0).ToLocal(&copy))
        *out = Serialized(st, copy, kMaxErrorValueSize);
}

// Ends a call or eval by sending its [result, err] response, or the marker that
// makes Ruby reraise its own exception. |result| only matters if |cause| is
// NO_ERROR, |thrown_by_js| if it's RUNTIME_ERROR.
void finish_evaluation(State& st, v8::TryCatch *try_catch, bool nested,
                       int cause, v8::Local<v8::Value> result,
                       bool thrown_by_js = true)
{
    if (!cause && !try_catch->HasCaught() && throw_unhandled_rejection(st))
        cause = RUNTIME_ERROR;
    for (bool failed = false;;) {
        bool preserve_termination = suspend_termination(st, nested, cause);
        if (bubble_up_ruby_exception(st, try_catch)) {
            restore_termination(st, preserve_termination);
            return;
        }
        handle_external_allocation_oom(st, nested, cause, preserve_termination);
        if (!cause && try_catch->HasCaught()) cause = RUNTIME_ERROR;
        if (cause) result = v8::Undefined(st.isolate);
        v8::Local<v8::Value> exception, stack;
        if (st.capture_error_values && thrown_by_js && cause == RUNTIME_ERROR)
            exception = try_catch->Exception(); // formatting can replace it
        auto err = to_error(st, try_catch, cause, &stack);
        Serialized error_value;
        if (!exception.IsEmpty() && !try_catch->HasTerminated())
            capture_error_value(st, exception, stack, &error_value);
        // Error formatting can run user JS (for example Error.prepareStackTrace)
        // which may call Context#stop. Do not let that termination leak into the
        // reply or the next evaluation.
        if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) {
            preserve_termination =
                suspend_termination(st, nested, cause) || preserve_termination;
            result = v8::Undefined(st.isolate);
            err = to_error(st, try_catch, cause);
            error_value = Serialized();
        }
        ReplyChecks checks;
        checks.memory = cause == NO_ERROR || cause == RUNTIME_ERROR;
        checks.rejections = cause == NO_ERROR;
        if (!reply(st, result, err, checks, &error_value)) {
            if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating())
                continue;
            // Send the exception instead. If that fails too, there is not enough memory.
            if (!failed && try_catch->HasCaught()) {
                failed = true;
                continue;
            }
            reply_too_big(st);
        }
        if (!nested &&
            (st.terminate_requested.load() || st.isolate->IsExecutionTerminating())) {
            // A callback invoked by the serializer (for example a getter) can
            // request termination after the last suspend_termination check. Do not
            // leak that request into the next outermost evaluation.
            st.terminate_requested.store(0);
            st.isolate->CancelTerminateExecution();
            st.err_reason = NO_ERROR;
        }
        restore_termination(st, preserve_termination);
        return;
    }
}

// response is errback [result, err] array
void v8_call_impl(State *pst, const uint8_t *data, size_t size, bool await)
{
    State& st = *pst;
    v8::TryCatch try_catch(st.isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    v8::HandleScope handle_scope(st.isolate);
    v8::ValueDeserializer des(st.isolate, data, size);
    v8::LocalVector<v8::Value> args(st.isolate);
    des.ReadHeader(st.context).Check();
    v8::Local<v8::Value> result;
    int cause = INTERNAL_ERROR;
    bool thrown_by_js = true;
    bool nested = is_nested(st);
    JavascriptCallScope call_scope(st);
    OutermostEvalMemoryScope eval_memory_scope(st, !nested);
    if (await && nested) {
        throw_nested_await_call(st);
        cause = RUNTIME_ERROR;
        thrown_by_js = false;
        goto fail;
    }
    {
        st.external_allocation_rejected.store(false, std::memory_order_relaxed);
        v8::Local<v8::Value> request_v;
        if (!des.ReadValue(st.context).ToLocal(&request_v)) {
            if (st.max_memory > 0 &&
                (st.external_allocation_rejected.exchange(false, std::memory_order_relaxed) ||
                 size > static_cast<size_t>(st.max_memory))) {
                cause = MEMORY_ERROR;
            }
            goto fail;
        }
        v8::Local<v8::Object> request;
        if (!request_v->ToObject(st.context).ToLocal(&request)) goto fail;
        v8::Local<v8::Value> name_v;
        if (!request->Get(st.context, 0).ToLocal(&name_v)) goto fail;
        v8::Local<v8::String> name;
        if (!name_v->ToString(st.context).ToLocal(&name)) goto fail;
        cause = RUNTIME_ERROR;
        // support foo.bar.baz paths
        v8::String::Utf8Value path(st.isolate, name);
        if (!*path) goto fail;
        const char *p = *path;
        const char *pe = p + path.length();
        v8::Local<v8::Object> obj = st.context->Global();
        v8::Local<v8::String> key;
        for (;;) {
            bool last;
            if (!read_path_key(st, p, pe, &key, &last)) goto fail;
            if (last) break;
            v8::Local<v8::Value> val;
            if (!obj->Get(st.context, key).ToLocal(&val)) goto fail;
            if (!val->ToObject(st.context).ToLocal(&obj)) {
                thrown_by_js = false;
                goto fail;
            }
        }
        v8::Local<v8::Value> function_v;
        if (!obj->Get(st.context, key).ToLocal(&function_v)) goto fail;
        if (!function_v->IsFunction()) {
            // XXX it's technically possible for |function_v| to be a callable
            // object but those are effectively extinct; regexp objects used
            // to be callable but not anymore
            auto message = v8::String::NewFromUtf8Literal(st.isolate, "not a function");
            auto exception = v8::Exception::TypeError(message);
            st.isolate->ThrowException(exception);
            thrown_by_js = false;
            goto fail;
        }
        auto function = v8::Function::Cast(*function_v);
        assert(request->IsArray());
        int n = v8::Array::Cast(*request)->Length();
        for (int i = 1; i < n; i++) {
            v8::Local<v8::Value> val;
            if (!request->Get(st.context, i).ToLocal(&val)) goto fail;
            args.push_back(val);
        }
        auto maybe_result_v = run_with_checkpoint(st, nested, [&] {
            return function->Call(st.context, obj, args.size(), args.data());
        });
        v8::Local<v8::Value> result_v;
        if (!maybe_result_v.ToLocal(&result_v)) goto fail;
        if (await && !await_promise(st, &result_v)) goto fail;
        result = sanitize(st, result_v);
    }
    cause = NO_ERROR;
fail:
    finish_evaluation(st, &try_catch, nested, cause, result, thrown_by_js);
}

extern "C" void v8_call(State *pst, const uint8_t *p, size_t n)
{
    v8_call_impl(pst, p, n, false);
}

extern "C" void v8_call_await(State *pst, const uint8_t *p, size_t n)
{
    v8_call_impl(pst, p, n, true);
}

// V8 calls this for each import of a module. There is nothing to load it with.
template <typename T>
v8::MaybeLocal<T> reject_import(v8::Local<v8::Context>,
                                v8::Local<v8::String> specifier,
                                v8::Local<v8::FixedArray>,
                                v8::Local<v8::Module>)
{
    auto isolate = v8::Isolate::GetCurrent();
    std::vector<char> message;
    append_literal(message, "Cannot import '");
    append_utf8(message, v8::String::Utf8Value(isolate, specifier));
    append_literal(message, "'. Bundle it into this module first");
    isolate->ThrowException(v8::Exception::Error(string_from_bytes(isolate, message)));
    return {};
}

// Copies what a finished module exports to a plain object, because V8 can't
// clone a module namespace. False means an exception or termination is pending.
bool module_exports(State& st, v8::Local<v8::Module> module,
                    v8::Local<v8::Value> *result)
{
    // The module can finish after a timeout, Context#stop, etc. but before V8
    // acts on it. From here, V8 can fail at any point, so don't use Check().
    if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) return false;
    auto ns = module->GetModuleNamespace().As<v8::Object>();
    auto exports = v8::Object::New(st.isolate);
    v8::Local<v8::Array> names;
    // An export can be named "0", which would be a number without kConvertToString.
    if (!ns->GetOwnPropertyNames(st.context, v8::SKIP_SYMBOLS,
                                 v8::KeyConversionMode::kConvertToString)
             .ToLocal(&names)) return false;
    for (uint32_t i = 0, n = names->Length(); i < n; i++) {
        v8::Local<v8::Value> name, value;
        if (!names->Get(st.context, i).ToLocal(&name)) return false;
        if (!ns->Get(st.context, name).ToLocal(&value)) return false;
        if (!exports->CreateDataProperty(st.context, name.As<v8::Name>(), sanitize(st, value))
                 .FromMaybe(false)) return false;
    }
    *result = exports;
    return true;
}

// response is errback [result, err] array
void v8_eval_impl(State *pst, const uint8_t *p, size_t n, bool await)
{
    State& st = *pst;
    v8::TryCatch try_catch(st.isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    v8::HandleScope handle_scope(st.isolate);
    v8::ValueDeserializer des(st.isolate, p, n);
    des.ReadHeader(st.context).Check();
    v8::Local<v8::Value> result;
    int cause = INTERNAL_ERROR;
    bool thrown_by_js = true;
    bool nested = is_nested(st);
    JavascriptCallScope call_scope(st);
    OutermostEvalMemoryScope eval_memory_scope(st, !nested);
    if (await && nested) {
        throw_nested_await_call(st);
        cause = RUNTIME_ERROR;
        thrown_by_js = false;
        goto fail;
    }
    {
        v8::Local<v8::Value> request_v;
        if (!des.ReadValue(st.context).ToLocal(&request_v)) goto fail;
        v8::Local<v8::Object> request; // [filename, source, is_module]
        if (!request_v->ToObject(st.context).ToLocal(&request)) goto fail;
        v8::Local<v8::Value> filename;
        if (!request->Get(st.context, 0).ToLocal(&filename)) goto fail;
        v8::Local<v8::Value> source_v;
        if (!request->Get(st.context, 1).ToLocal(&source_v)) goto fail;
        v8::Local<v8::Value> is_module_v; // only true if |await| is too
        if (!request->Get(st.context, 2).ToLocal(&is_module_v)) goto fail;
        bool is_module = is_module_v->IsTrue();
        v8::Local<v8::String> source;
        if (!source_v->ToString(st.context).ToLocal(&source)) goto fail;
        v8::ScriptOrigin origin(filename, 0, 0, false, -1, v8::Local<v8::Value>(),
                                false, false, is_module);
        v8::Local<v8::Script> script;
        v8::Local<v8::Module> module;
        cause = PARSE_ERROR;
        if (is_module) {
            v8::ScriptCompiler::Source module_source(source, origin);
            if (!v8::ScriptCompiler::CompileModule(st.isolate, &module_source)
                     .ToLocal(&module)) goto fail;
            cause = RUNTIME_ERROR;
            if (!module->InstantiateModule(st.context, reject_import<v8::Module>,
                                           reject_import<v8::Object>)
                     .FromMaybe(false)) {
                thrown_by_js = false;
                goto fail;
            }
        } else {
            if (!v8::Script::Compile(st.context, source, &origin).ToLocal(&script)) goto fail;
        }
        v8::Local<v8::Value> result_v;
        cause = RUNTIME_ERROR;
        auto maybe_result_v = run_with_checkpoint(st, nested, [&]() -> v8::MaybeLocal<v8::Value> {
            if (is_module) return module->Evaluate(st.context); // a promise
            return script->Run(st.context);
        });
        if (!maybe_result_v.ToLocal(&result_v)) goto fail;
        if (await && !await_promise(st, &result_v)) goto fail;
        if (is_module) {
            if (!module_exports(st, module, &result)) goto fail;
        } else {
            result = sanitize(st, result_v);
        }
    }
    cause = NO_ERROR;
fail:
    finish_evaluation(st, &try_catch, nested, cause, result, thrown_by_js);
}

extern "C" void v8_eval(State *pst, const uint8_t *p, size_t n)
{
    v8_eval_impl(pst, p, n, false);
}

extern "C" void v8_eval_await(State *pst, const uint8_t *p, size_t n)
{
    v8_eval_impl(pst, p, n, true);
}

extern "C" void v8_heap_stats(State *pst)
{
    State& st = *pst;
    v8::HandleScope handle_scope(st.isolate);
    v8::HeapStatistics s;
    st.isolate->GetHeapStatistics(&s);
    v8::Local<v8::Object> response = v8::Object::New(st.isolate);
#define PROP(name)                                                      \
    do {                                                                \
        auto key = v8::String::NewFromUtf8Literal(st.isolate, #name);   \
        auto val = v8::Number::New(st.isolate, s.name());               \
        response->CreateDataProperty(st.context, key, val).Check();     \
    } while (0)
    PROP(total_heap_size);
    PROP(total_heap_size);
    PROP(total_heap_size_executable);
    PROP(total_physical_size);
    PROP(total_available_size);
    PROP(total_global_handles_size);
    PROP(used_global_handles_size);
    PROP(used_heap_size);
    PROP(heap_size_limit);
    PROP(malloced_memory);
    PROP(external_memory);
    PROP(peak_malloced_memory);
    PROP(number_of_native_contexts);
    PROP(number_of_detached_contexts);
#undef PROP
    reply_retry(st, response, is_nested(st));
}

struct OutputStream : public v8::OutputStream
{
    std::vector<uint8_t> buf;

    void EndOfStream() final {}
    int GetChunkSize() final { return 65536; }

    WriteResult WriteAsciiChunk(char* data, int size)
    {
        const uint8_t *p = reinterpret_cast<uint8_t*>(data);
        buf.insert(buf.end(), p, p+size);
        return WriteResult::kContinue;
    }
};

extern "C" void v8_heap_snapshot(State *pst)
{
    State& st = *pst;
    v8::HandleScope handle_scope(st.isolate);
    auto snapshot = st.isolate->GetHeapProfiler()->TakeHeapSnapshot();
    OutputStream os;
    snapshot->Serialize(&os, v8::HeapSnapshot::kJSON);
    const_cast<v8::HeapSnapshot*>(snapshot)->Delete();
    v8_reply(st.ruby_context, os.buf.data(), os.buf.size()); // not serialized because big
}

// Keep the normal nil/bool reply for job runners. On rejection use the same
// [result, error] reply as eval, including Ruby callback exception handling.
bool reply_unhandled_rejection(State& st, v8::TryCatch *try_catch, bool nested)
{
    if (try_catch->HasCaught() ||
        st.terminate_requested.load() ||
        st.isolate->IsExecutionTerminating() ||
        !throw_unhandled_rejection(st)) return false;
    finish_evaluation(st, try_catch, nested, RUNTIME_ERROR, {});
    return true;
}

void warn_message(State& st, const char *msg, size_t len)
{
    constexpr size_t kMaxWarningLen = 4096;
    if (len > kMaxWarningLen) {
        len = kMaxWarningLen;
        while (len > 0 && (static_cast<uint8_t>(msg[len]) & 0xC0) == 0x80)
            len--;
    }
    if (st.warning_active || call_depth(st) == 0 ||
        st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) {
        return;
    }
    struct WarningScope
    {
        State& st;
        explicit WarningScope(State& st) : st(st) { st.warning_active = true; }
        ~WarningScope() { st.warning_active = false; }
    } warning_scope(st);
    st.waiting_for_task.store(false);
    std::vector<uint8_t> payload;
    payload.reserve(2 + len);
    payload.push_back(static_cast<uint8_t>('w'));
    payload.push_back(static_cast<uint8_t>(WARN_MESSAGE));
    payload.insert(payload.end(),
                   reinterpret_cast<const uint8_t*>(msg),
                   reinterpret_cast<const uint8_t*>(msg) + len);
    v8_reply(st.ruby_context, payload.data(), payload.size());
    const uint8_t *p;
    size_t n;
    for (;;) {
        v8_roundtrip(st.ruby_context, &p, &n);
        if (*p == 'c' || *p == 'e' || *p == TOO_BIG)
            break;
        v8_dispatch(st.ruby_context);
    }
}

bool flush_pending_warnings(State& st)
{
    while (!st.pending_warnings.empty()) {
        std::vector<std::string> warnings;
        warnings.swap(st.pending_warnings);
        for (const auto& msg : warnings) {
            if (st.terminate_requested.load() ||
                st.isolate->IsExecutionTerminating()) {
                st.pending_warnings.clear();
                return false;
            }
            warn_message(st, msg.data(), msg.size());
        }
    }
    return !st.terminate_requested.load() &&
           !st.isolate->IsExecutionTerminating();
}

// V8 runs FinalizationRegistry callbacks in a task that reports exceptions here instead of
// passing them on. Other exceptions only get here with verbose_exceptions.
void message_listener(v8::Local<v8::Message> message, v8::Local<v8::Value> exception)
{
    auto isolate = v8::Isolate::GetCurrent();
    State& st = *static_cast<State*>(isolate->GetData(kStateSlot));
    // A nested call is deeper. There, the ruby callback that made it gets the exception.
    if (st.pump_depth > 0 && call_depth(st) == st.pump_depth && st.pump_exception.IsEmpty()) {
        st.pump_exception.Reset(isolate, exception);
        if (!st.verbose_exceptions) return;
    }
    if (st.verbose_exceptions) {
        // What V8 does if there is no listener.
        if (message.IsEmpty()) {
            printf("<unknown>:0: \n");
            return;
        }
        v8::String::Utf8Value text(isolate, message->Get());
        v8::String::Utf8Value name(isolate, message->GetScriptResourceName());
        printf("%s:%d: %s\n", *name ? *name : "<unknown>", message->GetStartPosition(),
               *text ? *text : "");
        return;
    }
    std::vector<char> buf;
    append_literal(buf, "mini_racer: uncaught exception: ");
    if (!message.IsEmpty()) {
        v8::String::Utf8Value text(isolate, message->Get());
        v8::String::Utf8Value name(isolate, message->GetScriptResourceName());
        append_literal(buf, *name ? *name : "<unknown>");
        auto ctx = st.context.IsEmpty() ? isolate->GetCurrentContext() : st.context;
        int line = 0;
        int col = 0;
        if (!ctx.IsEmpty() &&
            message->GetLineNumber(ctx).To(&line) &&
            message->GetStartColumn(ctx).To(&col)) {
            append_format(buf, ":%d:%d: ", line, col);
        } else {
            append_format(buf, ":%d: ", message->GetStartPosition());
        }
        if (*text)
            append_utf8(buf, text);
    } else {
        append_literal(buf, "<unknown>");
    }
    if (st.defer_warnings) {
        constexpr size_t kMaxPendingWarnings = 64;
        if (st.pending_warnings.size() < kMaxPendingWarnings)
            st.pending_warnings.emplace_back(buf.data(), buf.size());
        return;
    }
    warn_message(st, buf.data(), buf.size());
}

void ensure_message_listener(State& st)
{
    if (!st.has_message_listener)
        st.has_message_listener = st.isolate->AddMessageListener(message_listener);
}

struct PumpScope
{
    State& st;
    int depth;
    v8::Global<v8::Value> exception;

    explicit PumpScope(State& st)
        : st(st), depth(st.pump_depth), exception(std::move(st.pump_exception))
    {
        st.pump_depth = call_depth(st);
        ensure_message_listener(st);
    }

    ~PumpScope()
    {
        st.pump_depth = depth;
        st.pump_exception = std::move(exception);
    }
};

extern "C" void v8_perform_microtask_checkpoint(State *pst)
{
    State& st = *pst;
    bool nested = is_nested(st);
    JavascriptCallScope call_scope(st);
    OutermostEvalMemoryScope eval_memory_scope(st, !nested);
    v8::TryCatch try_catch(st.isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    v8::HandleScope handle_scope(st.isolate);
    PumpScope pump_scope(st);
    v8::MicrotasksScope::PerformCheckpoint(st.isolate);
    if (!st.pump_exception.IsEmpty()) {
        if (!st.terminate_requested.load() && !st.isolate->IsExecutionTerminating())
            st.isolate->ThrowException(st.pump_exception.Get(st.isolate));
        return finish_evaluation(st, &try_catch, nested, RUNTIME_ERROR, {});
    }
    if (!nested &&
        !st.terminate_requested.load() &&
        !st.isolate->IsExecutionTerminating() &&
        confirm_external_memory_exceeded(st, /*require_external_growth=*/false)) {
        trigger_memory_error(st);
    }
    if (!nested &&
        (st.terminate_requested.load() || st.isolate->IsExecutionTerminating() ||
         st.external_allocation_oom.load(std::memory_order_acquire))) {
        return finish_evaluation(st, &try_catch, nested, NO_ERROR, v8::Undefined(st.isolate));
    }
    if (bubble_up_ruby_exception(st, &try_catch)) return;
    if (try_catch.HasCaught() && !try_catch.HasTerminated()) {
        return finish_evaluation(st, &try_catch, nested, RUNTIME_ERROR, {});
    }
    if (reply_unhandled_rejection(st, &try_catch, nested)) return;
    // Leave any termination active so the enclosing v8_call/v8_eval frame
    // surfaces OOM (set by v8_gc_callback) or watchdog termination to Ruby.
    rearm_termination(st, nested);
    reply_retry(st, v8::Undefined(st.isolate), nested);
}

extern "C" void v8_pump_message_loop(State *pst)
{
    State& st = *pst;
    bool nested = is_nested(st);
    JavascriptCallScope call_scope(st);
    OutermostEvalMemoryScope eval_memory_scope(st, !nested);
    v8::TryCatch try_catch(st.isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    v8::HandleScope handle_scope(st.isolate);
    PumpScope pump_scope(st);
    auto finish_pump_exception = [&]() {
        if (st.pump_exception.IsEmpty()) return false;
        if (!st.terminate_requested.load() && !st.isolate->IsExecutionTerminating())
            st.isolate->ThrowException(st.pump_exception.Get(st.isolate));
        finish_evaluation(st, &try_catch, nested, RUNTIME_ERROR, {});
        return true;
    };
    bool ran_task = v8::platform::PumpMessageLoop(platform, st.isolate);
    if (finish_pump_exception()) return;
    if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) goto fail;
    if (try_catch.HasCaught()) goto fail;
    if (ran_task) {
        v8::MicrotasksScope::PerformCheckpoint(st.isolate);
        if (finish_pump_exception()) return;
        if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) goto fail;
        if (try_catch.HasCaught()) goto fail;
    }
    if (platform->IdleTasksEnabled(st.isolate)) {
        double idle_time_in_seconds = 1.0 / 50;
        v8::platform::RunIdleTasks(platform, st.isolate, idle_time_in_seconds);
        if (finish_pump_exception()) return;
        if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) goto fail;
        if (try_catch.HasCaught()) goto fail;
    }
    if (!nested && confirm_external_memory_exceeded(st, /*require_external_growth=*/false)) {
        trigger_memory_error(st);
        goto fail;
    }
fail:
    if (!nested &&
        (st.terminate_requested.load() || st.isolate->IsExecutionTerminating() ||
         st.external_allocation_oom.load(std::memory_order_acquire))) {
        return finish_evaluation(st, &try_catch, nested, NO_ERROR,
                                 v8::Boolean::New(st.isolate, ran_task));
    }
    if (bubble_up_ruby_exception(st, &try_catch)) return;
    if (try_catch.HasCaught() && !try_catch.HasTerminated()) {
        return finish_evaluation(st, &try_catch, nested, RUNTIME_ERROR, {});
    }
    if (reply_unhandled_rejection(st, &try_catch, nested)) return;
    // A nested pump must leave termination active for the enclosing call/eval.
    rearm_termination(st, nested);
    auto result = v8::Boolean::New(st.isolate, ran_task);
    reply_retry(st, result, nested);
}

static uint32_t snapshot_adler32(const uint8_t *data, size_t n)
{
    uint32_t s1 = 0, s2 = 0;
    for (size_t i = 0; i < n; i++) {
        s1 = (s1 + data[i]) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    return (s2 << 16) | s1;
}

// The header/section offsets below mirror V8's SnapshotImpl. Keep them
// in sync with the pinned V8 revision; this validation is intentionally limited
// to preventing V8's fatal deserializer checks, not to sandboxing untrusted
// snapshots.
extern "C" int v8_snapshot_validate(const uint8_t *data, size_t n,
                                     char *err, size_t errlen)
{
#define SNAPSHOT_INVALID(msg)                                           \
    do {                                                                \
        if (err && errlen)                                              \
            snprintf(err, errlen, "%s", msg);                           \
        return -1;                                                      \
    } while (0)

    if (n == 0)
        return 0; // Snapshot.load("") means "use V8's built-in snapshot".
    if (n > static_cast<size_t>(std::numeric_limits<int>::max()))
        SNAPSHOT_INVALID("snapshot is too large");
    if (n < 88)
        SNAPSHOT_INVALID("snapshot is too short");

    v8::StartupData blob{reinterpret_cast<const char*>(data),
                         static_cast<int>(n)};
    if (!blob.IsValid())
        SNAPSHOT_INVALID("snapshot version mismatch");

    uint32_t num_contexts = read_le32(data);
    uint32_t rehashability = read_le32(data + 4);
    if (rehashability > 1)
        SNAPSHOT_INVALID("snapshot header is invalid");
    if (num_contexts == 0)
        SNAPSHOT_INVALID("snapshot has no contexts");
    if (num_contexts > (n - 88) / 4)
        SNAPSHOT_INVALID("snapshot context table is invalid");

    const size_t pointer_size = sizeof(void*);
    size_t header_size = 88 + static_cast<size_t>(num_contexts) * 4;
    size_t read_only_offset =
        (header_size + pointer_size - 1) & ~(pointer_size - 1);
    if (read_only_offset >= n)
        SNAPSHOT_INVALID("snapshot context table is invalid");

    uint32_t startup_offset = read_le32(data + 80);
    uint32_t shared_heap_offset = read_le32(data + 84);
    if (startup_offset <= read_only_offset || startup_offset >= n)
        SNAPSHOT_INVALID("snapshot read-only section is invalid");
    if (shared_heap_offset <= startup_offset || shared_heap_offset >= n)
        SNAPSHOT_INVALID("snapshot startup section is invalid");

    size_t previous_offset = shared_heap_offset;
    for (uint32_t i = 0; i < num_contexts; i++) {
        uint32_t offset = read_le32(data + 88 + static_cast<size_t>(i) * 4);
        if (offset <= previous_offset || offset >= n) {
            SNAPSHOT_INVALID(i == 0 && offset <= previous_offset
                                 ? "snapshot shared-heap section is invalid"
                                 : "snapshot context section is invalid");
        }
        previous_offset = offset;
    }

    // The engine recipe pins v8_use_zlib. V8 uses adler32(0, ...), not
    // zlib's default initial state, for the blob and its read-only section.
    if (snapshot_adler32(data + 12, n - 12) != read_le32(data + 8) ||
        snapshot_adler32(data + read_only_offset, startup_offset - read_only_offset) !=
            read_le32(data + 12))
        SNAPSHOT_INVALID("snapshot checksum mismatch");

    return 0;
#undef SNAPSHOT_INVALID
}

// Stops Snapshot.new from making a snapshot that aborts the process, either right
// away or when a context is created from it. Runs before the snapshot script and
// returns a function to call after it. That function returns a string if the script
// did something unsupported, or else a function for new_context() to call.
//
// Keep all guard state in a JavaScript closure. Do not install a native callback
// or External global, because a retained property descriptor would otherwise make
// CreateBlob() fail with "Unknown external reference".
static const char snapshot_guard_source[] = R"js(
;(function() {
    // Look these up now, before the snapshot script can replace them. Code that
    // runs after the script must not call or look up anything else, and must not
    // read inherited properties: the script may have changed Object.prototype.
    const global = globalThis
    const {
        defineProperty, getOwnPropertyDescriptor, hasOwn, isExtensible, setPrototypeOf
    } = Object
    const { deleteProperty } = Reflect
    const unsupported = " is not supported in Snapshot.new scripts"

    // CreateBlob() aborts if the script created Intl objects, so swap
    // globalThis.Intl for an accessor that records any use.
    const original = Intl
    let used = false
    const accessor = {
        configurable: true,
        enumerable: false,
        get() {
            used = true
            return original
        },
        set() {
            used = true
        }
    }
    defineProperty(global, "Intl", accessor)

    // V8 adds these properties, and some globals, to each context it creates from
    // a snapshot. It aborts if one already exists or its object isn't extensible.
    // So take out the ones the script defined, and let new contexts restore them.
    const added = [
        [Error, "Error", "stackTraceLimit"],
        [Iterator, "Iterator", "concat"],
        [Iterator, "Iterator", "zip"],
        [Iterator, "Iterator", "zipKeyed"],
        [Iterator.prototype, "Iterator.prototype", "join"],
        [Iterator.prototype, "Iterator.prototype", "includes"]
    ].map(([object, name, key]) => ({ object, name, key, descriptor: undefined }))
    const restore = function() {
        // Keep this alive until now, even if there is nothing to restore. The script
        // can have a FinalizationRegistry waiting for its functions to go away.
        void accessor
        for (let i = 0; i < added.length; i++) {
            const { object, key, descriptor } = added[i]
            if (descriptor) defineProperty(object, key, descriptor)
        }
    }

    return function() {
        if (used) return "Intl" + unsupported
        if (!isExtensible(global)) return "Making globalThis non-extensible" + unsupported
        for (let i = 0; i < added.length; i++) {
            const entry = added[i]
            const { object, name, key } = entry
            if (!isExtensible(object)) return "Making " + name + " non-extensible" + unsupported
            const descriptor = getOwnPropertyDescriptor(object, key)
            if (!descriptor) continue
            if (!deleteProperty(object, key)) {
                return "Making " + name + "." + key + " non-configurable" + unsupported
            }
            entry.descriptor = setPrototypeOf(descriptor, null)
        }
        // Only replace our accessor. If the script deliberately replaced
        // or deleted Intl, leave that change in the snapshot.
        const current = getOwnPropertyDescriptor(global, "Intl")
        if (current && hasOwn(current, "get") &&
            current.get === accessor.get && current.set === accessor.set) {
            if (!current.configurable) return "Making globalThis.Intl non-configurable" + unsupported
            defineProperty(global, "Intl", {
                __proto__: null,
                configurable: true,
                enumerable: false,
                value: original,
                writable: true
            })
        }
        return restore
    }
})()
)js";

// returns the function to call after the snapshot script
v8::MaybeLocal<v8::Function> install_snapshot_guard(v8::Isolate *isolate,
                                                    v8::Local<v8::Context> context)
{
    auto source = v8::String::NewFromUtf8Literal(isolate, snapshot_guard_source);
    v8::Local<v8::Script> script;
    v8::Local<v8::Value> finish;
    if (!v8::Script::Compile(context, source).ToLocal(&script) ||
        !script->Run(context).ToLocal(&finish) ||
        !finish->IsFunction()) {
        return {};
    }
    return finish.As<v8::Function>();
}

struct SnapshotNearHeapLimitState
{
    v8::Isolate *isolate = nullptr;
    bool oom = false;
    int bumps = 0;
};

size_t snapshot_near_heap_limit_callback(void *data,
                                         size_t current_heap_limit,
                                         size_t initial_heap_limit)
{
    auto *s = static_cast<SnapshotNearHeapLimitState*>(data);
    s->oom = true;
    s->isolate->TerminateExecution();
    constexpr int kMaxBumps = 4;
    if (s->bumps >= kMaxBumps)
        return current_heap_limit;
    s->bumps++;
    size_t bump = initial_heap_limit / 4;
    if (bump < (32ULL << 20)) bump = 32ULL << 20;
    if (bump > (256ULL << 20)) bump = 256ULL << 20;
    if (current_heap_limit > std::numeric_limits<size_t>::max() - bump)
        return std::numeric_limits<size_t>::max();
    return current_heap_limit + bump;
}

struct SnapshotIsolateScope
{
    State& st;
    v8::Isolate *isolate;

    SnapshotIsolateScope(State& st, v8::Isolate *isolate) : st(st), isolate(isolate)
    {
        std::lock_guard<std::mutex> lock(st.snapshot_isolate_mtx);
        st.snapshot_isolate = isolate;
        if (st.terminate_requested.load())
            isolate->TerminateExecution();
    }

    ~SnapshotIsolateScope()
    {
        std::lock_guard<std::mutex> lock(st.snapshot_isolate_mtx);
        st.snapshot_isolate = nullptr;
    }
};

// Returns NO_ERROR, or the cause if the script fails. |errbuf| then holds the
// cause byte and "message\nfile:line:column".
int run_snapshot_script(State& st, v8::Isolate *isolate, v8::Local<v8::Context> context,
                        v8::TryCatch *try_catch, v8::Local<v8::String> filename,
                        const v8::String::Utf8Value& code,
                        std::vector<char> *errbuf,
                        const SnapshotNearHeapLimitState *oom_state)
{
    int cause = INTERNAL_ERROR;
    // Don't keep the script's result alive, see run_finalizers().
    v8::HandleScope handle_scope(isolate);
    auto type = v8::NewStringType::kNormal;
    v8::Local<v8::String> source;
    if (v8::String::NewFromUtf8(isolate, *code, type, code.length()).ToLocal(&source)) {
        cause = PARSE_ERROR;
        v8::ScriptOrigin origin(filename);
        v8::Local<v8::Script> script;
        if (v8::Script::Compile(context, source, &origin).ToLocal(&script)) {
            cause = RUNTIME_ERROR;
            if (oom_state->oom) return MEMORY_ERROR;
            if (st.terminate_requested.load() || isolate->IsExecutionTerminating() ||
                try_catch->HasTerminated()) {
                return TERMINATED_ERROR;
            }
            if (!script->Run(context).IsEmpty()) return NO_ERROR;
        }
    }
    if (oom_state->oom) return MEMORY_ERROR;
    if (st.terminate_requested.load() || isolate->IsExecutionTerminating() ||
        try_catch->HasTerminated()) {
        return TERMINATED_ERROR;
    }
    auto message = try_catch->Message();
    if (!message.IsEmpty()) {
        v8::String::Utf8Value s(isolate, message->Get());
        v8::String::Utf8Value name(isolate, message->GetScriptResourceName());
        if (*s && *name) {
            set_error_message(*errbuf, cause, s);
            append_literal(*errbuf, "\n");
            append_utf8(*errbuf, name);
            auto line = message->GetLineNumber(context).FromMaybe(0);
            auto column = message->GetStartColumn(context).FromMaybe(0);
            append_format(*errbuf, ":%d:%d", line, column);
            return cause;
        }
    }
    set_error_message(*errbuf, cause, "unexpected failure");
    return cause;
}

// V8 aborts if a FinalizationRegistry still has callbacks to run when it makes
// the snapshot. So run them now, until there are no more. Returns false if that
// doesn't end because the callbacks keep registering objects that are garbage.
bool run_finalizers(State& st, v8::Isolate *isolate, bool *terminated)
{
    int tasks = 0;
    for (int i = 0; i < 10; i++) {
        if (st.terminate_requested.load() || isolate->IsExecutionTerminating()) {
            *terminated = true;
            return false;
        }
        isolate->LowMemoryNotification();
        if (!v8::platform::PumpMessageLoop(platform, isolate)) {
            if (st.terminate_requested.load() || isolate->IsExecutionTerminating()) {
                *terminated = true;
                return false;
            }
            return true;
        }
        // Callbacks can also trigger a gc, which queues the next callback.
        while (v8::platform::PumpMessageLoop(platform, isolate)) {
            if (st.terminate_requested.load() || isolate->IsExecutionTerminating()) {
                *terminated = true;
                return false;
            }
            if (++tasks == 1000) return false;
        }
        if (st.terminate_requested.load() || isolate->IsExecutionTerminating()) {
            *terminated = true;
            return false;
        }
    }
    return false;
}

int snapshot(State& st, bool is_warmup,
             const v8::String::Utf8Value& code,
             v8::StartupData blob, v8::StartupData *result,
             std::vector<char> *errbuf)
{
    auto fail = [errbuf](int cause, const char *message) {
        set_error_message(*errbuf, cause, message);
        return cause;
    };
    // V8 aborts if the size or maxByteLength of a buffer in the snapshot doesn't
    // fit in 32 bits.
    CappedArrayBufferAllocator allocator(std::numeric_limits<uint32_t>::max());
    v8::Isolate::CreateParams params;
    params.array_buffer_allocator = &allocator;
    // An empty loaded snapshot means "start from V8's built-in snapshot", just
    // like Context.new. Passing a non-null StartupData with raw_size == 0 to
    // SnapshotCreator trips CHECK(!artifacts) during warmup.
    if (is_warmup && blob.data && blob.raw_size > 0) {
        params.snapshot_blob = &blob;
    }
    SnapshotNearHeapLimitState oom_state;
    // Outlives the creator, which exits the isolate but does not own it.
    std::unique_ptr<v8::Isolate, decltype(&dispose_isolate)> isolate_owner(
        v8::Isolate::Allocate(), dispose_isolate);
    v8::Isolate *isolate = isolate_owner.get();
    oom_state.isolate = isolate;
    v8::SnapshotCreator snapshot_creator(isolate, params);
    isolate->AddNearHeapLimitCallback(snapshot_near_heap_limit_callback, &oom_state);
    SnapshotIsolateScope snapshot_scope(st, isolate);
    v8::TryCatch try_catch(isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    auto terminated_cause = [&]() -> int {
        if (oom_state.oom) {
            isolate->CancelTerminateExecution();
            return MEMORY_ERROR;
        }
        if (st.terminate_requested.load() || isolate->IsExecutionTerminating() ||
            try_catch.HasTerminated()) {
            isolate->CancelTerminateExecution();
            return TERMINATED_ERROR;
        }
        return NO_ERROR;
    };
    if (int tc = terminated_cause()) return tc;
    auto mode = is_warmup
        ? v8::SnapshotCreator::FunctionCodeHandling::kKeep
        : v8::SnapshotCreator::FunctionCodeHandling::kClear;
    {
        v8::HandleScope handle_scope(isolate);
        auto context = new_safe_context(isolate, blob);
        if (context.IsEmpty()) {
            if (int tc = terminated_cause()) return tc;
            return fail(INTERNAL_ERROR, "failed to create safe context");
        }
        if (int tc = terminated_cause()) return tc;
        size_t index = snapshot_creator.AddContext(context);
        assert(index == kSafeContextIndex);
        (void)index;
    }
    {
        // Keep script-created values out of the scope that is alive when
        // CreateBlob() runs. V8's own warmup implementation uses separate
        // scopes; sharing one scope leaves Intl foreign handles visible to the
        // snapshot handle checker and aborts with
        // CheckGlobalAndEternalHandles failed.
        v8::HandleScope handle_scope(isolate);
        auto filename = is_warmup
            ? v8::String::NewFromUtf8Literal(isolate, "<warmup>")
            : v8::String::NewFromUtf8Literal(isolate, "<snapshot>");
        auto context = new_context(isolate);
        if (context.IsEmpty()) {
            if (int tc = terminated_cause()) return tc;
            return fail(INTERNAL_ERROR, "failed to create context");
        }
        if (int tc = terminated_cause()) return tc;
        v8::Context::Scope context_scope(context);
        // Warmup doesn't need the guard because its context isn't kept.
        v8::Local<v8::Function> finish_guard;
        if (!is_warmup &&
            !install_snapshot_guard(isolate, context).ToLocal(&finish_guard)) {
            if (int tc = terminated_cause()) return tc;
            return fail(INTERNAL_ERROR, "failed to initialize snapshot guard");
        }
        if (int tc = terminated_cause()) return tc;
        int cause = run_snapshot_script(st, isolate, context, &try_catch, filename,
                                        code, errbuf, &oom_state);
        if (cause) {
            isolate->CancelTerminateExecution();
            return cause;
        }
        if (!is_warmup) {
            // Before finish_guard, which has to see what the callbacks did.
            bool terminated = false;
            if (!run_finalizers(st, isolate, &terminated)) {
                if (int tc = terminated_cause()) return tc;
                if (terminated) {
                    isolate->CancelTerminateExecution();
                    return TERMINATED_ERROR;
                }
                return fail(RUNTIME_ERROR, "Registering garbage from every FinalizationRegistry "
                                           "callback is not supported in Snapshot.new scripts");
            }
            if (int tc = terminated_cause()) return tc;
            auto recv = v8::Undefined(isolate);
            v8::Local<v8::Value> outcome;
            if (!finish_guard->Call(context, recv, 0, nullptr).ToLocal(&outcome)) {
                if (int tc = terminated_cause()) return tc;
                return fail(INTERNAL_ERROR, "failed to finish snapshot guard");
            }
            if (int tc = terminated_cause()) return tc;
            if (outcome->IsString())
                return fail(RUNTIME_ERROR, *v8::String::Utf8Value(isolate, outcome));
            context->SetEmbedderDataV2(kSnapshotRestoreSlot, outcome);
            snapshot_creator.SetDefaultContext(context);
        }
    }
    if (is_warmup) {
        if (int tc = terminated_cause()) return tc;
        v8::HandleScope handle_scope(isolate);
        isolate->ContextDisposedNotification(v8::ContextDependants::kNoDependants);
        // Not new_context(): what the guard took out must stay out of the snapshot.
        auto context = v8::Context::New(isolate);
        if (context.IsEmpty()) {
            if (int tc = terminated_cause()) return tc;
            return fail(INTERNAL_ERROR, "failed to create context");
        }
        snapshot_creator.SetDefaultContext(context);
    }
    if (int tc = terminated_cause()) return tc;
    *result = snapshot_creator.CreateBlob(mode);
    if (int tc = terminated_cause()) {
        delete[] result->data;
        result->data = nullptr;
        result->raw_size = 0;
        return tc;
    }
    return NO_ERROR;
}

// Ends v8_snapshot and v8_warmup by sending their [result, err] response, where
// |result| is the contents of |blob|. Frees |blob|.
void finish_snapshot(State& st, v8::TryCatch *try_catch, int cause,
                     v8::StartupData blob, const std::vector<char>& errbuf)
{
    v8::Local<v8::Value> result;
    if (!cause) {
        auto data = reinterpret_cast<const uint8_t*>(blob.data);
        auto type = v8::NewStringType::kNormal;
        if (!data || !v8::String::NewFromOneByte(st.isolate, data, type,
                                                 blob.raw_size).ToLocal(&result)) {
            cause = INTERNAL_ERROR;
        }
    }
    delete[] blob.data;
    for (bool failed = false;;) {
        if (st.terminate_requested.exchange(0) ||
            st.isolate->IsExecutionTerminating()) {
            st.isolate->CancelTerminateExecution();
            cause = st.err_reason ? st.err_reason : TERMINATED_ERROR;
            st.err_reason = NO_ERROR;
        }
        if (!cause && try_catch->HasCaught()) cause = RUNTIME_ERROR;
        if (cause) result = v8::Undefined(st.isolate);
        v8::Local<v8::Value> err;
        if (!errbuf.empty() && cause != TERMINATED_ERROR && cause != MEMORY_ERROR) {
            err = string_from_bytes(st.isolate, errbuf);
        } else {
            err = to_error(st, try_catch, cause);
        }
        if (reply(st, result, err)) return;
        if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating())
            continue;
        // As in finish_evaluation()
        if (failed || !try_catch->HasCaught()) return reply_too_big(st);
        failed = true;
    }
}

// response is errback [result, err] array
// note: currently needs --stress_snapshot in V8 debug builds
// to work around a buggy check in the snapshot deserializer
extern "C" void v8_snapshot(State *pst, const uint8_t *p, size_t n)
{
    State& st = *pst;
    v8::TryCatch try_catch(st.isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    v8::HandleScope handle_scope(st.isolate);
    v8::ValueDeserializer des(st.isolate, p, n);
    des.ReadHeader(st.context).Check();
    v8::StartupData blob{nullptr, 0};
    int cause = INTERNAL_ERROR;
    std::vector<char> errbuf;
    {
        v8::Local<v8::Value> code_v;
        if (!des.ReadValue(st.context).ToLocal(&code_v)) goto fail;
        v8::String::Utf8Value code(st.isolate, code_v);
        if (!*code) goto fail;
        if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) goto fail;
        v8::StartupData init{nullptr, 0};
        cause = snapshot(st, /*is_warmup*/false, code, init, &blob, &errbuf);
    }
fail:
    finish_snapshot(st, &try_catch, cause, blob, errbuf);
}

extern "C" void v8_warmup(State *pst, const uint8_t *p, size_t n)
{
    State& st = *pst;
    v8::TryCatch try_catch(st.isolate);
    try_catch.SetVerbose(st.verbose_exceptions);
    v8::HandleScope handle_scope(st.isolate);
    std::vector<uint8_t> storage;
    v8::ValueDeserializer des(st.isolate, p, n);
    des.ReadHeader(st.context).Check();
    v8::StartupData blob{nullptr, 0};
    int cause = INTERNAL_ERROR;
    std::vector<char> errbuf;
    {
        v8::Local<v8::Value> request_v;
        if (!des.ReadValue(st.context).ToLocal(&request_v)) goto fail;
        v8::Local<v8::Object> request; // [snapshot, warmup_code]
        if (!request_v->ToObject(st.context).ToLocal(&request)) goto fail;
        v8::Local<v8::Value> blob_data_v;
        if (!request->Get(st.context, 0).ToLocal(&blob_data_v)) goto fail;
        v8::Local<v8::String> blob_data;
        if (!blob_data_v->ToString(st.context).ToLocal(&blob_data)) goto fail;
        if (!blob_data->ContainsOnlyOneByte()) goto fail;
        if (const uint32_t len = static_cast<uint32_t>(blob_data->Length())) {
            storage.resize(len);
            blob_data->WriteOneByte(st.isolate, 0, len, storage.data(),
                                    v8::String::WriteFlags::kNone);
        }
        v8::Local<v8::Value> code_v;
        if (!request->Get(st.context, 1).ToLocal(&code_v)) goto fail;
        v8::String::Utf8Value code(st.isolate, code_v);
        if (!*code) goto fail;
        if (st.terminate_requested.load() || st.isolate->IsExecutionTerminating()) goto fail;
        auto data = reinterpret_cast<const char*>(storage.data());
        auto size = static_cast<int>(storage.size());
        v8::StartupData init{data, size};
        cause = snapshot(st, /*is_warmup*/true, code, init, &blob, &errbuf);
    }
fail:
    finish_snapshot(st, &try_catch, cause, blob, errbuf);
}

extern "C" void v8_low_memory_notification(State *pst)
{
    pst->isolate->LowMemoryNotification();
}

struct WakeupTask : public v8::Task
{
    void Run() final {}
};

// called from ruby or watchdog thread
void request_termination(State *pst, unsigned request)
{
    pst->terminate_requested.fetch_or(request);
    pst->isolate->TerminateExecution();
    {
        std::lock_guard<std::mutex> lock(pst->snapshot_isolate_mtx);
        if (pst->snapshot_isolate)
            pst->snapshot_isolate->TerminateExecution();
    }
    // Wake await_promise if it may be blocked. A racing early return can leave
    // one harmless no-op task queued.
    if (pst->waiting_for_task.exchange(false)) {
        platform->GetForegroundTaskRunner(pst->isolate)
            ->PostTask(std::make_unique<WakeupTask>());
    }
}

extern "C" void v8_terminate_execution(State *pst)
{
    request_termination(pst, NON_WATCHDOG_TERMINATION);
}

extern "C" void v8_terminate_interrupt(State *pst)
{
    request_termination(pst, INTERRUPT_TERMINATION);
}

extern "C" void v8_terminate_watchdog(State *pst)
{
    request_termination(pst, WATCHDOG_TERMINATION);
}

extern "C" void v8_cancel_watchdog_termination(State *pst)
{
    pst->terminate_requested.fetch_and(~WATCHDOG_TERMINATION);
    // Even if that wasn't set anymore. request_termination can call V8 after the
    // call that timed out handled the request, and end the next one instead.
    pst->isolate->CancelTerminateExecution();
    if (pst->terminate_requested.load())
        pst->isolate->TerminateExecution();
}

// called from ruby thread
extern "C" void v8_cancel_interrupt_termination(State *pst)
{
    State& st = *pst;
    if (is_nested(st)) {
        // The enclosing call still has to end if it timed out or was stopped.
        st.terminate_requested.fetch_and(~INTERRUPT_TERMINATION);
    } else {
        st.terminate_requested.store(0);
        st.err_reason = NO_ERROR;
    }
    // TerminateExecution can race with V8 completing and queue a termination
    // for the next entry without IsExecutionTerminating() becoming true.
    st.isolate->CancelTerminateExecution();
    if (st.terminate_requested.load())
        st.isolate->TerminateExecution();
}

extern "C" void v8_single_threaded_enter(State *pst, Context *c, void (*f)(Context *c))
{
    State& st = *pst;
    allow_reading_jit_code();
    v8::Locker locker(st.isolate);
    v8::Isolate::Scope isolate_scope(st.isolate);
    v8::HandleScope handle_scope(st.isolate);
    // Locker discards the interrupts that are pending for this thread. That can
    // be a termination that was requested before this thread got here.
    if (st.terminate_requested.load())
        st.isolate->TerminateExecution();
    {
        st.context = v8::Local<v8::Context>::New(st.isolate, st.persistent_context);
        v8::Context::Scope context_scope(st.context);
        f(c);
        st.context = v8::Local<v8::Context>();
    }
}

extern "C" void v8_single_threaded_dispose(struct State *pst)
{
    allow_reading_jit_code();
    delete pst; // see State::~State() below
}

} // namespace anonymous

State::~State()
{
    // Disable quota gating before teardown so V8 disposal is unrestricted.
    allocator_enforcing.store(false, std::memory_order_release);
    {
        v8::Locker locker(isolate);
        v8::Isolate::Scope isolate_scope(isolate);
        safe_context_function.Reset();
        safe_context.Reset();
        persistent_context.Reset();
        ruby_exception.Reset();
        pump_exception.Reset();
        rejected_promises.clear();
        for (Callback *cb : callbacks)
            delete cb;
    }
    dispose_isolate(isolate);
}
