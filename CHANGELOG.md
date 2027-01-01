# Change Log

## 1.3.0

- Support TLS connections with `Cluster#ssl`. By default, the certificate of each node must contain the IP address that the client connects to. Give `verify_identity: false` if your certificates contain only host names (#79)
- Raise `FrozenError` when a method changes a frozen `Cluster`, `Statement` or `Result`. This fixes crashes when they are shared between Ractors (#56)
- Fix crashes and hangs when `Future` callbacks are used in Ractors. Each Ractor now has its own threads to run callbacks (#60)
- Fix broken rows and crashes when `Result#next_page` is called inside `Result#each` (#58)
- Fix crash when several threads call `Result#next_page` on the same result. A call now raises `Ilios::Cassandra::ExecutionError` if another thread is already loading the next page (#58)
- Fix `Timeout`, `Thread#kill` and signals having no effect while waiting for a response. They do not cancel the request itself, so a write can still be applied after a timeout (#59)
- Fix memory leak when `Timeout`, `Thread#raise` or `Thread#kill` interrupts a request (#57)
- Fix `Session#prepare` and `Session#prepare_async` sending freed memory when another thread changes the query string during the call (#57)
- Fix memory leak when an `Enumerator` of `Result#each` is not read to the end (#80)
- Fix `Future#await` hanging after callbacks raise exceptions (#48)
- Fix `Future#await` hanging after the registration of a callback is interrupted, and returning while a callback is still running (#63)
- Fix `Future#on_failure` not being called when `Session#prepare_async` gets no prepared statement (#49)
- Fix crash when GC runs while creating a `Future` (#73)
- Fix a mix of old and new values being written when a statement is executed after `Statement#bind` raised an exception (#55)
- Fix writes being silently lost when `Statement#page_size` is 0. It now disables paging, like a negative value (#54)
- Fix crashes, broken connections and truncated values when a request exceeds 2 GiB. Such a request now fails with an error before it is sent (#50, #52, #53)
- Fix hang and crash with UDT fields that differ only in case (#68)
- Fix crashes when a broken or malicious server sends an invalid response (#46, #64, #65, #66, #67, #69, #70, #71, #72)
- Fix return types of `Statement#page_size=` and `Statement#idempotent=` in RBS (#62)
- Fix installation with OpenSSL 4 (#45, #51)
- Fix installation on Linux with Clang 20 or later (#75)
- Fix installation when `CC` or `CXX` uses ccache or sccache (#78)
- Require mini_portile2 2.8.7 or later, because older versions cannot build the bundled cpp-driver correctly (#77)
- Update libuv to v1.53.0 (#61)

The fixes in #50, #52, #53 and #65 to #72 are patches for the bundled cpp-driver. They have no effect on a driver given with `--with-cassandra-driver-dir`.

## 1.2.0

- Fix cluster setters silently ignoring invalid values in `Cluster#port`, `#protocol_version`, `#connect_timeout`, `#request_timeout` and `#resolve_timeout` (#36)
- Fix segfault when a `Cluster` created by `allocate` or `dup` is used without running `initialize` (#37)
- Yield the failure reason as an `Ilios::Cassandra::ExecutionError` to `Future#on_failure` blocks that accept an argument, including variadic blocks (e.g. `{ |*args| }`); zero-arity blocks are unchanged (#40)
- The synchronous API (`Session#prepare`, `Session#execute`, `Result#next_page`, `Cluster#connect`) now raises errors carrying the server-reported message and a `#code` Integer, same as `Future#on_failure` (#40)
- `Ilios::Cassandra::StatementError` also carries a `#code` Integer, so `#code` is answered by every error class the driver raises (#40)
- Fix `Future#on_success` RBS signature to allow the `Statement` yielded by `prepare_async` (#42)

## 1.1.2

- Support username/password authentication with `Cluster#credentials` (#33)
- Add cluster options: consistency, serial_consistency, num_threads_io, queue_size_io, core_connections_per_host, constant_reconnect, exponential_reconnect, tcp_nodelay, tcp_keepalive, connection_heartbeat_interval, connection_idle_timeout, load_balance_round_robin, load_balance_dc_aware, token_aware_routing, latency_aware_routing and use_schema (#33)
- Accept Symbol consistency levels (e.g. `:quorum`) in `Cluster#consistency` and `Cluster#serial_consistency` (#33)
- Fix infinite loop when binding a `list`/`set` whose element appends to the array while it is being converted (#34)
- Fix infinite loop in `Cluster#hosts` when an element appends to the array while it is being converted (#34)

## 1.1.1

- Fix out-of-bounds read when binding a `list`/`set` whose element mutates the array while it is being converted (#31)
- Verify the sha256 checksum of the libuv and cpp-driver archives downloaded at build time (#32)

## 1.1.0

- Support Cassandra collection types (`list`, `set` and `map`, including nested collections). `list` maps to `Array`, `set` to `Set`, `map` to `Hash` (#28)
- Accept `Symbol` values for `text`/`ascii`/`varchar` columns and collection elements (#28)
- Require Ruby 3.4 or later (#28)
- Fix `Ilios::Cassandra::Future#await` returning before the registered callback ran (#29)

## 1.0.6

- Fix uninitialized memory being returned for an undecodable column value (#27)
- Fix segmentation fault when a Result is used after Result#next_page fails (#26)
- Fix uninitialized memory being bound for a malformed UUID string (#25)

## 1.0.5

- Fix use-after-free when re-binding a statement with in-flight async executions (#24)

## 1.0.4

-  Fix macOS build failure with Apple Clang on macOS 26+ (#23)

## 1.0.3

- Return 0 from ilios_malloc_size when no size API is available
- Add proper unblock function for nogvl_sem_wait
- Register thread-pool slots with GC only once
- Guard future callback dispatch against double invocation
- Use write barriers when mutating WB_PROTECTED structs
- Retain Statement object in async execute future
- Update libuv to v1.52.1 (#22)
- Remove unnecessary parentheses
- Remove extconf_compile_commands_json from runtime dependency
- Revert "Fix build error with -c++11-extensions"
- Revert "Disable -Werror on macOS"
- Disable -Werror on macOS
- Fix build error with -c++11-extensions
- Add workaround to avoid build error on macOS
- Use extconf_compile_commands_json gem for clangd LSP

## 1.0.2

- Fix install error with CMake 4.x

## 1.0.1

- Update libuv version to 1.50.0 (#18)
- Add Ruby 3.4 support (#17)

## 1.0.0

- Support for
  - Ruby 3.1 or later
  - Cassandra 3.0 or later
- Used libraries
  - DataStax C/C++ Driver 2.17.1
  - libuv 1.48.0
