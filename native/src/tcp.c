#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "aither/transport.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include "aither/transport_cancel.h"
typedef SOCKET aither_socket;
#define AITHER_INVALID_SOCKET INVALID_SOCKET
#define aither_close_socket closesocket
#else
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include "aither/transport_cancel.h"
typedef int aither_socket;
#define AITHER_INVALID_SOCKET (-1)
#define aither_close_socket close
#endif

struct aither_transport_channel {
    aither_socket socket;
#ifdef _WIN32
    int winsock_started;
#endif
    uint32_t timeout_ms;
    uint64_t deadline_ms;
    aither_transport_cancel_token *cancel_token;
};

struct aither_transport_listener {
    aither_socket socket;
#ifdef _WIN32
    int winsock_started;
#endif
};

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
            fd_set writable;
            FD_ZERO(&writable);
            FD_SET(socket_handle, &writable);
            struct timeval timeout;
            timeout.tv_sec = (long)(wait_ms / 1000);
            timeout.tv_usec = (long)((wait_ms % 1000) * 1000);
            select_result = select(0, NULL, &writable, NULL, &timeout);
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
            fd_set writable;
            FD_ZERO(&writable);
            FD_SET(socket_handle, &writable);
            struct timeval timeout;
            timeout.tv_sec = (long)(wait_ms / 1000);
            timeout.tv_usec = (long)((wait_ms % 1000) * 1000);
            select_result = select(
                socket_handle + 1,
                NULL,
                &writable,
                NULL,
                &timeout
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

    fd_set readable;
    FD_ZERO(&readable);
    FD_SET(listener->socket, &readable);
    struct timeval timeout;
    timeout.tv_sec = (long)(wait_timeout_ms / 1000);
    timeout.tv_usec = (long)((wait_timeout_ms % 1000) * 1000);
#ifdef _WIN32
    int select_result = select(0, &readable, NULL, NULL, &timeout);
    if (select_result == SOCKET_ERROR) {
        if (WSAGetLastError() == WSAEINTR) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        return AITHER_TRANSPORT_IO_ERROR;
    }
#else
    int select_result = select(listener->socket + 1, &readable, NULL, NULL, &timeout);
    if (select_result < 0) {
        if (errno == EINTR) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        return AITHER_TRANSPORT_IO_ERROR;
    }
#endif
    if (select_result == 0) {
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
#ifdef _WIN32
    channel->winsock_started = 1;
#endif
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

    size_t sent = 0;
    while (sent < size) {
        if (aither_cancel_token_is_cancelled(channel->cancel_token)) {
            return AITHER_TRANSPORT_CANCELLED;
        }
        uint32_t operation_timeout_ms =
            aither_effective_timeout_ms(timeout_ms, channel->deadline_ms);
        if (operation_timeout_ms == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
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
        if (aither_remaining_timeout_ms(channel->deadline_ms) == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
    }

    return AITHER_TRANSPORT_OK;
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
#ifdef _WIN32
        DWORD timeout = (DWORD)operation_timeout_ms;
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
        timeout.tv_sec = (long)(operation_timeout_ms / 1000);
        timeout.tv_usec = (long)((operation_timeout_ms % 1000) * 1000);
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

void aither_transport_channel_close(aither_transport_channel *channel)
{
    if (channel == NULL) {
        return;
    }

    aither_cancel_token_detach(channel->cancel_token, channel->socket);
    aither_close_socket(channel->socket);
#ifdef _WIN32
    if (channel->winsock_started) {
        WSACleanup();
    }
#endif
    free(channel);
}

void aither_transport_cancel_token_request(
    aither_transport_cancel_token *cancel_token
)
{
    if (cancel_token == NULL) {
        return;
    }

    aither_transport_cancel_token_lock(cancel_token);
    cancel_token->cancelled = 1;
    intptr_t socket_handle = cancel_token->socket_handle;
    if (socket_handle != -1) {
#ifdef _WIN32
        shutdown((SOCKET)socket_handle, SD_BOTH);
#else
        shutdown((int)socket_handle, SHUT_RDWR);
#endif
    }
    aither_transport_cancel_token_unlock(cancel_token);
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
    default:
        return "unknown transport error";
    }
}
