#include "ilios.h"

#define FUTURE_WAIT_INTERVAL_US (50 * 1000)

// A signal handler can fork while a thread is waiting.
static void nogvl_check_fork(unsigned int fork_count)
{
    if (fork_count != ilios_fork_count) {
        rb_raise(eExecutionError, "Unable to wait for a request of the parent process");
    }
}

struct future_wait_arg {
    CassFuture *future;
    rb_atomic_t interrupted;
};

static void *nogvl_future_wait_cb(void *ptr)
{
    struct future_wait_arg *arg = (struct future_wait_arg *)ptr;

    // The driver cannot cancel a wait, so check for an interrupt regularly.
    // The wait still ends as soon as the future is ready.
    while (!RUBY_ATOMIC_LOAD(arg->interrupted) &&
           !cass_future_wait_timed(arg->future, FUTURE_WAIT_INTERVAL_US)) {
    }
    return NULL;
}

static void nogvl_future_wait_ubf(void *ptr)
{
    struct future_wait_arg *arg = (struct future_wait_arg *)ptr;

    RUBY_ATOMIC_SET(arg->interrupted, 1);
}

void nogvl_future_wait(CassFuture *future)
{
    unsigned int fork_count = ilios_fork_count;

    // An interrupt does not always raise, for example when a signal handler runs.
    for (;;) {
        struct future_wait_arg arg = { future, 0 };

        // Check even if the future is ready. The caller would use the response
        // otherwise, and the pending interrupt would raise after that. Also,
        // rb_thread_call_without_gvl ignores interrupts deferred by :on_blocking.
        rb_thread_check_ints();
        nogvl_check_fork(fork_count);
        if (cass_future_ready(future)) {
            return;
        }
        rb_thread_call_without_gvl(nogvl_future_wait_cb, &arg, nogvl_future_wait_ubf, &arg);
    }
}

static VALUE nogvl_future_wait_body(VALUE future)
{
    nogvl_future_wait((CassFuture *)future);
    return Qnil;
}

// For a future that no Ruby object owns yet. The wait raises when the thread is
// interrupted (Timeout, Thread#kill, ...). If this returns non-zero, clean up
// and pass the value to rb_jump_tag.
int nogvl_future_wait_protect(CassFuture *future)
{
    int state = 0;

    rb_protect(nogvl_future_wait_body, (VALUE)future, &state);
    return state;
}

void nogvl_event_init(nogvl_event *event)
{
    uv_mutex_init(&event->mutex);
    uv_cond_init(&event->cond);
    event->fork_count = ilios_fork_count;
    event->is_set = 0;
}

// Threads of the parent process can still be registered as waiters in a forked
// process. uv_cond_destroy would wait for them forever, so start with new ones.
static void nogvl_event_renew_after_fork(nogvl_event *event)
{
    if (event->fork_count != ilios_fork_count) {
        uv_mutex_init(&event->mutex);
        uv_cond_init(&event->cond);
        event->fork_count = ilios_fork_count;
    }
}

void nogvl_event_destroy(nogvl_event *event)
{
    nogvl_event_renew_after_fork(event);
    uv_cond_destroy(&event->cond);
    uv_mutex_destroy(&event->mutex);
}

void nogvl_event_set(nogvl_event *event)
{
    nogvl_event_renew_after_fork(event);
    uv_mutex_lock(&event->mutex);
    RUBY_ATOMIC_SET(event->is_set, 1);
    uv_cond_broadcast(&event->cond);
    uv_mutex_unlock(&event->mutex);
}

void nogvl_event_reset(nogvl_event *event)
{
    RUBY_ATOMIC_SET(event->is_set, 0);
}

struct event_wait_arg {
    nogvl_event *event;
    bool interrupted;
};

static void *nogvl_event_wait_cb(void *ptr)
{
    struct event_wait_arg *arg = (struct event_wait_arg *)ptr;

    uv_mutex_lock(&arg->event->mutex);
    while (!RUBY_ATOMIC_LOAD(arg->event->is_set) && !arg->interrupted) {
        uv_cond_wait(&arg->event->cond, &arg->event->mutex);
    }
    uv_mutex_unlock(&arg->event->mutex);
    return NULL;
}

static void nogvl_event_wait_ubf(void *ptr)
{
    struct event_wait_arg *arg = (struct event_wait_arg *)ptr;

    uv_mutex_lock(&arg->event->mutex);
    arg->interrupted = true;
    uv_cond_broadcast(&arg->event->cond);
    uv_mutex_unlock(&arg->event->mutex);
}

void nogvl_event_wait(nogvl_event *event)
{
    unsigned int fork_count = ilios_fork_count;

    nogvl_event_renew_after_fork(event);
    while (!RUBY_ATOMIC_LOAD(event->is_set)) {
        struct event_wait_arg arg = { event, false };

        rb_thread_check_ints();
        nogvl_check_fork(fork_count);
        rb_thread_call_without_gvl(nogvl_event_wait_cb, &arg, nogvl_event_wait_ubf, &arg);
    }
}
