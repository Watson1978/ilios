#include "ilios.h"

static void *nogvl_future_wait_cb(void *ptr)
{
    CassFuture *future = (CassFuture *)ptr;
    cass_future_wait(future);
    return NULL;
}

void nogvl_future_wait(CassFuture *future)
{
    rb_thread_call_without_gvl(nogvl_future_wait_cb, future, RUBY_UBF_PROCESS, 0);
}

static VALUE nogvl_future_wait_body(VALUE future)
{
    nogvl_future_wait((CassFuture *)future);
    return Qnil;
}

// For a future that no Ruby object owns yet. The wait raises when the thread is
// interrupted (Timeout, Thread#kill, ...), and nothing else would free the future.
void nogvl_future_wait_or_free(CassFuture *future)
{
    int state = 0;

    rb_protect(nogvl_future_wait_body, (VALUE)future, &state);
    if (state) {
        cass_future_free(future);
        rb_jump_tag(state);
    }
}

static void *nogvl_sem_wait_cb(void *ptr)
{
    uv_sem_t *sem = (uv_sem_t *)ptr;
    uv_sem_wait(sem);
    return NULL;
}

static void nogvl_sem_wait_ubf(void *ptr)
{
    uv_sem_t *sem = (uv_sem_t *)ptr;
    // Wake the blocked uv_sem_wait so the call can be interrupted
    // (e.g. Thread#kill) instead of relying on signal delivery, which
    // uv_sem_wait restarts on EINTR.
    uv_sem_post(sem);
}

void nogvl_sem_wait(uv_sem_t *sem)
{
    // Releases GVL to run another thread while waiting
    rb_thread_call_without_gvl(nogvl_sem_wait_cb, sem, nogvl_sem_wait_ubf, sem);
}
