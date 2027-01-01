#include "ilios.h"

static void result_mark(void *ptr);
static void result_destroy(void *ptr);
static size_t result_memsize(const void *ptr);
static void result_compact(void *ptr);

const rb_data_type_t cassandra_result_data_type = {
    "Ilios::Cassandra::Result",
    {
        result_mark,
        result_destroy,
        result_memsize,
        result_compact,
    },
    0, 0,
    RUBY_TYPED_FREE_IMMEDIATELY | RUBY_TYPED_WB_PROTECTED | RUBY_TYPED_FROZEN_SHAREABLE,
};

typedef struct {
    const CassResult *result;
    // The number of running Result#each calls. Atomic, because Ractors can read
    // a shared result at the same time.
    rb_atomic_t readers;
} result_page;

static void result_page_release(result_page *page)
{
    if (page->result) {
        cass_result_free(page->result);
        page->result = NULL;
    }
}

static void result_page_destroy(void *ptr)
{
    result_page_release((result_page *)ptr);
    xfree(ptr);
}

static size_t result_page_memsize(const void *ptr)
{
    return sizeof(result_page);
}

static const rb_data_type_t result_page_data_type = {
    "Ilios::Cassandra::Result/page",
    {
        NULL,
        result_page_destroy,
        result_page_memsize,
    },
    0, 0,
    RUBY_TYPED_FREE_IMMEDIATELY | RUBY_TYPED_WB_PROTECTED | RUBY_TYPED_FROZEN_SHAREABLE,
};

static result_page *result_page_get(VALUE page_obj)
{
    result_page *page;

    TypedData_Get_Struct(page_obj, result_page, &result_page_data_type, page);
    return page;
}

/*
 * Makes the response of a resolved future the current page.
 */
void result_set_page(VALUE self, CassFuture *future)
{
    CassandraResult *cassandra_result;
    result_page *page;
    VALUE page_obj;

    GET_RESULT(self, cassandra_result);

    // Class 0 hides the page from ObjectSpace. Ractor.make_shareable cannot call
    // #freeze on a hidden object, so freeze it here.
    page_obj = TypedData_Make_Struct(0, result_page, &result_page_data_type, page);
    page->result = cass_future_get_result(future);
    OBJ_FREEZE(page_obj);

    if (cassandra_result->page_obj) {
        result_page *old_page = result_page_get(cassandra_result->page_obj);

        // Do not wait for the GC to free a page. If the page is still being read,
        // the GC frees it once Result#each no longer refers to it.
        if (RUBY_ATOMIC_LOAD(old_page->readers) == 0) {
            result_page_release(old_page);
        }
    }
    RB_OBJ_WRITE(self, &cassandra_result->page_obj, page_obj);
}

void result_await(VALUE self)
{
    CassandraResult *cassandra_result;

    GET_RESULT(self, cassandra_result);
    nogvl_future_wait(cassandra_result->future);

    if (cass_future_error_code(cassandra_result->future) != CASS_OK) {
        VALUE error = ilios_future_error_new(eExecutionError, "Unable to wait executing", cassandra_result->future);

        rb_exc_raise(error);
    }

    result_set_page(self, cassandra_result->future);
}

static VALUE result_next_page_body(VALUE self)
{
    CassandraResult *cassandra_result;
    CassandraSession *cassandra_session;
    CassFuture *result_future;

    GET_RESULT(self, cassandra_result);
    GET_SESSION(cassandra_result->session_obj, cassandra_session);

    // An interrupted request can fail later. Send it again instead of reporting
    // that failure now.
    if (cassandra_result->next_page_future &&
        cass_future_ready(cassandra_result->next_page_future) &&
        cass_future_error_code(cassandra_result->next_page_future) != CASS_OK) {
        cass_future_free(cassandra_result->next_page_future);
        cassandra_result->next_page_future = NULL;
    }

    if (!cassandra_result->next_page_future) {
        // Reuse this result's own executed statement: it is not shared with other
        // executions and its previous request has already completed, so setting
        // the paging state cannot race with the driver's IO thread.
        cass_statement_set_paging_state(cassandra_result->executed_statement, result_page_get(cassandra_result->page_obj)->result);

        // Do not send a request if an interrupt is already pending.
        rb_thread_check_ints();
        cassandra_result->next_page_future = cass_session_execute(cassandra_session->session, cassandra_result->executed_statement);
    }
    nogvl_future_wait(cassandra_result->next_page_future);

    result_future = cassandra_result->next_page_future;
    cassandra_result->next_page_future = NULL;

    if (cass_future_error_code(result_future) != CASS_OK) {
        VALUE error = ilios_future_error_new(eExecutionError, "Unable to wait executing", result_future);

        cass_future_free(result_future);
        rb_exc_raise(error);
    }

    // Another thread can freeze and share the result while this one is waiting.
    if (OBJ_FROZEN(self)) {
        cass_future_free(result_future);
        rb_error_frozen_object(self);
    }

    if (cassandra_result->future) {
        cass_future_free(cassandra_result->future);
    }
    cassandra_result->future = result_future;
    result_set_page(self, result_future);

    return self;
}

static VALUE result_next_page_ensure(VALUE self)
{
    CassandraResult *cassandra_result;

    GET_RESULT(self, cassandra_result);
    cassandra_result->loading = false;
    return Qnil;
}

/**
 * Loads next page synchronously.
 * An {#each} call that is still running keeps reading the page it started with.
 * If an interrupt such as +Timeout+ stops this method, call it again to get the same page.
 *
 * @return [Cassandra::Result, nil] returns self or +nil+ if last page.
 * @raise [Cassandra::ExecutionError] If the query is invalid or there is something wrong with the session.
 * @raise [Cassandra::ExecutionError] If another thread is loading the next page of this result.
 */
static VALUE result_next_page(VALUE self)
{
    CassandraResult *cassandra_result;

    rb_check_frozen(self);
    GET_RESULT(self, cassandra_result);

    if (cassandra_result->loading) {
        rb_raise(eExecutionError, "Another thread is loading the next page");
    }
    if (cass_result_has_more_pages(result_page_get(cassandra_result->page_obj)->result) == cass_false) {
        return Qnil;
    }

    cassandra_result->loading = true;
    return rb_ensure(result_next_page_body, self, result_next_page_ensure, self);
}

// No CassFuture is involved here: this fires while decoding an already
// fetched row's column value.
static VALUE result_check_value_error_new(CassError error_code, VALUE key)
{
    VALUE message = rb_enc_sprintf(rb_utf8_encoding(), "Unable to get value of %"PRIsVALUE" column: %s",
                                   key, cass_error_desc(error_code));

    return ilios_error_new(eExecutionError, message, error_code);
}

static void result_check_value(CassError error_code, VALUE key)
{
    if (error_code != CASS_OK) {
        rb_exc_raise(result_check_value_error_new(error_code, key));
    }
}

static VALUE result_convert_value(const CassValue *value, VALUE key);

struct result_convert_collection_arg {
    CassIterator *iterator;
    CassValueType type;
    VALUE key;
};

static VALUE result_convert_collection_body(VALUE a)
{
    struct result_convert_collection_arg *args = (struct result_convert_collection_arg *)a;

    if (args->type == CASS_VALUE_TYPE_MAP) {
        VALUE hash = rb_hash_new();

        while (cass_iterator_next(args->iterator)) {
            VALUE k = result_convert_value(cass_iterator_get_map_key(args->iterator), args->key);
            VALUE v = result_convert_value(cass_iterator_get_map_value(args->iterator), args->key);
            rb_hash_aset(hash, k, v);
        }
        return hash;
    } else {
        VALUE array = rb_ary_new();

        while (cass_iterator_next(args->iterator)) {
            rb_ary_push(array, result_convert_value(cass_iterator_get_value(args->iterator), args->key));
        }
        if (args->type == CASS_VALUE_TYPE_SET) {
            return rb_funcall(cSet, id_new, 1, array);
        }
        return array;
    }
}

static VALUE result_convert_collection_ensure(VALUE a)
{
    cass_iterator_free((CassIterator *)a);
    return Qnil;
}

static VALUE result_convert_collection(const CassValue *value, CassValueType type, VALUE key)
{
    struct result_convert_collection_arg args;
    CassIterator *iterator;

    if (type == CASS_VALUE_TYPE_MAP) {
        iterator = cass_iterator_from_map(value);
    } else {
        iterator = cass_iterator_from_collection(value);
    }
    if (iterator == NULL) {
        // NULL collections are filtered out by cass_value_is_null in
        // result_convert_value; this is a safety net.
        return Qnil;
    }

    args.iterator = iterator;
    args.type = type;
    args.key = key;
    return rb_ensure(result_convert_collection_body, (VALUE)&args, result_convert_collection_ensure, (VALUE)iterator);
}

static VALUE result_unsupported_type(CassValueType type)
{
    rb_warn("Unsupported type: %d", type);
    return sym_unsupported_column_type;
}

static bool result_unknown_element_type_p(const CassValue *value, CassValueType type)
{
    return cass_value_primary_sub_type(value) == CASS_VALUE_TYPE_UNKNOWN ||
           (type == CASS_VALUE_TYPE_MAP && cass_value_secondary_sub_type(value) == CASS_VALUE_TYPE_UNKNOWN);
}

static VALUE result_convert_value(const CassValue *value, VALUE key)
{
    const CassValueType type = cass_value_type(value);

    if (cass_value_is_null(value)) {
        return Qnil;
    }

    switch (type) {
    case CASS_VALUE_TYPE_TINY_INT:
        {
            cass_int8_t output = 0;
            result_check_value(cass_value_get_int8(value, &output), key);
            return INT2NUM(output);
        }

    case CASS_VALUE_TYPE_SMALL_INT:
        {
            cass_int16_t output = 0;
            result_check_value(cass_value_get_int16(value, &output), key);
            return INT2NUM(output);
        }

    case CASS_VALUE_TYPE_INT:
        {
            cass_int32_t output = 0;
            result_check_value(cass_value_get_int32(value, &output), key);
            return INT2NUM(output);
        }

    case CASS_VALUE_TYPE_BIGINT:
        {
            cass_int64_t output = 0;
            result_check_value(cass_value_get_int64(value, &output), key);
            return LL2NUM(output);
        }

    case CASS_VALUE_TYPE_FLOAT:
        {
            cass_float_t output = 0;
            result_check_value(cass_value_get_float(value, &output), key);
            return DBL2NUM(output);
        }

    case CASS_VALUE_TYPE_DOUBLE:
        {
            cass_double_t output = 0;
            result_check_value(cass_value_get_double(value, &output), key);
            return DBL2NUM(output);
        }

    case CASS_VALUE_TYPE_BOOLEAN:
        {
            cass_bool_t output = cass_false;
            result_check_value(cass_value_get_bool(value, &output), key);
            return output == cass_true ? Qtrue : Qfalse;
        }

    case CASS_VALUE_TYPE_TEXT:
    case CASS_VALUE_TYPE_ASCII:
    case CASS_VALUE_TYPE_VARCHAR:
        {
            const char* s = NULL;
            size_t s_length = 0;
            result_check_value(cass_value_get_string(value, &s, &s_length), key);
            return rb_str_new(s, s_length);
        }

    case CASS_VALUE_TYPE_TIMESTAMP:
        {
            cass_int64_t output = 0;
            result_check_value(cass_value_get_int64(value, &output), key);
            return rb_time_new(output / 1000, output % 1000 * 1000);
        }

    case CASS_VALUE_TYPE_UUID:
        {
            CassUuid output = { 0, 0 };
            char uuid[40];
            result_check_value(cass_value_get_uuid(value, &output), key);
            cass_uuid_string(output, uuid);
            return rb_str_new2(uuid);
        }

    case CASS_VALUE_TYPE_LIST:
    case CASS_VALUE_TYPE_SET:
    case CASS_VALUE_TYPE_MAP:
        // The driver crashes if it reads an element of a type it does not know.
        if (result_unknown_element_type_p(value, type)) {
            return result_unsupported_type(CASS_VALUE_TYPE_UNKNOWN);
        }
        return result_convert_collection(value, type, key);

    default:
        return result_unsupported_type(type);
    }
}

static VALUE result_convert_row(const CassResult *result, const CassRow *row, size_t column_count)
{
    VALUE key;
    const char *name;
    size_t name_length;
    VALUE hash = rb_hash_new();

    for (size_t i = 0; i < column_count; i++) {
        const CassValue *value = cass_row_get_column(row, i);

        cass_result_column_name(result, i, &name, &name_length);
        key = rb_enc_interned_str(name, name_length, rb_utf8_encoding());
        if (value == NULL) {
            rb_exc_raise(result_check_value_error_new(CASS_ERROR_LIB_INDEX_OUT_OF_BOUNDS, key));
        }
        rb_hash_aset(hash, key, result_convert_value(value, key));
    }

    return hash;
}

static void result_iterator_destroy(void *ptr)
{
    cass_iterator_free((CassIterator *)ptr);
}

static const rb_data_type_t result_iterator_data_type = {
    "Ilios::Cassandra::Result/iterator",
    {
        NULL,
        result_iterator_destroy,
    },
    0, 0,
    RUBY_TYPED_FREE_IMMEDIATELY | RUBY_TYPED_WB_PROTECTED,
};

struct result_each_arg {
    result_page *page;
    CassIterator *iterator;
    // Owns the iterator. If an Enumerator is discarded before it reaches the end,
    // rb_ensure does not call result_each_ensure, and the GC frees the iterator.
    VALUE iterator_obj;
};

static VALUE result_each_body(VALUE a)
{
    struct result_each_arg *args = (struct result_each_arg *)a;
    size_t column_count = cass_result_column_count(args->page->result);

    while (cass_iterator_next(args->iterator)) {
        const CassRow *row = cass_iterator_get_row(args->iterator);
        rb_yield(result_convert_row(args->page->result, row, column_count));
    }
    return Qnil;
}

static VALUE result_each_ensure(VALUE a)
{
    struct result_each_arg *args = (struct result_each_arg *)a;

    RTYPEDDATA_DATA(args->iterator_obj) = NULL;
    cass_iterator_free(args->iterator);
    RUBY_ATOMIC_DEC(args->page->readers);
    return Qnil;
}

/**
 * Yield the row of result into a block.
 *
 * @return [Cassandra::Result, Enumerator] returns self or +Enumerator+ if block is not given.
 */
static VALUE result_each(VALUE self)
{
    CassandraResult *cassandra_result;
    struct result_each_arg args;
    VALUE page_obj;

    RETURN_ENUMERATOR(self, 0, 0);

    GET_RESULT(self, cassandra_result);

    page_obj = cassandra_result->page_obj;
    args.page = result_page_get(page_obj);
    args.iterator_obj = TypedData_Wrap_Struct(0, &result_iterator_data_type, NULL);
    args.iterator = cass_iterator_from_result(args.page->result);
    RTYPEDDATA_DATA(args.iterator_obj) = args.iterator;
    RUBY_ATOMIC_INC(args.page->readers);
    rb_ensure(result_each_body, (VALUE)&args, result_each_ensure, (VALUE)&args);
    RB_GC_GUARD(page_obj);

    return self;
}

static void result_mark(void *ptr)
{
    CassandraResult *cassandra_result = (CassandraResult *)ptr;
    rb_gc_mark_movable(cassandra_result->page_obj);
    rb_gc_mark_movable(cassandra_result->session_obj);
}

static void result_destroy(void *ptr)
{
    CassandraResult *cassandra_result = (CassandraResult *)ptr;

    if (cassandra_result->future) {
        cass_future_free(cassandra_result->future);
    }
    if (cassandra_result->next_page_future) {
        cass_future_free(cassandra_result->next_page_future);
    }
    if (cassandra_result->executed_statement) {
        cass_statement_free(cassandra_result->executed_statement);
    }
    xfree(cassandra_result);
}

static size_t result_memsize(const void *ptr)
{
    return sizeof(CassandraResult);
}

static void result_compact(void *ptr)
{
    CassandraResult *cassandra_result = (CassandraResult *)ptr;

    cassandra_result->page_obj = rb_gc_location(cassandra_result->page_obj);
    cassandra_result->session_obj = rb_gc_location(cassandra_result->session_obj);
}

void Init_result(void)
{
    rb_undef_alloc_func(cResult);

    rb_include_module(cResult, rb_mEnumerable);

    rb_define_method(cResult, "next_page", result_next_page, 0);
    rb_define_method(cResult, "each", result_each, 0);
}
