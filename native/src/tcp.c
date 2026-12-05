#include "aither/transport.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
typedef SOCKET aither_socket;
#define AITHER_INVALID_SOCKET INVALID_SOCKET
#define aither_close_socket closesocket
#else
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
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
};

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
    uint32_t timeout_ms
)
{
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

        fd_set writable;
        FD_ZERO(&writable);
        FD_SET(socket_handle, &writable);
        struct timeval timeout;
        timeout.tv_sec = (long)(timeout_ms / 1000);
        timeout.tv_usec = (long)((timeout_ms % 1000) * 1000);

        int select_result = select(0, NULL, &writable, NULL, &timeout);
        if (select_result == 0) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        if (select_result < 0) {
            return AITHER_TRANSPORT_CONNECT_ERROR;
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
        fd_set writable;
        FD_ZERO(&writable);
        FD_SET(socket_handle, &writable);
        struct timeval timeout;
        timeout.tv_sec = (long)(timeout_ms / 1000);
        timeout.tv_usec = (long)((timeout_ms % 1000) * 1000);

        int select_result = select(
            socket_handle + 1,
            NULL,
            &writable,
            NULL,
            &timeout
        );
        if (select_result == 0) {
            fcntl(socket_handle, F_SETFL, original_flags);
            return AITHER_TRANSPORT_TIMEOUT;
        }
        if (select_result < 0) {
            fcntl(socket_handle, F_SETFL, original_flags);
            return AITHER_TRANSPORT_CONNECT_ERROR;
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
    if (host == NULL || host[0] == '\0'
        || port == 0
        || timeout_ms == 0
        || out_channel == NULL) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }
    *out_channel = NULL;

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

    aither_socket connected_socket = AITHER_INVALID_SOCKET;
    aither_transport_status last_status = AITHER_TRANSPORT_CONNECT_ERROR;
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

        last_status = aither_connect_with_timeout(
            socket_handle,
            address,
            timeout_ms
        );
        if (last_status == AITHER_TRANSPORT_OK) {
            last_status = aither_set_socket_timeouts(socket_handle, timeout_ms);
            if (last_status == AITHER_TRANSPORT_OK) {
                connected_socket = socket_handle;
                break;
            }
        }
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
        aither_close_socket(connected_socket);
#ifdef _WIN32
        WSACleanup();
#endif
        return AITHER_TRANSPORT_OUT_OF_MEMORY;
    }

    channel->socket = connected_socket;
    channel->timeout_ms = timeout_ms;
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
    if (channel == NULL || (data == NULL && size != 0)) {
        return AITHER_TRANSPORT_INVALID_ARGUMENT;
    }

    size_t sent = 0;
    while (sent < size) {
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
            return aither_is_timeout_error(errno)
                ? AITHER_TRANSPORT_TIMEOUT
                : AITHER_TRANSPORT_IO_ERROR;
        }
#endif
        if (result == 0) {
            return AITHER_TRANSPORT_IO_ERROR;
        }
        sent += (size_t)result;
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

#ifdef _WIN32
    DWORD timeout = (DWORD)timeout_ms;
    if (setsockopt(channel->socket, SOL_SOCKET, SO_RCVTIMEO,
            (const char *)&timeout, sizeof(timeout)) != 0) {
        return AITHER_TRANSPORT_IO_ERROR;
    }
    size_t read_size = capacity > INT_MAX ? INT_MAX : capacity;
    int result = recv(channel->socket, (char *)buffer, (int)read_size, 0);
    if (result == SOCKET_ERROR) {
        int error_code = WSAGetLastError();
        return aither_is_timeout_error(error_code)
            ? AITHER_TRANSPORT_TIMEOUT
            : AITHER_TRANSPORT_IO_ERROR;
    }
#else
    struct timeval timeout;
    timeout.tv_sec = (long)(timeout_ms / 1000);
    timeout.tv_usec = (long)((timeout_ms % 1000) * 1000);
    if (setsockopt(channel->socket, SOL_SOCKET, SO_RCVTIMEO,
            &timeout, sizeof(timeout)) != 0) {
        return AITHER_TRANSPORT_IO_ERROR;
    }
    ssize_t result = recv(channel->socket, buffer, capacity, 0);
    if (result < 0) {
        if (errno == EINTR) {
            return AITHER_TRANSPORT_TIMEOUT;
        }
        return aither_is_timeout_error(errno)
            ? AITHER_TRANSPORT_TIMEOUT
            : AITHER_TRANSPORT_IO_ERROR;
    }
#endif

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
    default:
        return "unknown transport error";
    }
}
