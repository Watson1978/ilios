#include "ilios.h"

#define THREAD_MAX 5
#define QUEUE_MAX 100

typedef struct
{
    VALUE thread[THREAD_MAX];
    VALUE queue;
} future_thread_pool;

static future_thread_pool thread_pool_prepare;
static future_thread_pool thread_pool_execute;

static VALUE future_result_yielder_thread(void *arg);
static void future_mark(void *ptr);
static void future_destroy(void *ptr);
static size_t future_memsize(const void *ptr);
static void future_compact(void *ptr);

const rb_data_type_t cassandra_future_data_type = {
    "Ilios::Cassandra::Future",
    {
        future_mark,
        future_destroy,
        future_memsize,
        future_compact,
    },
    0, 0,
    RUBY_TYPED_FREE_IMMEDIATELY | RUBY_TYPED_WB_PROTECTED | RUBY_TYPED_FROZEN_SHAREABLE,
};

static void future_thread_pool_init(future_thread_pool *pool)
{
    pool->queue = rb_funcall(cSizedQueue, id_new, 1, INT2NUM(QUEUE_MAX));
    rb_gc_register_mark_object(pool->queue);

    // Register each slot once. The slots stay zero (Qfalse) until a thread is
    // assigned; re-registering on every thread (re)creation would leak entries
    // in the global address list.
    for (int i = 0; i < THREAD_MAX; i++) {
        rb_gc_register_address(&pool->thread[i]);
    }
}

static void future_thread_pool_prepare_thread(future_thread_pool *pool)
{
    VALUE status;

    for (int i = 0; i < THREAD_MAX; i++) {
        status = Qfalse;

        if (pool->thread[i]) {
            status = rb_funcall(pool->thread[i], id_alive, 0);
        }
        if (!pool->thread[i] || !RTEST(status)) {
            pool->thread[i] = rb_thread_create(future_result_yielder_thread, (void*)pool);
            rb_funcall(pool->thread[i], id_set_report_on_exception, 1, Qtrue);
        }
    }
}

static inline future_thread_pool *future_thread_pool_get(CassandraFuture *cassandra_future)
{
    future_thread_pool *pool = NULL;

    switch (cassandra_future->kind) {
    case prepare_async:
        pool = &thread_pool_prepare;
        break;
    case execute_async:
        pool = &thread_pool_execute;
        break;
    }
    return pool;
}

static inline void future_queue_push(future_thread_pool *pool, VALUE future)
{
    rb_funcall(pool->queue, id_push, 1, future);
    future_thread_pool_prepare_thread(pool);
}

static inline VALUE future_queue_pop(future_thread_pool *pool)
{
    return rb_funcall(pool->queue, id_pop, 0);
}

// A malformed response can complete a prepare request without an error but also
// without a prepared statement.
static bool future_succeeded(CassandraFuture *cassandra_future)
{
    if (cass_future_error_code(cassandra_future->future) != CASS_OK) {
        return false;
    }
    if (cassandra_future->kind != prepare_async) {
        return true;
    }
    if (cassandra_future->prepared == NULL) {
        cassandra_future->prepared = cass_future_get_prepared(cassandra_future->future);
    }
    return cassandra_future->prepared != NULL;
}

static VALUE future_error_new(CassandraFuture *cassandra_future)
{
    if (cass_future_error_code(cassandra_future->future) == CASS_OK) {
        return ilios_no_prepared_error_new();
    }
    return ilios_future_error_new(eExecutionError, NULL, cassandra_future->future);
}

static void future_result_success_yield(CassandraFuture *cassandra_future)
{
    VALUE obj;

    if (cassandra_future->on_success_block) {
        if (rb_proc_arity(cassandra_future->on_success_block)) {
            switch (cassandra_future->kind) {
            case prepare_async:
                {
                    CassandraStatement *cassandra_statement;
                    VALUE cassandra_statement_obj;

                    cassandra_statement_obj = CREATE_STATEMENT(cassandra_statement);
                    cassandra_statement->prepared = cassandra_future->prepared;
                    cassandra_future->prepared = NULL;
                    cassandra_statement->statement = cass_prepared_bind(cassandra_statement->prepared);
                    cassandra_statement->session_obj = cassandra_future->session_obj;

                    statement_default_config(cassandra_statement);

                    obj = cassandra_statement_obj;
                }
                break;
            case execute_async:
                {
                    CassandraResult *cassandra_result;
                    VALUE cassandra_result_obj;

                    cassandra_result_obj = CREATE_RESULT(cassandra_result);
                    cassandra_result->result = cass_future_get_result(cassandra_future->future);
                    cassandra_result->statement_obj = cassandra_future->statement_obj;
                    // Hand over the executed CassStatement so Result#next_page
                    // can reuse it and it gets freed exactly once.
                    cassandra_result->executed_statement = cassandra_future->executed_statement;
                    cassandra_future->executed_statement = NULL;

                    obj = cassandra_result_obj;
                }
                break;
            }

            rb_proc_call_with_block(cassandra_future->on_success_block, 1, &obj, Qnil);
        } else {
            rb_proc_call_with_block(cassandra_future->on_success_block, 0, NULL, Qnil);
        }
    }
}

static void future_result_failure_yield(CassandraFuture *cassandra_future)
{
    if (cassandra_future->on_failure_block) {
        if (rb_proc_arity(cassandra_future->on_failure_block)) {
            VALUE error = future_error_new(cassandra_future);

            rb_proc_call_with_block(cassandra_future->on_failure_block, 1, &error, Qnil);
        } else {
            rb_proc_call_with_block(cassandra_future->on_failure_block, 0, NULL, Qnil);
        }
    }
}

static VALUE future_result_yielder_synchronize(VALUE future)
{
    CassandraFuture *cassandra_future;

    GET_FUTURE(future, cassandra_future);

    if (!cassandra_future->yielded) {
        if (future_succeeded(cassandra_future)) {
            if (cassandra_future->on_success_block) {
                cassandra_future->yielded = true;
                future_result_success_yield(cassandra_future);
            }
        } else {
            if (cassandra_future->on_failure_block) {
                cassandra_future->yielded = true;
                future_result_failure_yield(cassandra_future);
            }
        }
    }
    cassandra_future->already_waited = true;
    return Qnil;
}

static VALUE future_result_yielder_body(VALUE future)
{
    CassandraFuture *cassandra_future;

    GET_FUTURE(future, cassandra_future);

    nogvl_future_wait(cassandra_future->future);
    return rb_mutex_synchronize(cassandra_future->proc_mutex, future_result_yielder_synchronize, future);
}

static VALUE future_result_yielder_ensure(VALUE future)
{
    CassandraFuture *cassandra_future;

    GET_FUTURE(future, cassandra_future);
    uv_sem_post(&cassandra_future->sem);
    return Qnil;
}

static VALUE future_result_yielder(VALUE future)
{
    return rb_ensure(future_result_yielder_body, future, future_result_yielder_ensure, future);
}

static bool future_exception_terminates_thread(VALUE error)
{
    VALUE thread = rb_thread_current();

    // Ruby re-raises these in the main thread once this thread has terminated.
    if (rb_obj_is_kind_of(error, rb_eSystemExit) ||
        RTEST(ruby_debug) ||
        RTEST(rb_funcall(rb_cThread, id_abort_on_exception, 0)) ||
        RTEST(rb_funcall(thread, id_abort_on_exception, 0))) {
        return true;
    }

    // The thread is being killed and an ensure clause raised the exception.
    // Rescuing it would cancel the kill and block the process from exiting.
    return RTEST(rb_str_equal(rb_str_new_cstr("aborting"), rb_funcall(thread, id_status, 0)));
}

static VALUE future_report_exception_rescue(VALUE fallback, VALUE error)
{
    if (future_exception_terminates_thread(error)) {
        rb_exc_raise(error);
    }
    return fallback;
}

static VALUE future_full_message(VALUE error)
{
    return rb_obj_as_string(rb_funcall(error, id_full_message, 0));
}

static VALUE future_report_exception(VALUE error)
{
    VALUE report = rb_sprintf("%+"PRIsVALUE" raised an exception in a callback:\n", rb_thread_current());
    VALUE message = rb_rescue2(future_full_message, error,
                               future_report_exception_rescue, rb_any_to_s(error),
                               rb_eException, (VALUE)0);

    // Write everything at once. The process may exit as soon as #await returns,
    // which would cut off a second write.
    rb_str_cat(report, RSTRING_PTR(message), RSTRING_LEN(message));
    RB_GC_GUARD(message);
    rb_io_puts(1, &report, rb_gv_get("$stderr"));
    return Qnil;
}

static VALUE future_result_yielder_rescue(VALUE future, VALUE error)
{
    VALUE thread = rb_thread_current();
    VALUE report_on_exception = rb_funcall(thread, id_report_on_exception, 0);

    if (future_exception_terminates_thread(error)) {
        rb_exc_raise(error);
    }

    // A callback can turn this off for its own exception. Turn it on again, or
    // later callbacks on this thread would fail silently.
    rb_funcall(thread, id_set_report_on_exception, 1, Qtrue);

    if (RTEST(report_on_exception)) {
        rb_rescue2(future_report_exception, error,
                   future_report_exception_rescue, Qnil,
                   rb_eException, (VALUE)0);
    }
    return Qnil;
}

static VALUE future_result_yielder_thread(void *arg)
{
    future_thread_pool *pool = (future_thread_pool *)arg;

    while (1) {
        VALUE future = future_queue_pop(pool);
        // Dead threads are only replaced on the next push, so keep this one alive
        // for the futures that are already queued.
        rb_rescue2(future_result_yielder, future,
                   future_result_yielder_rescue, future,
                   rb_eException, (VALUE)0);
    }
    return Qnil;
}

VALUE future_create(CassFuture *future, VALUE session, VALUE statement, future_kind kind)
{
    CassandraFuture *cassandra_future;
    VALUE cassandra_future_obj;

    cassandra_future_obj = CREATE_FUTURE(cassandra_future);
    cassandra_future->kind = kind;
    cassandra_future->future = future;
    cassandra_future->executed_statement = NULL;
    cassandra_future->prepared = NULL;
    cassandra_future->session_obj = session;
    cassandra_future->statement_obj = statement;
    cassandra_future->proc_mutex = rb_mutex_new();
    uv_sem_init(&cassandra_future->sem, 0);
    cassandra_future->already_waited = false;
    cassandra_future->yielded = false;
    cassandra_future->queued = false;

    return cassandra_future_obj;
}

static VALUE future_on_success_synchronize(VALUE future)
{
    CassandraFuture *cassandra_future;
    bool wakeup_thread = false;

    GET_FUTURE(future, cassandra_future);

    if (!cassandra_future->on_failure_block) {
        // Invoke the callback with thread pool only once
        wakeup_thread = true;
    }

    RB_OBJ_WRITE(future, &cassandra_future->on_success_block, rb_block_proc());

    if (cass_future_ready(cassandra_future->future)) {
        // The pool thread posts the semaphore itself once it has yielded;
        // posting here too would let #await return before that happens.
        if (!cassandra_future->queued) {
            uv_sem_post(&cassandra_future->sem);
        }
        if (!cassandra_future->yielded &&
            future_succeeded(cassandra_future)) {
            cassandra_future->yielded = true;
            future_result_success_yield(cassandra_future);
        }
        return future;
    }

    if (wakeup_thread) {
        cassandra_future->queued = true;
        future_queue_push(future_thread_pool_get(cassandra_future), future);
    }

    return future;
}

/**
 * Run block when future resolves to a value.
 *
 * @yieldparam value [Cassandra::Statement, Cassandra::Result] A value.
 *   Yields +Cassandra::Statement+ object when future was created by +Cassandra::Session#prepare_async+.
 *   Yields +Cassandra::Result+ object when future was created by +Cassandra::Session#execute_async+.
 * @return [Cassandra::Future] self.
 * @raise [Cassandra::ExecutionError] If this method will be called twice.
 * @raise [ArgumentError] If no block was given.
 */
static VALUE future_on_success(VALUE self)
{
    CassandraFuture *cassandra_future;

    GET_FUTURE(self, cassandra_future);

    if (cassandra_future->on_success_block) {
        rb_raise(eExecutionError, "It should not call twice");
    }
    if (!rb_block_given_p()) {
        rb_raise(rb_eArgError, "no block given");
    }

    return rb_mutex_synchronize(cassandra_future->proc_mutex, future_on_success_synchronize, self);
}

static VALUE future_on_failure_synchronize(VALUE future)
{
    CassandraFuture *cassandra_future;
    bool wakeup_thread = false;

    GET_FUTURE(future, cassandra_future);

    if (!cassandra_future->on_success_block) {
        // Invoke the callback with thread pool only once
        wakeup_thread = true;
    }

    RB_OBJ_WRITE(future, &cassandra_future->on_failure_block, rb_block_proc());

    if (cass_future_ready(cassandra_future->future)) {
        if (!cassandra_future->queued) {
            uv_sem_post(&cassandra_future->sem);
        }
        if (!cassandra_future->yielded &&
            !future_succeeded(cassandra_future)) {
            cassandra_future->yielded = true;
            future_result_failure_yield(cassandra_future);
        }
        return future;
    }

    if (wakeup_thread) {
        cassandra_future->queued = true;
        future_queue_push(future_thread_pool_get(cassandra_future), future);
    }

    return future;
}

/**
 * Run block when future resolves to error.
 *
 * @yieldparam error [Cassandra::ExecutionError] The failure reason. Only
 *   yielded when the block accepts an argument; a zero-arity block is still
 *   called with no arguments.
 * @return [Cassandra::Future] self.
 * @raise [Cassandra::ExecutionError] If this method will be called twice.
 * @raise [ArgumentError] If no block was given.
 */
static VALUE future_on_failure(VALUE self)
{
    CassandraFuture *cassandra_future;

    GET_FUTURE(self, cassandra_future);

    if (cassandra_future->on_failure_block) {
        rb_raise(eExecutionError, "It should not call twice");
    }
    if (!rb_block_given_p()) {
        rb_raise(rb_eArgError, "no block given");
    }

    return rb_mutex_synchronize(cassandra_future->proc_mutex, future_on_failure_synchronize, self);
}

/**
 * Wait to complete a future's statement.
 *
 * @return [Cassandra::Future] self.
 */
static VALUE future_await(VALUE self)
{
    CassandraFuture *cassandra_future;

    GET_FUTURE(self, cassandra_future);

    rb_mutex_lock(cassandra_future->proc_mutex);
    if (cassandra_future->already_waited) {
        rb_mutex_unlock(cassandra_future->proc_mutex);
        return self;
    }
    cassandra_future->already_waited = true;
    rb_mutex_unlock(cassandra_future->proc_mutex);

    nogvl_future_wait(cassandra_future->future);
    if (cassandra_future->on_success_block || cassandra_future->on_failure_block) {
        nogvl_sem_wait(&cassandra_future->sem);
    }
    return self;
}

static void future_mark(void *ptr)
{
    CassandraFuture *cassandra_future = (CassandraFuture *)ptr;
    rb_gc_mark_movable(cassandra_future->session_obj);
    rb_gc_mark_movable(cassandra_future->statement_obj);
    rb_gc_mark_movable(cassandra_future->on_success_block);
    rb_gc_mark_movable(cassandra_future->on_failure_block);
    rb_gc_mark_movable(cassandra_future->proc_mutex);
}

static void future_destroy(void *ptr)
{
    CassandraFuture *cassandra_future = (CassandraFuture *)ptr;

    if (cassandra_future->future) {
        cass_future_free(cassandra_future->future);
    }
    if (cassandra_future->executed_statement) {
        // Safe even if the request is still in flight: the driver's request
        // holds its own reference to the statement internals.
        cass_statement_free(cassandra_future->executed_statement);
    }
    if (cassandra_future->prepared) {
        cass_prepared_free(cassandra_future->prepared);
    }
    uv_sem_destroy(&cassandra_future->sem);
    xfree(cassandra_future);
}

static size_t future_memsize(const void *ptr)
{
    return sizeof(CassandraFuture);
}

static void future_compact(void *ptr)
{
    CassandraFuture *cassandra_future = (CassandraFuture *)ptr;

    cassandra_future->session_obj = rb_gc_location(cassandra_future->session_obj);
    cassandra_future->statement_obj = rb_gc_location(cassandra_future->statement_obj);
    cassandra_future->on_success_block = rb_gc_location(cassandra_future->on_success_block);
    cassandra_future->on_failure_block = rb_gc_location(cassandra_future->on_failure_block);
    cassandra_future->proc_mutex = rb_gc_location(cassandra_future->proc_mutex);
}

void Init_future(void)
{
    rb_undef_alloc_func(cFuture);

    rb_define_method(cFuture, "on_success", future_on_success, 0);
    rb_define_method(cFuture, "on_failure", future_on_failure, 0);
    rb_define_method(cFuture, "await", future_await, 0);

    future_thread_pool_init(&thread_pool_prepare);
    future_thread_pool_init(&thread_pool_execute);
}
