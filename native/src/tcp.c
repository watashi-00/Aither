#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "aither/transport.h"

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include "aither/transport_cancel.h"
typedef SOCKET aither_socket;
#define AITHER_INVALID_SOCKET INVALID_SOCKET
#define aither_close_socket closesocket
#define AITHER_POLL_READ POLLRDNORM
#define AITHER_POLL_WRITE POLLWRNORM
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <pthread.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include "aither/transport_cancel.h"
typedef int aither_socket;
#define AITHER_INVALID_SOCKET (-1)
#define aither_close_socket close
#define AITHER_POLL_READ POLLIN
#define AITHER_POLL_WRITE POLLOUT
#endif

/*
 * Blocking socket waits run in slices of this length so a cancel
 * request is observed promptly instead of only at the operation
 * timeout. A completed stream closes its channel, which cancels the
 * native task; without slicing, the worker stays parked in recv
 * until EOF or the full timeout and the pool slot it holds delays
 * replacement work. The connect path already slices the same way.
 */
#define AITHER_CANCEL_POLL_SLICE_MS 100U

#include <openssl/evp.h>
#include <openssl/objects.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>

struct aither_transport_channel {
    aither_socket socket;
#ifdef _WIN32
    int winsock_started;
#endif
    uint32_t timeout_ms;
    uint64_t deadline_ms;
    aither_transport_cancel_token *cancel_token;
    SSL *tls_session;
    /* Owned only when a dedicated context was created for this channel
     * (custom CA file); NULL when the shared context is in use. */
    SSL_CTX *tls_context;
};

struct aither_transport_listener {
    aither_socket socket;
#ifdef _WIN32
    int winsock_started;
#endif
};

static SSL_CTX *aither_shared_tls_context;

static aither_transport_status aither_set_socket_timeouts(
    aither_socket socket_handle,
    uint32_t timeout_ms
);

/*
 * Creates a client TLS context. With a NULL ca_file the default trust
 * paths are loaded; with a ca_file that PEM file is the only trust
 * anchor. Returns NULL when the context cannot be created or the CA
 * file cannot be loaded.
 */
static SSL_CTX *aither_create_tls_context(const char *ca_file)
{
    SSL_CTX *context = SSL_CTX_new(TLS_client_method());
    if (context == NULL
        || SSL_CTX_set_min_proto_version(context, TLS1_2_VERSION) != 1) {
        if (context != NULL) {
            SSL_CTX_free(context);
        }
        return NULL;
    }
    if (ca_file != NULL) {
        if (SSL_CTX_load_verify_locations(context, ca_file, NULL) != 1) {
            SSL_CTX_free(context);
            return NULL;
        }
    } else if (SSL_CTX_set_default_verify_paths(context) != 1) {
        SSL_CTX_free(context);
        return NULL;
    }

    SSL_CTX_set_verify(context, SSL_VERIFY_PEER, NULL);
    SSL_CTX_set_options(context, SSL_OP_NO_COMPRESSION);
    return context;
}

#ifdef _WIN32
static INIT_ONCE aither_tls_context_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK aither_initialize_tls_context(
    PINIT_ONCE once,
    PVOID parameter,
    PVOID *context
)
{
    (void)once;
    (void)parameter;
    (void)context;
    aither_shared_tls_context = aither_create_tls_context(NULL);
    return TRUE;
}

static SSL_CTX *aither_get_tls_context(void)
{
    if (!InitOnceExecuteOnce(
            &aither_tls_context_once,
            aither_initialize_tls_context,
            NULL,
            NULL
        )) {
        return NULL;
    }
    return aither_shared_tls_context;
}
#else
static pthread_once_t aither_tls_context_once = PTHREAD_ONCE_INIT;

static void aither_initialize_tls_context(void)
{
    aither_shared_tls_context = aither_create_tls_context(NULL);
}

static SSL_CTX *aither_get_tls_context(void)
{
    if (pthread_once(&aither_tls_context_once, aither_initialize_tls_context) != 0) {
        return NULL;
    }
    return aither_shared_tls_context;
}
#endif

static int aither_poll_socket(
    aither_socket socket_handle,
    short events,
    uint32_t timeout_ms
)
{
    int wait_ms = timeout_ms > (uint32_t)INT_MAX
        ? INT_MAX
        : (int)timeout_ms;
#ifdef _WIN32
    WSAPOLLFD descriptor;
    descriptor.fd = socket_handle;
    descriptor.events = events;
    descriptor.revents = 0;
    return WSAPoll(&descriptor, 1, wait_ms);
#else
    struct pollfd descriptor;
    descriptor.fd = socket_handle;
    descriptor.events = events;
    descriptor.revents = 0;
    return poll(&descriptor, 1, wait_ms);
#endif
}

uint64_t aither_transport_monotonic_ms(void)
{
#ifdef _WIN32
    return (uint64_t)GetTickCount64();
#else
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        return 0;
    }
    return (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_nsec / 1000000;
#endif
}

static int aither_cancel_token_is_cancelled(
    aither_transport_cancel_token *token
)
{
    if (token == NULL) {
        return 0;
    }
    aither_transport_cancel_token_lock(token);
    int cancelled = token->cancelled;
    aither_transport_cancel_token_unlock(token);
    return cancelled;
}

static int aither_cancel_token_attach(
    aither_transport_cancel_token *token,
    aither_socket socket_handle
)
{
    if (token == NULL) {
        return 1;
    }
    aither_transport_cancel_token_lock(token);
    int attached = !token->cancelled;
    if (attached) {
        token->socket_handle = (intptr_t)socket_handle;
    }
    aither_transport_cancel_token_unlock(token);
    return attached;
}

static void aither_cancel_token_detach(
    aither_transport_cancel_token *token,
    aither_socket socket_handle
)
{
    if (token == NULL) {
        return;
    }
    aither_transport_cancel_token_lock(token);
    if (token->socket_handle == (intptr_t)socket_handle) {
        token->socket_handle = -1;
    }
    aither_transport_cancel_token_unlock(token);
}

static uint32_t aither_remaining_timeout_ms(uint64_t deadline_ms)
{
    if (deadline_ms == 0) {
        return UINT32_MAX;
    }
    uint64_t now = aither_transport_monotonic_ms();
    if (now == 0 || now >= deadline_ms) {
        return 0;
    }
    uint64_t remaining = deadline_ms - now;
    return remaining > UINT32_MAX ? UINT32_MAX : (uint32_t)remaining;
}

static uint32_t aither_effective_timeout_ms(
    uint32_t timeout_ms,
    uint64_t deadline_ms
)
{
    uint32_t remaining = aither_remaining_timeout_ms(deadline_ms);
    if (remaining == 0) {
        return 0;
    }
    if (timeout_ms == 0 || timeout_ms > remaining) {
        return remaining;
    }
    return timeout_ms;
}

static int aither_set_nonblocking(aither_socket socket_handle)
{
#ifdef _WIN32
    u_long nonblocking = 1;
    return ioctlsocket(socket_handle, FIONBIO, &nonblocking) == 0;
#else
    int flags = fcntl(socket_handle, F_GETFL, 0);
    return flags >= 0
        && fcntl(socket_handle, F_SETFL, flags | O_NONBLOCK) == 0;
#endif
}

static int aither_set_blocking(aither_socket socket_handle)
{
#ifdef _WIN32
    u_long nonblocking = 0;
    return ioctlsocket(socket_handle, FIONBIO, &nonblocking) == 0;
#else
    int flags = fcntl(socket_handle, F_GETFL, 0);
    return flags >= 0
        && fcntl(socket_handle, F_SETFL, flags & ~O_NONBLOCK) == 0;
#endif
}

typedef enum {
    AITHER_TLS_CONNECT,
    AITHER_TLS_READ,
    AITHER_TLS_WRITE,
    AITHER_TLS_SHUTDOWN
} aither_tls_operation_type;

#ifndef _WIN32
/* Keep OpenSSL socket writes from delivering process-terminating SIGPIPE. */
typedef struct {
    sigset_t signal_set;
    sigset_t previous_mask;
    int was_pending;
} aither_tls_sigpipe_guard;

static int aither_tls_sigpipe_begin(aither_tls_sigpipe_guard *guard)
{
    if (sigemptyset(&guard->signal_set) != 0
        || sigaddset(&guard->signal_set, SIGPIPE) != 0) {
        return 0;
    }
    if (pthread_sigmask(
            SIG_BLOCK,
            &guard->signal_set,
            &guard->previous_mask
        ) != 0) {
        return 0;
    }

    sigset_t pending;
    if (sigpending(&pending) != 0) {
        (void)pthread_sigmask(SIG_SETMASK, &guard->previous_mask, NULL);
        return 0;
    }
    guard->was_pending = sigismember(&pending, SIGPIPE);
    if (guard->was_pending < 0) {
        (void)pthread_sigmask(SIG_SETMASK, &guard->previous_mask, NULL);
        return 0;
    }
    return 1;
}

static int aither_tls_sigpipe_end(
    aither_tls_sigpipe_guard *guard,
    int saved_errno
)
{
    int success = 1;
    if (!guard->was_pending) {
#ifdef __APPLE__
        /* macOS has no sigtimedwait. SIGPIPE is still blocked here, so a
         * pending one is consumed immediately by sigwait. */
        sigset_t pending;
        if (sigpending(&pending) != 0) {
            success = 0;
        } else if (sigismember(&pending, SIGPIPE) == 1) {
            int signal_number = 0;
            if (sigwait(&guard->signal_set, &signal_number) != 0) {
                success = 0;
            }
        }
#else
        struct timespec no_wait = { 0, 0 };
        int result;
        do {
            result = sigtimedwait(
                &guard->signal_set,
                NULL,
                &no_wait
            );
        } while (result < 0 && errno == EINTR);
        if (result < 0 && errno != EAGAIN) {
            success = 0;
        }
#endif
    }

    if (pthread_sigmask(
            SIG_SETMASK,
            &guard->previous_mask,
            NULL
        ) != 0) {
        success = 0;
    }
    errno = saved_errno;
    return success;
}
#endif

static int aither_tls_call(
    SSL *session,
    aither_tls_operation_type operation,
    const uint8_t *write_data,
    uint8_t *read_data,
    int size,
    int *out_result,
    int *out_error
)
{
#ifndef _WIN32
    aither_tls_sigpipe_guard guard;
    if (!aither_tls_sigpipe_begin(&guard)) {
        return 0;
    }
#endif

    int result;
    switch (operation) {
    case AITHER_TLS_CONNECT:
        result = SSL_connect(session);
        break;
    case AITHER_TLS_READ:
        result = SSL_read(session, read_data, size);
        break;
    case AITHER_TLS_WRITE:
        result = SSL_write(session, write_data, size);
        break;
    case AITHER_TLS_SHUTDOWN:
        result = SSL_shutdown(session);
        break;
    default:
#ifndef _WIN32
        (void)aither_tls_sigpipe_end(&guard, errno);
#endif
        return 0;
    }

    int saved_errno = errno;
    *out_result = result;
    *out_error = operation != AITHER_TLS_SHUTDOWN && result <= 0
        ? SSL_get_error(session, result)
        : SSL_ERROR_NONE;
#ifndef _WIN32
    if (!aither_tls_sigpipe_end(&guard, saved_errno)) {
        return 0;
    }
#else
    errno = saved_errno;
#endif
    return 1;
}

static aither_transport_status aither_tls_wait(
    aither_transport_channel *channel,
    short events,
    uint64_t operation_deadline_ms
)
{
    for (;;) {
        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        uint64_t now = aither_transport_monotonic_ms();
        if (now == 0 || now >= operation_deadline_ms) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        uint64_t operation_remaining = operation_deadline_ms - now;
        uint32_t total_remaining =
            aither_remaining_timeout_ms(channel->deadline_ms);
        if (total_remaining == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        if (operation_remaining > total_remaining) {
            operation_remaining = total_remaining;
        }
        uint32_t wait_ms = operation_remaining > AITHER_CANCEL_POLL_SLICE_MS
            ? AITHER_CANCEL_POLL_SLICE_MS
            : (uint32_t)operation_remaining;
        int result = aither_poll_socket(channel->socket, events, wait_ms);
        if (result > 0) {
            return AITHER_TRANSPORT_OK;
        }
        if (result == 0) {
            continue;
        }
#ifdef _WIN32
        if (WSAGetLastError() != WSAEINTR) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
#else
        if (errno != EINTR) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
#endif
    }
}

static aither_transport_status aither_tls_operation(
    aither_transport_channel *channel,
    int writing,
    const uint8_t *write_data,
    uint8_t *read_data,
    size_t size,
    uint32_t timeout_ms,
    size_t *transferred
)
{
    uint64_t started_ms = aither_transport_monotonic_ms();
    if (started_ms == 0 || started_ms > UINT64_MAX - timeout_ms) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    uint64_t operation_deadline_ms = started_ms + timeout_ms;
    size_t request_size = size > INT_MAX ? INT_MAX : size;

    for (;;) {
        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        uint64_t now = aither_transport_monotonic_ms();
        if (now == 0
            || now >= operation_deadline_ms
            || aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        /* Slice the blocking SSL call the same way as plain recv so
           cancellation is observed within the slice; the loop above
           re-checks the real deadlines after every slice. */
        uint64_t slice_ms = operation_deadline_ms - now;
        uint32_t total_remaining_ms =
            aither_remaining_timeout_ms(channel->deadline_ms);
        if (slice_ms > total_remaining_ms) {
            slice_ms = total_remaining_ms;
        }
        if (slice_ms > AITHER_CANCEL_POLL_SLICE_MS) {
            slice_ms = AITHER_CANCEL_POLL_SLICE_MS;
        }
        if (aither_set_socket_timeouts(
                channel->socket, (uint32_t)slice_ms)
            != AITHER_TRANSPORT_OK) {
            return AITHER_TRANSPORT_IO_ERROR;
        }

        int result = 0;
        int ssl_error = SSL_ERROR_NONE;
        if (!aither_tls_call(
                channel->tls_session,
                writing ? AITHER_TLS_WRITE : AITHER_TLS_READ,
                write_data,
                read_data,
                (int)request_size,
                &result,
                &ssl_error
            )) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
        if (result > 0) {
            if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
                return AITHER_TRANSPORT_CANCELLED;
            }
            if (aither_transport_monotonic_ms() >= operation_deadline_ms
                || aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
                return AITHER_TRANSPORT_TIMEOUT;
            }
            *transferred = (size_t)result;
            return AITHER_TRANSPORT_OK;
        }

        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        if (aither_transport_monotonic_ms() >= operation_deadline_ms
            || aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        if (ssl_error == SSL_ERROR_ZERO_RETURN && !writing) {
            return AITHER_TRANSPORT_EOF;
        }
        if (ssl_error == SSL_ERROR_WANT_READ || ssl_error == SSL_ERROR_WANT_WRITE) {
            aither_transport_status status = aither_tls_wait(
                channel,
                ssl_error == SSL_ERROR_WANT_READ
                    ? AITHER_POLL_READ
                    : AITHER_POLL_WRITE,
                operation_deadline_ms
            );
            if (status != AITHER_TRANSPORT_OK) {
                return status;
            }
            continue;
        }
        return AITHER_TRANSPORT_IO_ERROR;
    }
}

static aither_transport_status aither_tls_handshake(
    aither_transport_channel *channel,
    uint32_t timeout_ms
)
{
    uint64_t started_ms = aither_transport_monotonic_ms();
    if (started_ms == 0 || started_ms > UINT64_MAX - timeout_ms) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    uint64_t operation_deadline_ms = started_ms + timeout_ms;

    for (;;) {
        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        uint64_t now = aither_transport_monotonic_ms();
        if (now == 0
            || now >= operation_deadline_ms
            || aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        uint64_t slice_ms = operation_deadline_ms - now;
        uint32_t total_remaining_ms =
            aither_remaining_timeout_ms(channel->deadline_ms);
        if (slice_ms > total_remaining_ms) {
            slice_ms = total_remaining_ms;
        }
        if (slice_ms > AITHER_CANCEL_POLL_SLICE_MS) {
            slice_ms = AITHER_CANCEL_POLL_SLICE_MS;
        }
        if (aither_set_socket_timeouts(
                channel->socket, (uint32_t)slice_ms)
            != AITHER_TRANSPORT_OK) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
        int result = 0;
        int ssl_error = SSL_ERROR_NONE;
        if (!aither_tls_call(
                channel->tls_session,
                AITHER_TLS_CONNECT,
                NULL,
                NULL,
                0,
                &result,
                &ssl_error
            )) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
        if (result == 1) {
            if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
                return AITHER_TRANSPORT_CANCELLED;
            }
            if (aither_transport_monotonic_ms() >= operation_deadline_ms
                || aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
                return AITHER_TRANSPORT_TIMEOUT;
            }
            return AITHER_TRANSPORT_OK;
        }
        if (ssl_error == SSL_ERROR_WANT_READ || ssl_error == SSL_ERROR_WANT_WRITE) {
            aither_transport_status status = aither_tls_wait(
                channel,
                ssl_error == SSL_ERROR_WANT_READ
                    ? AITHER_POLL_READ
                    : AITHER_POLL_WRITE,
                operation_deadline_ms
            );
            if (status != AITHER_TRANSPORT_OK) {
                return status;
            }
            continue;
        }
        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        if (aither_transport_monotonic_ms() >= operation_deadline_ms
            || aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        return AITHER_TRANSPORT_TLS_ERROR;
    }
}

static int aither_is_timeout_error(int error_code)
{
#ifdef _WIN32
    return error_code == WSAETIMEDOUT
        || error_code == WSAEWOULDBLOCK;
#else
    return error_code == ETIMEDOUT
        || error_code == EAGAIN
        || error_code == EWOULDBLOCK;
#endif
}

static aither_transport_status aither_set_socket_timeouts(
    aither_socket socket_handle,
    uint32_t timeout_ms
)
{
#ifdef _WIN32
    DWORD timeout = (DWORD)timeout_ms;
    if (setsockopt(socket_handle, SOL_SOCKET, SO_RCVTIMEO,
            (const char *)&timeout, sizeof(timeout)) != 0
        || setsockopt(socket_handle, SOL_SOCKET, SO_SNDTIMEO,
            (const char *)&timeout, sizeof(timeout)) != 0) {
        return AITHER_TRANSPORT_IO_ERROR;
    }
#else
    struct timeval timeout;
    timeout.tv_sec = (long)(timeout_ms / 1000);
    timeout.tv_usec = (long)((timeout_ms % 1000) * 1000);
    if (setsockopt(socket_handle, SOL_SOCKET, SO_RCVTIMEO,
            &timeout, sizeof(timeout)) != 0
        || setsockopt(socket_handle, SOL_SOCKET, SO_SNDTIMEO,
            &timeout, sizeof(timeout)) != 0) {
        return AITHER_TRANSPORT_IO_ERROR;
    }
#endif
    return AITHER_TRANSPORT_OK;
}

static aither_transport_status aither_connect_with_timeout(
    aither_socket socket_handle,
    const struct addrinfo *address,
    uint32_t timeout_ms,
    aither_transport_cancel_token *cancel_token
)
{
    uint64_t deadline_ms = aither_transport_monotonic_ms() + timeout_ms;
#ifdef _WIN32
    u_long nonblocking = 1;
    if (ioctlsocket(socket_handle, FIONBIO, &nonblocking) != 0) {
        return AITHER_TRANSPORT_CONNECT_ERROR;
    }

    int connect_result = connect(
        socket_handle,
        address->ai_addr,
        (int)address->ai_addrlen
    );
    if (connect_result != 0) {
        int error_code = WSAGetLastError();
        if (error_code != WSAEWOULDBLOCK
            && error_code != WSAEINPROGRESS
            && error_code != WSAEINVAL) {
            return AITHER_TRANSPORT_CONNECT_ERROR;
        }

        int select_result = 0;
        while (select_result == 0) {
            if (aither_cancel_token_is_cancelled(cancel_token)) {
                return AITHER_TRANSPORT_CANCELLED;
            }
            uint32_t remaining_ms = aither_remaining_timeout_ms(deadline_ms);
            if (remaining_ms == 0) {
                return AITHER_TRANSPORT_TIMEOUT;
            }
            uint32_t wait_ms = remaining_ms > 100 ? 100 : remaining_ms;
            select_result = aither_poll_socket(
                socket_handle,
                AITHER_POLL_WRITE,
                wait_ms
            );
            if (select_result < 0) {
                return aither_cancel_token_is_cancelled(cancel_token)
                    ? AITHER_TRANSPORT_CANCELLED
                    : AITHER_TRANSPORT_CONNECT_ERROR;
            }
        }

        if (aither_cancel_token_is_cancelled(cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        int socket_error = 0;
        int socket_error_size = sizeof(socket_error);
        if (getsockopt(socket_handle, SOL_SOCKET, SO_ERROR,
                (char *)&socket_error, &socket_error_size) != 0
            || socket_error != 0) {
            return AITHER_TRANSPORT_CONNECT_ERROR;
        }
    }

    nonblocking = 0;
    if (ioctlsocket(socket_handle, FIONBIO, &nonblocking) != 0) {
        return AITHER_TRANSPORT_CONNECT_ERROR;
    }
#else
    int original_flags = fcntl(socket_handle, F_GETFL, 0);
    if (original_flags < 0
        || fcntl(socket_handle, F_SETFL, original_flags | O_NONBLOCK) < 0) {
        return AITHER_TRANSPORT_CONNECT_ERROR;
    }

    int connect_result = connect(
        socket_handle,
        address->ai_addr,
        address->ai_addrlen
    );
    if (connect_result != 0 && errno != EINPROGRESS) {
        fcntl(socket_handle, F_SETFL, original_flags);
        return AITHER_TRANSPORT_CONNECT_ERROR;
    }

    if (connect_result != 0) {
        int select_result = 0;
        while (select_result == 0) {
            if (aither_cancel_token_is_cancelled(cancel_token)) {
                fcntl(socket_handle, F_SETFL, original_flags);
                return AITHER_TRANSPORT_CANCELLED;
            }
            uint32_t remaining_ms = aither_remaining_timeout_ms(deadline_ms);
            if (remaining_ms == 0) {
                fcntl(socket_handle, F_SETFL, original_flags);
                return AITHER_TRANSPORT_TIMEOUT;
            }
            uint32_t wait_ms = remaining_ms > 100 ? 100 : remaining_ms;
            select_result = aither_poll_socket(
                socket_handle,
                AITHER_POLL_WRITE,
                wait_ms
            );
            if (select_result < 0) {
                fcntl(socket_handle, F_SETFL, original_flags);
                return aither_cancel_token_is_cancelled(cancel_token)
                    ? AITHER_TRANSPORT_CANCELLED
                    : AITHER_TRANSPORT_CONNECT_ERROR;
            }
        }

        if (aither_cancel_token_is_cancelled(cancel_token)) {
            fcntl(socket_handle, F_SETFL, original_flags);
            return AITHER_TRANSPORT_CANCELLED;
        }
        int socket_error = 0;
        socklen_t socket_error_size = sizeof(socket_error);
        if (getsockopt(socket_handle, SOL_SOCKET, SO_ERROR,
                &socket_error, &socket_error_size) != 0
            || socket_error != 0) {
            fcntl(socket_handle, F_SETFL, original_flags);
            return AITHER_TRANSPORT_CONNECT_ERROR;
        }
    }

    if (fcntl(socket_handle, F_SETFL, original_flags) < 0) {
        return AITHER_TRANSPORT_CONNECT_ERROR;
    }
#endif

    return AITHER_TRANSPORT_OK;
}

aither_transport_status aither_transport_tcp_open(
    const char *host,
    uint16_t port,
    uint32_t timeout_ms,
    aither_transport_channel **out_channel
)
{
    return aither_transport_tcp_open_with_options(
        host,
        port,
        timeout_ms,
        0,
        NULL,
        out_channel
    );
}

aither_transport_status aither_transport_channel_tls_channel_binding(
    aither_transport_channel *channel,
    uint8_t *out,
    size_t out_capacity,
    size_t *out_size
)
{
    if (channel == NULL || channel->tls_session == NULL) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    X509 *certificate = SSL_get1_peer_certificate(channel->tls_session);
    if (certificate == NULL) {
        return AITHER_TRANSPORT_TLS_ERROR;
    }
    int digest_nid = NID_undef;
    int signature_nid = X509_get_signature_nid(certificate);
    if (signature_nid == NID_undef
        || OBJ_find_sigid_algs(signature_nid, &digest_nid, NULL) != 1
        || digest_nid == NID_md5
        || digest_nid == NID_sha1) {
        digest_nid = NID_sha256;
    }
    const EVP_MD *digest = EVP_get_digestbynid(digest_nid);
    unsigned char hash[EVP_MAX_MD_SIZE];
    unsigned int hash_size = 0;
    int hashed = digest != NULL
        && X509_digest(certificate, digest, hash, &hash_size) == 1;
    X509_free(certificate);
    if (!hashed || hash_size == 0) {
        return AITHER_TRANSPORT_TLS_ERROR;
    }
    if (out_size != NULL) {
        *out_size = hash_size;
    }
    if (out == NULL || out_capacity < hash_size) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    memcpy(out, hash, hash_size);
    return AITHER_TRANSPORT_OK;
}

aither_transport_status aither_transport_tcp_listen(
    const char *host,
    uint16_t port,
    int backlog,
    aither_transport_listener **out_listener
)
{
    if (host == NULL || host[0] == '\0'
        || backlog <= 0
        || out_listener == NULL) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    *out_listener = NULL;

#ifdef _WIN32
    WSADATA winsock_data;
    if (WSAStartup(MAKEWORD(2, 2), &winsock_data) != 0) {
        return AITHER_TRANSPORT_IO_ERROR;
    }
#endif

    char port_text[6];
    snprintf(port_text, sizeof(port_text), "%u", (unsigned int)port);

    struct addrinfo hints;
    struct addrinfo *addresses = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    if (getaddrinfo(host, port_text, &hints, &addresses) != 0) {
#ifdef _WIN32
        WSACleanup();
#endif
        return AITHER_TRANSPORT_RESOLVE_ERROR;
    }

    aither_socket listening_socket = AITHER_INVALID_SOCKET;
    for (struct addrinfo *address = addresses;
         address != NULL;
         address = address->ai_next) {
        aither_socket socket_handle = socket(
            address->ai_family,
            address->ai_socktype,
            address->ai_protocol
        );
        if (socket_handle == AITHER_INVALID_SOCKET) {
            continue;
        }

        int option = 1;
#ifdef _WIN32
        int option_result = setsockopt(
            socket_handle,
            SOL_SOCKET,
            SO_EXCLUSIVEADDRUSE,
            (const char *)&option,
            sizeof(option)
        );
#else
        int option_result = setsockopt(
            socket_handle,
            SOL_SOCKET,
            SO_REUSEADDR,
            &option,
            sizeof(option)
        );
#endif
        if (option_result != 0
            || bind(socket_handle, address->ai_addr,
                (int)address->ai_addrlen) != 0
            || listen(socket_handle, backlog) != 0) {
            aither_close_socket(socket_handle);
            continue;
        }
        listening_socket = socket_handle;
        break;
    }
    freeaddrinfo(addresses);

    if (listening_socket == AITHER_INVALID_SOCKET) {
#ifdef _WIN32
        WSACleanup();
#endif
        return AITHER_TRANSPORT_IO_ERROR;
    }

    aither_transport_listener *listener =
        (aither_transport_listener *)malloc(sizeof(*listener));
    if (listener == NULL) {
        aither_close_socket(listening_socket);
#ifdef _WIN32
        WSACleanup();
#endif
        return AITHER_TRANSPORT_OUT_OF_MEMORY;
    }
    listener->socket = listening_socket;
#ifdef _WIN32
    listener->winsock_started = 1;
#endif
    *out_listener = listener;
    return AITHER_TRANSPORT_OK;
}

aither_transport_status aither_transport_listener_accept(
    aither_transport_listener *listener,
    uint32_t wait_timeout_ms,
    uint32_t channel_timeout_ms,
    aither_transport_channel **out_channel
)
{
    if (listener == NULL || channel_timeout_ms == 0 || out_channel == NULL) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    *out_channel = NULL;

    int poll_result = aither_poll_socket(
        listener->socket,
        AITHER_POLL_READ,
        wait_timeout_ms
    );
#ifdef _WIN32
    if (poll_result == SOCKET_ERROR) {
        if (WSAGetLastError() == WSAEINTR) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        return AITHER_TRANSPORT_IO_ERROR;
    }
#else
    if (poll_result < 0) {
        if (errno == EINTR) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        return AITHER_TRANSPORT_IO_ERROR;
    }
#endif
    if (poll_result == 0) {
        return AITHER_TRANSPORT_TIMEOUT;
    }

    aither_socket accepted_socket = accept(listener->socket, NULL, NULL);
    if (accepted_socket == AITHER_INVALID_SOCKET) {
#ifdef _WIN32
        int error = WSAGetLastError();
        return error == WSAEINTR || error == WSAEWOULDBLOCK
            ? AITHER_TRANSPORT_TIMEOUT
            : AITHER_TRANSPORT_IO_ERROR;
#else
        return errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK
            ? AITHER_TRANSPORT_TIMEOUT
            : AITHER_TRANSPORT_IO_ERROR;
#endif
    }

#ifdef _WIN32
    WSADATA winsock_data;
    if (WSAStartup(MAKEWORD(2, 2), &winsock_data) != 0) {
        aither_close_socket(accepted_socket);
        return AITHER_TRANSPORT_IO_ERROR;
    }
#endif

    aither_transport_channel *channel =
        (aither_transport_channel *)malloc(sizeof(*channel));
    if (channel == NULL) {
        aither_close_socket(accepted_socket);
#ifdef _WIN32
        WSACleanup();
#endif
        return AITHER_TRANSPORT_OUT_OF_MEMORY;
    }
    channel->socket = accepted_socket;
    channel->timeout_ms = channel_timeout_ms;
    channel->deadline_ms = 0;
    channel->cancel_token = NULL;
    channel->tls_session = NULL;
    channel->tls_context = NULL;
#ifdef _WIN32
    channel->winsock_started = 1;
#endif
    *out_channel = channel;
    return AITHER_TRANSPORT_OK;
}

aither_transport_status aither_transport_listener_port(
    aither_transport_listener *listener,
    uint16_t *out_port
)
{
    if (listener == NULL || out_port == NULL) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    struct sockaddr_storage address;
#ifdef _WIN32
    int address_size = (int)sizeof(address);
    if (getsockname(listener->socket, (struct sockaddr *)&address,
            &address_size) != 0) {
        return AITHER_TRANSPORT_IO_ERROR;
    }
#else
    socklen_t address_size = (socklen_t)sizeof(address);
    if (getsockname(listener->socket, (struct sockaddr *)&address,
            &address_size) != 0) {
        return AITHER_TRANSPORT_IO_ERROR;
    }
#endif
    if (address.ss_family == AF_INET) {
        *out_port = ntohs(((struct sockaddr_in *)&address)->sin_port);
    } else if (address.ss_family == AF_INET6) {
        *out_port = ntohs(((struct sockaddr_in6 *)&address)->sin6_port);
    } else {
        return AITHER_TRANSPORT_IO_ERROR;
    }
    return AITHER_TRANSPORT_OK;
}

void aither_transport_listener_close(aither_transport_listener *listener)
{
    if (listener == NULL) {
        return;
    }
    aither_close_socket(listener->socket);
#ifdef _WIN32
    if (listener->winsock_started) {
        WSACleanup();
    }
#endif
    free(listener);
}

aither_transport_status aither_transport_tcp_open_with_options(
    const char *host,
    uint16_t port,
    uint32_t timeout_ms,
    uint32_t total_timeout_ms,
    aither_transport_cancel_token *cancel_token,
    aither_transport_channel **out_channel
)
{
    if (host == NULL || host[0] == '\0'
        || port == 0
        || timeout_ms == 0
        || (cancel_token != NULL && total_timeout_ms == 0)
        || out_channel == NULL) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    *out_channel = NULL;
    uint64_t deadline_ms = 0;
    if (total_timeout_ms > 0) {
        uint64_t started_at_ms = aither_transport_monotonic_ms();
        if (started_at_ms == 0) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
        deadline_ms = started_at_ms + total_timeout_ms;
    }
    if (aither_cancel_token_is_cancelled(cancel_token)) {
        return AITHER_TRANSPORT_CANCELLED;
    }

#ifdef _WIN32
    WSADATA winsock_data;
    if (WSAStartup(MAKEWORD(2, 2), &winsock_data) != 0) {
        return AITHER_TRANSPORT_IO_ERROR;
    }
#endif

    char port_text[6];
    snprintf(port_text, sizeof(port_text), "%u", (unsigned int)port);

    struct addrinfo hints;
    struct addrinfo *addresses = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    if (getaddrinfo(host, port_text, &hints, &addresses) != 0) {
        aither_transport_status status = AITHER_TRANSPORT_RESOLVE_ERROR;
        if (aither_cancel_token_is_cancelled(cancel_token)) {
            status = AITHER_TRANSPORT_CANCELLED;
        } else if (aither_remaining_timeout_ms(deadline_ms) == 0) {
            status = AITHER_TRANSPORT_TIMEOUT;
        }
#ifdef _WIN32
        WSACleanup();
#endif
        return status;
    }

    int was_cancelled = aither_cancel_token_is_cancelled(cancel_token);
    int timed_out = aither_remaining_timeout_ms(deadline_ms) == 0;
    if (was_cancelled || timed_out) {
        aither_transport_status status = was_cancelled
            ? AITHER_TRANSPORT_CANCELLED
            : AITHER_TRANSPORT_TIMEOUT;
        freeaddrinfo(addresses);
#ifdef _WIN32
        WSACleanup();
#endif
        return status;
    }

    aither_socket connected_socket = AITHER_INVALID_SOCKET;
    aither_transport_status last_status = AITHER_TRANSPORT_CONNECT_ERROR;
    for (struct addrinfo *address = addresses;
         address != NULL;
         address = address->ai_next) {
        if (aither_cancel_token_is_cancelled(cancel_token)) {
            last_status = AITHER_TRANSPORT_CANCELLED;
            break;
        }
        uint32_t connect_timeout_ms =
            aither_effective_timeout_ms(timeout_ms, deadline_ms);
        if (connect_timeout_ms == 0) {
            last_status = AITHER_TRANSPORT_TIMEOUT;
            break;
        }
        aither_socket socket_handle = socket(
            address->ai_family,
            address->ai_socktype,
            address->ai_protocol
        );
        if (socket_handle == AITHER_INVALID_SOCKET) {
            continue;
        }

        if (!aither_cancel_token_attach(cancel_token, socket_handle)) {
            aither_close_socket(socket_handle);
            last_status = AITHER_TRANSPORT_CANCELLED;
            break;
        }
        last_status = aither_connect_with_timeout(
            socket_handle,
            address,
            connect_timeout_ms,
            cancel_token
        );
        if (aither_cancel_token_is_cancelled(cancel_token)) {
            last_status = AITHER_TRANSPORT_CANCELLED;
        }
        if (last_status == AITHER_TRANSPORT_OK) {
            uint32_t operation_timeout_ms =
                aither_effective_timeout_ms(timeout_ms, deadline_ms);
            last_status = operation_timeout_ms == 0
                ? AITHER_TRANSPORT_TIMEOUT
                : aither_set_socket_timeouts(socket_handle, operation_timeout_ms);
            if (last_status == AITHER_TRANSPORT_OK) {
                connected_socket = socket_handle;
                break;
            }
        }
        aither_cancel_token_detach(cancel_token, socket_handle);
        aither_close_socket(socket_handle);
    }
    freeaddrinfo(addresses);

    if (connected_socket == AITHER_INVALID_SOCKET) {
#ifdef _WIN32
        WSACleanup();
#endif
        return last_status;
    }

    aither_transport_channel *channel =
        (aither_transport_channel *)malloc(sizeof(*channel));
    if (channel == NULL) {
        aither_cancel_token_detach(cancel_token, connected_socket);
        aither_close_socket(connected_socket);
#ifdef _WIN32
        WSACleanup();
#endif
        return AITHER_TRANSPORT_OUT_OF_MEMORY;
    }

    channel->socket = connected_socket;
    channel->timeout_ms = timeout_ms;
    channel->deadline_ms = deadline_ms;
    channel->cancel_token = cancel_token;
    channel->tls_session = NULL;
    channel->tls_context = NULL;
#ifdef _WIN32
    channel->winsock_started = 1;
#endif
    *out_channel = channel;
    return AITHER_TRANSPORT_OK;
}

/*
 * Attaches a TLS session to a connected plain channel and runs the
 * handshake. Arguments are assumed validated by the caller. On failure
 * the session and any dedicated context are detached again and the
 * socket is restored to blocking mode, so the channel is left plain.
 */
static aither_transport_status aither_channel_start_tls(
    aither_transport_channel *channel,
    const char *host,
    int verify_peer,
    const char *ca_file,
    uint32_t timeout_ms
)
{
    SSL_CTX *tls_context = NULL;
    SSL_CTX *owned_context = NULL;
    if (ca_file != NULL) {
        owned_context = aither_create_tls_context(ca_file);
        tls_context = owned_context;
    } else {
        tls_context = aither_get_tls_context();
    }
    if (tls_context == NULL) {
        return AITHER_TRANSPORT_TLS_ERROR;
    }

    SSL *tls_session = SSL_new(tls_context);
    if (tls_session == NULL
        || SSL_set_fd(tls_session, (int)channel->socket) != 1) {
        if (tls_session != NULL) {
            SSL_free(tls_session);
        }
        if (owned_context != NULL) {
            SSL_CTX_free(owned_context);
        }
        return AITHER_TRANSPORT_TLS_ERROR;
    }
    channel->tls_session = tls_session;
    channel->tls_context = owned_context;

    SSL_set_verify(
        tls_session,
        verify_peer ? SSL_VERIFY_PEER : SSL_VERIFY_NONE,
        NULL
    );

    struct in_addr ipv4_address;
    struct in6_addr ipv6_address;
    int is_ip_address = inet_pton(AF_INET, host, &ipv4_address) == 1
        || inet_pton(AF_INET6, host, &ipv6_address) == 1;
    aither_transport_status status = AITHER_TRANSPORT_OK;
    if (is_ip_address) {
        if (verify_peer
            && X509_VERIFY_PARAM_set1_ip_asc(
                SSL_get0_param(tls_session),
                host
            ) != 1) {
            status = AITHER_TRANSPORT_TLS_ERROR;
        }
    } else {
        if (verify_peer) {
            SSL_set_hostflags(
                tls_session,
                X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS
            );
            if (SSL_set1_host(tls_session, host) != 1) {
                status = AITHER_TRANSPORT_TLS_ERROR;
            }
        }
        if (status == AITHER_TRANSPORT_OK
            && SSL_set_tlsext_host_name(tls_session, host) != 1) {
            status = AITHER_TRANSPORT_TLS_ERROR;
        }
    }

    int nonblocking = 0;
    if (status == AITHER_TRANSPORT_OK) {
        if (!aither_set_nonblocking(channel->socket)) {
            status = AITHER_TRANSPORT_IO_ERROR;
        } else {
            nonblocking = 1;
            status = aither_tls_handshake(channel, timeout_ms);
        }
    }
    if (status != AITHER_TRANSPORT_OK) {
        SSL_free(channel->tls_session);
        channel->tls_session = NULL;
        if (channel->tls_context != NULL) {
            SSL_CTX_free(channel->tls_context);
            channel->tls_context = NULL;
        }
        if (nonblocking) {
            (void)aither_set_blocking(channel->socket);
        }
        return status;
    }
    return AITHER_TRANSPORT_OK;
}

aither_transport_status aither_transport_channel_start_tls(
    aither_transport_channel *channel,
    const char *host,
    int verify_peer,
    const char *ca_file,
    uint32_t timeout_ms
)
{
    if (channel == NULL
        || host == NULL || host[0] == '\0'
        || channel->tls_session != NULL
        || (ca_file != NULL && ca_file[0] == '\0')) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    if (timeout_ms == 0) {
        timeout_ms = channel->timeout_ms;
    }
    return aither_channel_start_tls(
        channel,
        host,
        verify_peer,
        ca_file,
        timeout_ms
    );
}

aither_transport_status aither_transport_tls_open_with_options(
    const char *host,
    uint16_t port,
    uint32_t timeout_ms,
    uint32_t total_timeout_ms,
    aither_transport_cancel_token *cancel_token,
    aither_transport_channel **out_channel
)
{
    if (out_channel == NULL) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    *out_channel = NULL;

    aither_transport_channel *channel = NULL;
    aither_transport_status status = aither_transport_tcp_open_with_options(
        host,
        port,
        timeout_ms,
        total_timeout_ms,
        cancel_token,
        &channel
    );
    if (status != AITHER_TRANSPORT_OK) {
        return status;
    }

    status = aither_channel_start_tls(channel, host, 1, NULL, timeout_ms);
    if (status != AITHER_TRANSPORT_OK) {
        aither_transport_channel_close(channel);
        return status;
    }

    *out_channel = channel;
    return AITHER_TRANSPORT_OK;
}

aither_transport_status aither_transport_channel_send(
    aither_transport_channel *channel,
    const uint8_t *data,
    size_t size
)
{
    return aither_transport_channel_send_with_timeout(
        channel,
        data,
        size,
        channel == NULL ? 0 : channel->timeout_ms
    );
}

aither_transport_status aither_transport_channel_send_with_timeout(
    aither_transport_channel *channel,
    const uint8_t *data,
    size_t size,
    uint32_t timeout_ms
)
{
    if (channel == NULL || (data == NULL && size != 0)) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    if (timeout_ms == 0) {
        timeout_ms = channel->timeout_ms;
    }
    uint64_t operation_started_ms = aither_transport_monotonic_ms();
    if (operation_started_ms == 0
        || operation_started_ms > UINT64_MAX - timeout_ms) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    uint64_t operation_deadline_ms = operation_started_ms + timeout_ms;

    size_t sent = 0;
    while (sent < size) {
        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        uint32_t operation_timeout_ms =
            aither_remaining_timeout_ms(operation_deadline_ms);
        uint32_t total_timeout_ms =
            aither_remaining_timeout_ms(channel->deadline_ms);
        if (operation_timeout_ms == 0 || total_timeout_ms == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        if (operation_timeout_ms > total_timeout_ms) {
            operation_timeout_ms = total_timeout_ms;
        }
        if (channel->tls_session != NULL) {
            size_t written = 0;
            aither_transport_status status = aither_tls_operation(
                channel,
                1,
                data + sent,
                NULL,
                size - sent,
                operation_timeout_ms,
                &written
            );
            if (status != AITHER_TRANSPORT_OK) {
                return status;
            }
            sent += written;
            if (aither_remaining_timeout_ms(operation_deadline_ms) == 0
                || aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
                return AITHER_TRANSPORT_TIMEOUT;
            }
            continue;
        }
        aither_transport_status timeout_status =
            aither_set_socket_timeouts(channel->socket, operation_timeout_ms);
        if (timeout_status != AITHER_TRANSPORT_OK) {
            return timeout_status;
        }
#ifdef _WIN32
        size_t remaining = size - sent;
        int chunk_size = remaining > INT_MAX ? INT_MAX : (int)remaining;
        int result = send(
            channel->socket,
            (const char *)data + sent,
            chunk_size,
            0
        );
        if (result == SOCKET_ERROR) {
            int error_code = WSAGetLastError();
            if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
                return AITHER_TRANSPORT_CANCELLED;
            }
            return aither_is_timeout_error(error_code)
                ? AITHER_TRANSPORT_TIMEOUT
                : AITHER_TRANSPORT_IO_ERROR;
        }
#else
        ssize_t result = send(
            channel->socket,
            data + sent,
            size - sent,
#ifdef MSG_NOSIGNAL
            MSG_NOSIGNAL
#else
            0
#endif
        );
        if (result < 0) {
            if (errno == EINTR) {
                continue;
            }
            if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
                return AITHER_TRANSPORT_CANCELLED;
            }
            return aither_is_timeout_error(errno)
                ? AITHER_TRANSPORT_TIMEOUT
                : AITHER_TRANSPORT_IO_ERROR;
        }
#endif
        if (result == 0) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
        sent += (size_t)result;
        if (aither_remaining_timeout_ms(operation_deadline_ms) == 0
            || aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
    }

    return aither_remaining_timeout_ms(operation_deadline_ms) == 0
            || aither_remaining_timeout_ms(channel->deadline_ms) == 0
        ? AITHER_TRANSPORT_TIMEOUT
        : AITHER_TRANSPORT_OK;
}

aither_transport_status aither_transport_channel_receive(
    aither_transport_channel *channel,
    uint8_t *buffer,
    size_t capacity,
    uint32_t timeout_ms,
    size_t *received
)
{
    if (channel == NULL
        || buffer == NULL
        || capacity == 0
        || received == NULL) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    *received = 0;
    if (timeout_ms == 0) {
        timeout_ms = channel->timeout_ms;
    }
    uint64_t operation_started_ms = aither_transport_monotonic_ms();
    if (operation_started_ms == 0
        || operation_started_ms > UINT64_MAX - timeout_ms) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    uint64_t operation_deadline_ms = operation_started_ms + timeout_ms;
    if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
        return AITHER_TRANSPORT_CANCELLED;
    }
    size_t received_size = 0;
    for (;;) {
        uint64_t now = aither_transport_monotonic_ms();
        if (now == 0 || now >= operation_deadline_ms) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        uint32_t operation_remaining = (uint32_t)(
            operation_deadline_ms - now > UINT32_MAX
                ? UINT32_MAX
                : operation_deadline_ms - now
        );
        uint32_t total_remaining =
            aither_remaining_timeout_ms(channel->deadline_ms);
        if (total_remaining == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        uint32_t operation_timeout_ms = operation_remaining < total_remaining
            ? operation_remaining
            : total_remaining;
        /* Slice the blocking wait so cancellation is observed within
           AITHER_CANCEL_POLL_SLICE_MS; the loop re-checks the real
           operation deadline above, so timeout semantics are kept. */
        uint32_t slice_timeout_ms =
            operation_timeout_ms > AITHER_CANCEL_POLL_SLICE_MS
                ? AITHER_CANCEL_POLL_SLICE_MS
                : operation_timeout_ms;
        if (channel->tls_session != NULL) {
            aither_transport_status status = aither_tls_operation(
                channel,
                0,
                NULL,
                buffer,
                capacity,
                operation_timeout_ms,
                &received_size
            );
            if (status == AITHER_TRANSPORT_EOF) {
                received_size = 0;
                break;
            }
            if (status != AITHER_TRANSPORT_OK) {
                return status;
            }
            break;
        }
#ifdef _WIN32
        DWORD timeout = (DWORD)slice_timeout_ms;
        if (setsockopt(channel->socket, SOL_SOCKET, SO_RCVTIMEO,
                (const char *)&timeout, sizeof(timeout)) != 0) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
        size_t read_size = capacity > INT_MAX ? INT_MAX : capacity;
        int result = recv(channel->socket, (char *)buffer, (int)read_size, 0);
        if (result == SOCKET_ERROR) {
            int error_code = WSAGetLastError();
            if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
                return AITHER_TRANSPORT_CANCELLED;
            }
            if (!aither_is_timeout_error(error_code)) {
                return AITHER_TRANSPORT_IO_ERROR;
            }
        } else {
            received_size = (size_t)result;
            break;
        }
#else
        struct timeval timeout;
        timeout.tv_sec = (long)(slice_timeout_ms / 1000);
        timeout.tv_usec = (long)((slice_timeout_ms % 1000) * 1000);
        if (setsockopt(channel->socket, SOL_SOCKET, SO_RCVTIMEO,
                &timeout, sizeof(timeout)) != 0) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
        ssize_t result = recv(channel->socket, buffer, capacity, 0);
        if (result < 0) {
            if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
                return AITHER_TRANSPORT_CANCELLED;
            }
            if (errno != EINTR && !aither_is_timeout_error(errno)) {
                return AITHER_TRANSPORT_IO_ERROR;
            }
        } else {
            received_size = (size_t)result;
            break;
        }
#endif
    }

    if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
        return AITHER_TRANSPORT_CANCELLED;
    }
    if (aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
        return AITHER_TRANSPORT_TIMEOUT;
    }
    if (received_size == 0) {
        return AITHER_TRANSPORT_EOF;
    }

    *received = received_size;
    return AITHER_TRANSPORT_OK;
}

aither_transport_status aither_transport_channel_try_receive(
    aither_transport_channel *channel,
    uint8_t *buffer,
    size_t capacity,
    size_t *received
)
{
    if (channel == NULL || buffer == NULL || capacity == 0 || received == NULL
        || channel->tls_session != NULL) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    *received = 0;
    if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
        return AITHER_TRANSPORT_CANCELLED;
    }

#ifdef _WIN32
    fd_set readable;
    FD_ZERO(&readable);
    FD_SET(channel->socket, &readable);
    struct timeval no_wait = { 0, 0 };
    int ready = select(0, &readable, NULL, NULL, &no_wait);
    if (ready == SOCKET_ERROR) {
        return AITHER_TRANSPORT_IO_ERROR;
    }
    if (ready == 0) {
        return AITHER_TRANSPORT_TIMEOUT;
    }
    int result = recv(
        channel->socket,
        (char *)buffer,
        capacity > INT_MAX ? INT_MAX : (int)capacity,
        0
    );
    if (result == SOCKET_ERROR) {
        int error_code = WSAGetLastError();
        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        return error_code == WSAEWOULDBLOCK
            ? AITHER_TRANSPORT_TIMEOUT
            : AITHER_TRANSPORT_IO_ERROR;
    }
#elif defined(__APPLE__)
    /* macOS has no MSG_DONTWAIT; poll first, then receive. */
    struct pollfd descriptor;
    descriptor.fd = channel->socket;
    descriptor.events = POLLIN;
    descriptor.revents = 0;
    int ready = poll(&descriptor, 1, 0);
    if (ready < 0) {
        return errno == EINTR ? AITHER_TRANSPORT_TIMEOUT
                              : AITHER_TRANSPORT_IO_ERROR;
    }
    if (ready == 0) {
        return AITHER_TRANSPORT_TIMEOUT;
    }
    ssize_t result = recv(channel->socket, buffer, capacity, 0);
    if (result < 0) {
        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        return errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK
            ? AITHER_TRANSPORT_TIMEOUT
            : AITHER_TRANSPORT_IO_ERROR;
    }
#else
    ssize_t result = recv(channel->socket, buffer, capacity, MSG_DONTWAIT);
    if (result < 0) {
        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        return errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK
            ? AITHER_TRANSPORT_TIMEOUT
            : AITHER_TRANSPORT_IO_ERROR;
    }
#endif

    if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
        return AITHER_TRANSPORT_CANCELLED;
    }
    if (result == 0) {
        return AITHER_TRANSPORT_EOF;
    }
    *received = (size_t)result;
    return AITHER_TRANSPORT_OK;
}

void aither_transport_channel_close(aither_transport_channel *channel)
{
    if (channel == NULL) {
        return;
    }

    aither_cancel_token_detach(channel->cancel_token, channel->socket);
    if (channel->tls_session != NULL) {
        int ignored_result = 0;
        int ignored_error = SSL_ERROR_NONE;
        (void)aither_tls_call(
            channel->tls_session,
            AITHER_TLS_SHUTDOWN,
            NULL,
            NULL,
            0,
            &ignored_result,
            &ignored_error
        );
        SSL_free(channel->tls_session);
    }
    if (channel->tls_context != NULL) {
        SSL_CTX_free(channel->tls_context);
    }
    aither_close_socket(channel->socket);
#ifdef _WIN32
    if (channel->winsock_started) {
        WSACleanup();
    }
#endif
    free(channel);
}

const char *aither_transport_status_name(aither_transport_status status)
{
    switch (status) {
    case AITHER_TRANSPORT_OK:
        return "ok";
    case AITHER_TRANSPORT_EOF:
        return "eof";
    case AITHER_TRANSPORT_INVALID_ARGUMENT:
        return "invalid argument";
    case AITHER_TRANSPORT_RESOLVE_ERROR:
        return "name resolution failed";
    case AITHER_TRANSPORT_CONNECT_ERROR:
        return "connection failed";
    case AITHER_TRANSPORT_IO_ERROR:
        return "I/O error";
    case AITHER_TRANSPORT_TIMEOUT:
        return "operation timed out";
    case AITHER_TRANSPORT_OUT_OF_MEMORY:
        return "out of memory";
    case AITHER_TRANSPORT_CANCELLED:
        return "cancelled";
    case AITHER_TRANSPORT_RESPONSE_TOO_LARGE:
        return "response exceeded max_response_bytes";
    case AITHER_TRANSPORT_TLS_ERROR:
        return "TLS negotiation or certificate validation failed";
    default:
        return "unknown transport error";
    }
}
