#include "ilios.h"
#include "ruby/vm.h"
#include <pthread.h>
#include <unistd.h>

static void session_destroy(void *ptr);
static size_t session_memsize(const void *ptr);

const rb_data_type_t cassandra_session_data_type = {
    "Ilios::Cassandra::Session",
    {
        NULL,
        session_destroy,
        session_memsize,
        NULL,
    },
    0, 0,
    RUBY_TYPED_FREE_IMMEDIATELY | RUBY_TYPED_WB_PROTECTED | RUBY_TYPED_FROZEN_SHAREABLE,
};

/**
 * Prepares a given query asynchronously and returns a future prepared statement.
 *
 * @param query [String] A query to prepare.
 * @return [Cassandra::Future] A future prepared statement.
 * @raise [TypeError] If the query is not a string.
 */
static VALUE session_prepare_async(VALUE self, VALUE query)
{
    CassandraSession *cassandra_session;
    CassFuture *prepare_future;

    GET_SESSION(self, cassandra_session);

    prepare_future = cass_session_prepare(cassandra_session->session, StringValueCStr(query));
    RB_GC_GUARD(query);
    return future_create(prepare_future, self, Qnil, prepare_async);
}

/**
 * Prepares a given query.
 *
 * @param query [String] A query to prepare.
 * @return [Cassandra::Statement] A statement to execute.
 * @raise [Cassandra::ExecutionError] If the query is invalid or there is something wrong with the session.
 * @raise [TypeError] If the query is not a string.
 */
static VALUE session_prepare(VALUE self, VALUE query)
{
    CassandraSession *cassandra_session;
    CassandraStatement *cassandra_statement;
    CassFuture *prepare_future;
    VALUE cassandra_statement_obj;
    int state;

    GET_SESSION(self, cassandra_session);

    prepare_future = cass_session_prepare(cassandra_session->session, StringValueCStr(query));
    RB_GC_GUARD(query);
    state = nogvl_future_wait_protect(prepare_future);
    if (state) {
        cass_future_free(prepare_future);
        rb_jump_tag(state);
    }

    if (cass_future_error_code(prepare_future) != CASS_OK) {
        VALUE error = ilios_future_error_new(eExecutionError, "Unable to prepare query", prepare_future);

        cass_future_free(prepare_future);
        rb_exc_raise(error);
    }

    cassandra_statement_obj = CREATE_STATEMENT(cassandra_statement);

    cassandra_statement->prepared = cass_future_get_prepared(prepare_future);
    if (cassandra_statement->prepared == NULL) {
        cass_future_free(prepare_future);
        rb_exc_raise(ilios_no_prepared_error_new());
    }
    cassandra_statement->statement = cass_prepared_bind(cassandra_statement->prepared);
    cassandra_statement->session_obj = self;
    cass_future_free(prepare_future);

    statement_default_config(cassandra_statement);
    return cassandra_statement_obj;
}

/**
 * Executes a given statement asynchronously and returns a future result.
 *
 * @param statement [Cassandra::Statement] A statement to execute.
 * @return [Cassandra::Future] A future for result.
 * @raise [TypeError] If the invalid object is given.
 */
static VALUE session_execute_async(VALUE self, VALUE statement)
{
    CassandraSession *cassandra_session;
    CassandraStatement *cassandra_statement;
    CassandraFuture *cassandra_future;
    CassStatement *executed_statement;
    VALUE future;

    GET_SESSION(self, cassandra_session);
    GET_STATEMENT(statement, cassandra_statement);

    // Execute a dedicated statement so that later re-binds of `statement`
    // cannot race with the driver's asynchronous encoding (issue #12).
    executed_statement = statement_build_for_execution(cassandra_statement);

    future = future_create(NULL, self, statement, execute_async);
    GET_FUTURE(future, cassandra_future);
    // The future owns the executed statement and frees it on destroy.
    cassandra_future->executed_statement = executed_statement;

    // Do not send a write if an interrupt is already pending.
    rb_thread_check_ints();
    cassandra_future->future = cass_session_execute(cassandra_session->session, executed_statement);
    return future;
}

/**
 * Executes a given statement.
 *
 * @param statement [Cassandra::Statement] A statement to execute.
 * @return [Cassandra::Result] A result.
 * @raise [Cassandra::ExecutionError] If there is something wrong with the session.
 * @raise [TypeError] If the invalid object is given.
 */
static VALUE session_execute(VALUE self, VALUE statement)
{
    CassandraSession *cassandra_session;
    CassandraStatement *cassandra_statement;
    CassandraResult *cassandra_result;
    CassStatement *executed_statement;
    VALUE cassandra_result_obj;

    GET_SESSION(self, cassandra_session);
    GET_STATEMENT(statement, cassandra_statement);

    executed_statement = statement_build_for_execution(cassandra_statement);

    cassandra_result_obj = CREATE_RESULT(cassandra_result);
    cassandra_result->executed_statement = executed_statement;
    cassandra_result->session_obj = self;

    // Do not send a write if an interrupt is already pending.
    rb_thread_check_ints();
    cassandra_result->future = cass_session_execute(cassandra_session->session, executed_statement);

    result_await(cassandra_result_obj);
    return cassandra_result_obj;
}

// The number of sessions that native threads are freeing.
static rb_atomic_t background_frees;

struct session_free_arg {
    CassSession *session;
    CassFuture *future;
};

static void session_wait_and_free(CassSession *session, CassFuture *future)
{
    cass_future_wait(future);
    cass_future_free(future);
    cass_session_free(session);
}

static void *session_free_thread(void *ptr)
{
    struct session_free_arg arg = *(struct session_free_arg *)ptr;

    free(ptr);
    session_wait_and_free(arg.session, arg.future);
    RUBY_ATOMIC_DEC(background_frees);
    return NULL;
}

/*
 * Frees the session once the future is resolved.
 *
 * cass_session_free blocks until all requests are done, and never returns if
 * the session is still connecting. Use a native thread, because the GC cannot
 * wait.
 */
void session_free_later(CassSession *session, CassFuture *future)
{
    struct session_free_arg *arg = malloc(sizeof(*arg));
    pthread_t thread;

    if (arg) {
        arg->session = session;
        arg->future = future;
        RUBY_ATOMIC_INC(background_frees);
        if (pthread_create(&thread, NULL, session_free_thread, arg) == 0) {
            pthread_detach(thread);
            return;
        }
        RUBY_ATOMIC_DEC(background_frees);
        free(arg);
    }
    session_wait_and_free(session, future);
}

// Unsent writes would be lost if the process exited before the sessions are closed.
static void session_wait_background_frees(ruby_vm_t *vm)
{
    while (RUBY_ATOMIC_LOAD(background_frees) > 0) {
        usleep(1000);
    }
}

static void session_after_fork_in_child(void)
{
    background_frees = 0;
}

VALUE session_create(CassSession *session)
{
    CassandraSession *cassandra_session;
    VALUE cassandra_session_obj = CREATE_SESSION(cassandra_session);

    cassandra_session->session = session;
    cassandra_session->fork_count = ilios_fork_count;
    return cassandra_session_obj;
}

static void session_destroy(void *ptr)
{
    CassandraSession *cassandra_session = (CassandraSession *)ptr;

    // The threads of the driver do not exist in a forked process, so closing the
    // session of the parent process would never finish.
    if (cassandra_session->session && cassandra_session->fork_count == ilios_fork_count) {
        session_free_later(cassandra_session->session, cass_session_close(cassandra_session->session));
    }
    xfree(cassandra_session);
}

static size_t session_memsize(const void *ptr)
{
    return sizeof(CassandraSession);
}

void Init_session(void)
{
    rb_undef_alloc_func(cSession);

    // Sessions that are still in use are freed after all at_exit handlers have
    // run. This hook runs after that, so it waits for all sessions.
    ruby_vm_at_exit(session_wait_background_frees);
    pthread_atfork(NULL, NULL, session_after_fork_in_child);

    rb_define_method(cSession, "prepare_async", session_prepare_async, 1);
    rb_define_method(cSession, "prepare", session_prepare, 1);
    rb_define_method(cSession, "execute_async", session_execute_async, 1);
    rb_define_method(cSession, "execute", session_execute, 1);
}
