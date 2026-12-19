#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "aither/transport_pool.h"

#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <errno.h>
#include <time.h>
#endif

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <windows.h>
typedef CRITICAL_SECTION pool_mutex;
typedef CONDITION_VARIABLE pool_condition;
typedef HANDLE pool_thread;
#else
#include <pthread.h>
typedef pthread_mutex_t pool_mutex;
typedef pthread_cond_t pool_condition;
typedef pthread_t pool_thread;
#endif

#include "aither/transport_cancel.h"

#define RESPONSE_CHUNK_SIZE 4096
#define MAX_REQUEST_BYTES (16U * 1024U * 1024U)

typedef struct pool_task {
    uint64_t id;
    char *host;
    uint16_t port;
    uint8_t *request;
    size_t request_size;
    int use_tls;
    uint32_t timeout_ms;
    uint64_t submitted_at_ms;
    uint64_t queued_at_ms;
    uint64_t deadline_ms;
    size_t max_response_bytes;
    aither_transport_cancel_token *cancel_token;
    struct pool_task *next_all;
    struct pool_task *next_queue;
    int queued;
    int terminal_queued;
    int terminal_pending;
    aither_transport_status pending_status;
} pool_task;

struct aither_transport_pool {
    pool_mutex mutex;
    pool_condition work_available;
    pool_condition event_space;
    pool_condition event_available;
    pool_thread *threads;
    size_t worker_count;
    size_t max_tasks;
    size_t active_tasks;
    size_t workers_busy;
    size_t queued_tasks;
    double queue_wait_average_ms;
    uint64_t queue_wait_max_ms;
    uint64_t queue_wait_samples;
    size_t max_pending_events;
    aither_transport_pool_event *events;
    size_t event_head;
    size_t event_count;
    pool_task *queue_head;
    pool_task *queue_tail;
    pool_task *tasks;
    uint64_t next_id;
    int closing;
};

#ifdef _WIN32
static void pool_mutex_init(pool_mutex *mutex)
{
    InitializeCriticalSection(mutex);
}
#endif

static void pool_mutex_destroy(pool_mutex *mutex)
{
#ifdef _WIN32
    DeleteCriticalSection(mutex);
#else
    pthread_mutex_destroy(mutex);
#endif
}

static void pool_lock(pool_mutex *mutex)
{
#ifdef _WIN32
    EnterCriticalSection(mutex);
#else
    pthread_mutex_lock(mutex);
#endif
}

static void pool_unlock(pool_mutex *mutex)
{
#ifdef _WIN32
    LeaveCriticalSection(mutex);
#else
    pthread_mutex_unlock(mutex);
#endif
}

static int pool_wait(pool_condition *condition, pool_mutex *mutex)
{
#ifdef _WIN32
    return SleepConditionVariableCS(condition, mutex, INFINITE) != 0;
#else
    return pthread_cond_wait(condition, mutex) == 0;
#endif
}

/* Returns 1 when signalled, 0 on timeout, and -1 on error. */
static int pool_wait_timed(
    pool_condition *condition,
    pool_mutex *mutex,
    uint32_t timeout_ms
)
{
#ifdef _WIN32
    /* INFINITE (0xFFFFFFFF) would park forever instead of timing out. */
    if (timeout_ms == INFINITE) {
        timeout_ms = INFINITE - 1;
    }
    if (SleepConditionVariableCS(condition, mutex, timeout_ms)) {
        return 1;
    }
    return GetLastError() == ERROR_TIMEOUT ? 0 : -1;
#else
    struct timespec deadline;
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -1;
    }
    deadline.tv_sec += (time_t)(timeout_ms / 1000);
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec += 1;
        deadline.tv_nsec -= 1000000000L;
    }
    int status = pthread_cond_timedwait(condition, mutex, &deadline);
    if (status == 0) {
        return 1;
    }
    return status == ETIMEDOUT ? 0 : -1;
#endif
}

static void pool_wake_one(pool_condition *condition)
{
#ifdef _WIN32
    WakeConditionVariable(condition);
#else
    pthread_cond_signal(condition);
#endif
}

static void pool_wake_all(pool_condition *condition)
{
#ifdef _WIN32
    WakeAllConditionVariable(condition);
#else
    pthread_cond_broadcast(condition);
#endif
}

static int pool_conditions_init(aither_transport_pool *pool)
{
#ifdef _WIN32
    InitializeConditionVariable(&pool->work_available);
    InitializeConditionVariable(&pool->event_space);
    InitializeConditionVariable(&pool->event_available);
    return 1;
#else
    if (pthread_cond_init(&pool->work_available, NULL) != 0) {
        return 0;
    }
    if (pthread_cond_init(&pool->event_space, NULL) != 0) {
        pthread_cond_destroy(&pool->work_available);
        return 0;
    }
    if (pthread_cond_init(&pool->event_available, NULL) != 0) {
        pthread_cond_destroy(&pool->event_space);
        pthread_cond_destroy(&pool->work_available);
        return 0;
    }
    return 1;
#endif
}

static void pool_conditions_destroy(aither_transport_pool *pool)
{
#ifndef _WIN32
    pthread_cond_destroy(&pool->work_available);
    pthread_cond_destroy(&pool->event_space);
    pthread_cond_destroy(&pool->event_available);
#else
    (void)pool;
#endif
}

static int cancel_token_is_cancelled(aither_transport_cancel_token *token)
{
    aither_transport_cancel_token_lock(token);
    int cancelled = token->cancelled;
    aither_transport_cancel_token_unlock(token);
    return cancelled;
}

static void free_task(pool_task *task)
{
    if (task == NULL) {
        return;
    }
    aither_transport_cancel_token_destroy(task->cancel_token);
    free(task->request);
    free(task->host);
    free(task);
}

static int enqueue_event(
    aither_transport_pool *pool,
    pool_task *task,
    aither_transport_pool_event_type type,
    aither_transport_status status,
    const uint8_t *data,
    size_t data_size
)
{
    uint8_t *data_copy = NULL;
    if (data_size > 0) {
        data_copy = (uint8_t *)malloc(data_size);
        if (data_copy == NULL) {
            return -1;
        }
        memcpy(data_copy, data, data_size);
    }

    pool_lock(&pool->mutex);
    while (pool->event_count == pool->max_pending_events
        && !pool->closing
        && (type != AITHER_POOL_EVENT_DATA
            || !cancel_token_is_cancelled(task->cancel_token))) {
        if (!pool_wait(&pool->event_space, &pool->mutex)) {
            pool_unlock(&pool->mutex);
            free(data_copy);
            return -1;
        }
    }

    if (pool->closing
        || (type == AITHER_POOL_EVENT_DATA
            && cancel_token_is_cancelled(task->cancel_token))) {
        pool_unlock(&pool->mutex);
        free(data_copy);
        return 0;
    }

    size_t tail = (pool->event_head + pool->event_count)
        % pool->max_pending_events;
    aither_transport_pool_event *event = &pool->events[tail];
    event->id = task->id;
    event->type = type;
    event->status = status;
    event->data = data_copy;
    event->data_size = data_size;
    pool->event_count++;
    if (type != AITHER_POOL_EVENT_DATA) {
        task->terminal_queued = 1;
        pool->active_tasks--;
    }
    pool_wake_all(&pool->event_space);
    pool_wake_all(&pool->event_available);
    pool_unlock(&pool->mutex);
    return 1;
}

static aither_transport_status run_task(
    aither_transport_pool *pool,
    pool_task *task
)
{
    if (cancel_token_is_cancelled(task->cancel_token)) {
        return AITHER_TRANSPORT_CANCELLED;
    }

    uint64_t now = aither_transport_monotonic_ms();
    if (now == 0 || now >= task->deadline_ms) {
        return AITHER_TRANSPORT_TIMEOUT;
    }
    uint64_t remaining = task->deadline_ms - now;
    uint32_t total_timeout_ms = remaining > UINT32_MAX
        ? UINT32_MAX
        : (uint32_t)remaining;

    aither_transport_channel *channel = NULL;
    aither_transport_status status = task->use_tls
        ? aither_transport_tls_open_with_options(
            task->host,
            task->port,
            task->timeout_ms,
            total_timeout_ms,
            task->cancel_token,
            &channel
        )
        : aither_transport_tcp_open_with_options(
            task->host,
            task->port,
            task->timeout_ms,
            total_timeout_ms,
            task->cancel_token,
            &channel
        );
    if (status != AITHER_TRANSPORT_OK) {
        return status;
    }

    status = aither_transport_channel_send_with_timeout(
        channel,
        task->request,
        task->request_size,
        task->timeout_ms
    );

    size_t total_received = 0;
    uint8_t buffer[RESPONSE_CHUNK_SIZE];
    while (status == AITHER_TRANSPORT_OK) {
        size_t received = 0;
        status = aither_transport_channel_receive(
            channel,
            buffer,
            sizeof(buffer),
            task->timeout_ms,
            &received
        );
        if (status == AITHER_TRANSPORT_EOF) {
            status = AITHER_TRANSPORT_OK;
            break;
        }
        if (status != AITHER_TRANSPORT_OK) {
            break;
        }
        if (received == 0) {
            status = AITHER_TRANSPORT_IO_ERROR;
            break;
        }
        if (received > task->max_response_bytes - total_received) {
            status = AITHER_TRANSPORT_RESPONSE_TOO_LARGE;
            break;
        }
        total_received += received;
        int queued = enqueue_event(
            pool,
            task,
            AITHER_POOL_EVENT_DATA,
            AITHER_TRANSPORT_OK,
            buffer,
            received
        );
        if (queued < 0) {
            status = AITHER_TRANSPORT_OUT_OF_MEMORY;
            break;
        }
        if (queued == 0 && cancel_token_is_cancelled(task->cancel_token)) {
            status = AITHER_TRANSPORT_CANCELLED;
            break;
        }
    }

    aither_transport_channel_close(channel);
    return status;
}

static void process_task(aither_transport_pool *pool, pool_task *task)
{
    aither_transport_status status = run_task(pool, task);
    aither_transport_pool_event_type type =
        status == AITHER_TRANSPORT_OK
            ? AITHER_POOL_EVENT_COMPLETED
            : status == AITHER_TRANSPORT_CANCELLED
                ? AITHER_POOL_EVENT_CANCELLED
                : AITHER_POOL_EVENT_FAILED;
    (void)enqueue_event(pool, task, type, status, NULL, 0);
}

static void record_queue_wait(
    aither_transport_pool *pool,
    const pool_task *task,
    uint64_t started_at_ms
)
{
    uint64_t wait_ms = started_at_ms >= task->queued_at_ms
        ? started_at_ms - task->queued_at_ms
        : 0;
    if (pool->queue_wait_samples < UINT64_MAX) {
        pool->queue_wait_samples++;
    }
    pool->queue_wait_average_ms +=
        ((double)wait_ms - pool->queue_wait_average_ms)
        / (double)pool->queue_wait_samples;
    if (wait_ms > pool->queue_wait_max_ms) {
        pool->queue_wait_max_ms = wait_ms;
    }
}

#ifdef _WIN32
static DWORD WINAPI pool_worker(void *context)
#else
static void *pool_worker(void *context)
#endif
{
    aither_transport_pool *pool = (aither_transport_pool *)context;
    for (;;) {
        pool_lock(&pool->mutex);
        while (pool->queue_head == NULL && !pool->closing) {
            if (!pool_wait(&pool->work_available, &pool->mutex)) {
                pool->closing = 1;
                pool_wake_all(&pool->work_available);
                pool_wake_all(&pool->event_space);
                pool_wake_all(&pool->event_available);
                break;
            }
        }
        if (pool->closing) {
            pool_unlock(&pool->mutex);
            break;
        }

        pool_task *task = pool->queue_head;
        pool->queue_head = task->next_queue;
        if (pool->queue_head == NULL) {
            pool->queue_tail = NULL;
        }
        task->next_queue = NULL;
        task->queued = 0;
        pool->queued_tasks--;
        pool->workers_busy++;
        record_queue_wait(pool, task, aither_transport_monotonic_ms());
        pool_unlock(&pool->mutex);

        process_task(pool, task);

        pool_lock(&pool->mutex);
        pool->workers_busy--;
        pool_unlock(&pool->mutex);
    }
#ifdef _WIN32
    return 0;
#else
    return NULL;
#endif
}

static int create_worker(pool_thread *thread, aither_transport_pool *pool)
{
#ifdef _WIN32
    *thread = CreateThread(NULL, 0, pool_worker, pool, 0, NULL);
    return *thread != NULL;
#else
    return pthread_create(thread, NULL, pool_worker, pool) == 0;
#endif
}

static void join_worker(pool_thread thread)
{
#ifdef _WIN32
    WaitForSingleObject(thread, INFINITE);
    CloseHandle(thread);
#else
    pthread_join(thread, NULL);
#endif
}

aither_transport_pool *aither_transport_pool_create(
    size_t worker_count,
    size_t max_tasks,
    size_t max_pending_events
)
{
    if (worker_count == 0 || max_tasks == 0 || max_pending_events == 0
        || worker_count > AITHER_TRANSPORT_POOL_MAX_WORKERS
        || max_pending_events > SIZE_MAX / sizeof(aither_transport_pool_event)) {
        return NULL;
    }

    aither_transport_pool *pool =
        (aither_transport_pool *)calloc(1, sizeof(*pool));
    if (pool == NULL) {
        return NULL;
    }

#ifndef _WIN32
    if (pthread_mutex_init(&pool->mutex, NULL) != 0) {
        free(pool);
        return NULL;
    }
#else
    pool_mutex_init(&pool->mutex);
#endif
    if (!pool_conditions_init(pool)) {
        pool_mutex_destroy(&pool->mutex);
        free(pool);
        return NULL;
    }

    pool->threads = (pool_thread *)calloc(worker_count, sizeof(pool_thread));
    pool->events = (aither_transport_pool_event *)calloc(
        max_pending_events,
        sizeof(aither_transport_pool_event)
    );
    if (pool->threads == NULL || pool->events == NULL) {
        free(pool->events);
        free(pool->threads);
        pool_conditions_destroy(pool);
        pool_mutex_destroy(&pool->mutex);
        free(pool);
        return NULL;
    }

    pool->worker_count = worker_count;
    pool->max_tasks = max_tasks;
    pool->max_pending_events = max_pending_events;
    for (size_t index = 0; index < worker_count; index++) {
        if (!create_worker(&pool->threads[index], pool)) {
            pool_lock(&pool->mutex);
            pool->closing = 1;
            pool_wake_all(&pool->work_available);
            pool_unlock(&pool->mutex);
            for (size_t created = 0; created < index; created++) {
                join_worker(pool->threads[created]);
            }
            free(pool->events);
            free(pool->threads);
            pool_conditions_destroy(pool);
            pool_mutex_destroy(&pool->mutex);
            free(pool);
            return NULL;
        }
    }
    return pool;
}

static void free_all_tasks(pool_task *task)
{
    while (task != NULL) {
        pool_task *next = task->next_all;
        free_task(task);
        task = next;
    }
}

void aither_transport_pool_destroy(aither_transport_pool *pool)
{
    if (pool == NULL) {
        return;
    }

    pool_lock(&pool->mutex);
    pool->closing = 1;
    for (pool_task *task = pool->tasks; task != NULL; task = task->next_all) {
        aither_transport_cancel_token_request(task->cancel_token);
    }
    pool_wake_all(&pool->work_available);
    pool_wake_all(&pool->event_space);
    pool_wake_all(&pool->event_available);
    pool_unlock(&pool->mutex);

    for (size_t index = 0; index < pool->worker_count; index++) {
        join_worker(pool->threads[index]);
    }
    for (size_t index = 0; index < pool->event_count; index++) {
        size_t slot = (pool->event_head + index) % pool->max_pending_events;
        free(pool->events[slot].data);
    }
    free_all_tasks(pool->tasks);
    free(pool->events);
    free(pool->threads);
    pool_conditions_destroy(pool);
    pool_mutex_destroy(&pool->mutex);
    free(pool);
}

aither_transport_pool_status aither_transport_pool_submit_with_options(
    aither_transport_pool *pool,
    const char *host,
    uint16_t port,
    const uint8_t *request,
    size_t request_size,
    uint32_t timeout_ms,
    uint32_t total_timeout_ms,
    size_t max_response_bytes,
    int use_tls,
    uint64_t *out_id
)
{
    if (pool == NULL || host == NULL || host[0] == '\0' || port == 0
        || request == NULL || request_size == 0
        || request_size > MAX_REQUEST_BYTES
        || timeout_ms == 0 || total_timeout_ms == 0
        || max_response_bytes == 0
        || (use_tls != 0 && use_tls != 1)
        || out_id == NULL) {
        return AITHER_POOL_INVALID_ARGUMENT;
    }

    uint64_t submitted_at_ms = aither_transport_monotonic_ms();
    if (UINT64_MAX - submitted_at_ms < total_timeout_ms) {
        return AITHER_POOL_INVALID_ARGUMENT;
    }

    pool_task *task = (pool_task *)calloc(1, sizeof(*task));
    if (task == NULL) {
        return AITHER_POOL_OUT_OF_MEMORY;
    }
    task->host = (char *)malloc(strlen(host) + 1);
    task->request = (uint8_t *)malloc(request_size);
    task->cancel_token = aither_transport_cancel_token_create();
    if (task->host == NULL || task->request == NULL || task->cancel_token == NULL) {
        free_task(task);
        return AITHER_POOL_OUT_OF_MEMORY;
    }
    memcpy(task->host, host, strlen(host) + 1);
    memcpy(task->request, request, request_size);
    task->port = port;
    task->request_size = request_size;
    task->use_tls = use_tls;
    task->timeout_ms = timeout_ms;
    task->max_response_bytes = max_response_bytes;
    task->submitted_at_ms = submitted_at_ms;
    task->deadline_ms = task->submitted_at_ms + total_timeout_ms;

    pool_lock(&pool->mutex);
    if (pool->closing) {
        pool_unlock(&pool->mutex);
        free_task(task);
        return AITHER_POOL_CLOSED;
    }
    if (pool->active_tasks >= pool->max_tasks) {
        pool_unlock(&pool->mutex);
        free_task(task);
        return AITHER_POOL_QUEUE_FULL;
    }
    if (pool->next_id == UINT64_MAX) {
        pool_unlock(&pool->mutex);
        free_task(task);
        return AITHER_POOL_OUT_OF_MEMORY;
    }

    task->queued_at_ms = aither_transport_monotonic_ms();
    task->id = ++pool->next_id;
    task->next_all = pool->tasks;
    pool->tasks = task;
    if (pool->queue_tail == NULL) {
        pool->queue_head = task;
        pool->queue_tail = task;
    } else {
        pool->queue_tail->next_queue = task;
        pool->queue_tail = task;
    }
    task->queued = 1;
    pool->queued_tasks++;
    pool->active_tasks++;
    *out_id = task->id;
    pool_wake_one(&pool->work_available);
    pool_unlock(&pool->mutex);
    return AITHER_POOL_OK;
}

aither_transport_pool_status aither_transport_pool_submit(
    aither_transport_pool *pool,
    const char *host,
    uint16_t port,
    const uint8_t *request,
    size_t request_size,
    uint32_t timeout_ms,
    uint32_t total_timeout_ms,
    size_t max_response_bytes,
    uint64_t *out_id
)
{
    return aither_transport_pool_submit_with_options(
        pool,
        host,
        port,
        request,
        request_size,
        timeout_ms,
        total_timeout_ms,
        max_response_bytes,
        0,
        out_id
    );
}

static void remove_queued_task(aither_transport_pool *pool, pool_task *task)
{
    pool_task *previous = NULL;
    pool_task *current = pool->queue_head;
    while (current != NULL && current != task) {
        previous = current;
        current = current->next_queue;
    }
    if (current == NULL) {
        return;
    }
    if (previous == NULL) {
        pool->queue_head = current->next_queue;
    } else {
        previous->next_queue = current->next_queue;
    }
    if (pool->queue_tail == current) {
        pool->queue_tail = previous;
    }
    current->next_queue = NULL;
    current->queued = 0;
    pool->queued_tasks--;
}

static void queue_terminal_event(
    aither_transport_pool *pool,
    pool_task *task,
    aither_transport_status status
)
{
    task->terminal_queued = 1;
    task->terminal_pending = 1;
    task->pending_status = status;
}

static void expire_queued_tasks(aither_transport_pool *pool, uint64_t now_ms)
{
    pool_task *task = pool->queue_head;
    while (task != NULL) {
        pool_task *next = task->next_queue;
        if (now_ms >= task->deadline_ms) {
            remove_queued_task(pool, task);
            queue_terminal_event(pool, task, AITHER_TRANSPORT_TIMEOUT);
        }
        task = next;
    }
}

aither_transport_pool_status aither_transport_pool_cancel(
    aither_transport_pool *pool,
    uint64_t id
)
{
    if (pool == NULL || id == 0) {
        return AITHER_POOL_INVALID_ARGUMENT;
    }

    pool_lock(&pool->mutex);
    if (pool->closing) {
        pool_unlock(&pool->mutex);
        return AITHER_POOL_CLOSED;
    }
    pool_task *task = pool->tasks;
    while (task != NULL && task->id != id) {
        task = task->next_all;
    }
    if (task == NULL || task->terminal_queued) {
        pool_unlock(&pool->mutex);
        return AITHER_POOL_NOT_FOUND;
    }
    aither_transport_cancel_token_request(task->cancel_token);
    if (task->queued) {
        remove_queued_task(pool, task);
        queue_terminal_event(pool, task, AITHER_TRANSPORT_CANCELLED);
    }
    pool_wake_all(&pool->event_space);
    pool_wake_all(&pool->work_available);
    pool_wake_all(&pool->event_available);
    pool_unlock(&pool->mutex);
    return AITHER_POOL_OK;
}

static void unlink_task(aither_transport_pool *pool, pool_task *task)
{
    pool_task **link = &pool->tasks;
    while (*link != NULL && *link != task) {
        link = &(*link)->next_all;
    }
    if (*link == task) {
        *link = task->next_all;
    }
}

int aither_transport_pool_poll(
    aither_transport_pool *pool,
    aither_transport_pool_event *out_event
)
{
    if (pool == NULL || out_event == NULL) {
        return 0;
    }

    pool_lock(&pool->mutex);
    expire_queued_tasks(pool, aither_transport_monotonic_ms());
    for (pool_task *task = pool->tasks; task != NULL; task = task->next_all) {
        if (!task->terminal_pending) {
            continue;
        }
        out_event->id = task->id;
        out_event->status = task->pending_status;
        out_event->type = task->pending_status == AITHER_TRANSPORT_CANCELLED
            ? AITHER_POOL_EVENT_CANCELLED
            : AITHER_POOL_EVENT_FAILED;
        task->terminal_pending = 0;
        pool->active_tasks--;
        unlink_task(pool, task);
        pool_unlock(&pool->mutex);
        free_task(task);
        return 1;
    }
    if (pool->event_count == 0) {
        pool_unlock(&pool->mutex);
        return 0;
    }

    *out_event = pool->events[pool->event_head];
    memset(&pool->events[pool->event_head], 0, sizeof(pool->events[pool->event_head]));
    pool->event_head = (pool->event_head + 1) % pool->max_pending_events;
    pool->event_count--;
    if (out_event->type != AITHER_POOL_EVENT_DATA) {
        pool_task *task = pool->tasks;
        while (task != NULL && task->id != out_event->id) {
            task = task->next_all;
        }
        if (task != NULL) {
            unlink_task(pool, task);
        }
        pool_wake_all(&pool->event_space);
        pool_unlock(&pool->mutex);
        free_task(task);
        return 1;
    }
    pool_wake_all(&pool->event_space);
    pool_unlock(&pool->mutex);
    return 1;
}

static int pool_event_pending(aither_transport_pool *pool)
{
    if (pool->event_count > 0) {
        return 1;
    }
    for (pool_task *task = pool->tasks; task != NULL; task = task->next_all) {
        if (task->terminal_pending) {
            return 1;
        }
    }
    return 0;
}

int aither_transport_pool_wait(
    aither_transport_pool *pool,
    uint32_t timeout_ms
)
{
    if (pool == NULL) {
        return 0;
    }

    uint64_t started_at_ms = aither_transport_monotonic_ms();
    pool_lock(&pool->mutex);
    for (;;) {
        expire_queued_tasks(pool, aither_transport_monotonic_ms());
        if (pool_event_pending(pool) || pool->closing) {
            pool_unlock(&pool->mutex);
            return 1;
        }
        uint64_t now_ms = aither_transport_monotonic_ms();
        uint64_t elapsed_ms = now_ms >= started_at_ms
            ? now_ms - started_at_ms
            : 0;
        if (elapsed_ms >= timeout_ms) {
            pool_unlock(&pool->mutex);
            return 0;
        }
        uint64_t wait_ms = (uint64_t)timeout_ms - elapsed_ms;
        /* A queued task that reaches its deadline becomes a terminal
         * event without any worker signalling, so cap the park there. */
        for (pool_task *task = pool->queue_head;
             task != NULL;
             task = task->next_queue) {
            if (task->deadline_ms > now_ms
                && task->deadline_ms - now_ms < wait_ms) {
                wait_ms = task->deadline_ms - now_ms;
            }
        }
        if (wait_ms == 0) {
            continue;
        }
        if (pool_wait_timed(
                &pool->event_available,
                &pool->mutex,
                (uint32_t)wait_ms
            ) < 0) {
            int pending = pool_event_pending(pool);
            pool_unlock(&pool->mutex);
            return pending;
        }
    }
}

int aither_transport_pool_get_stats(
    aither_transport_pool *pool,
    aither_transport_pool_stats *out_stats
)
{
    if (pool == NULL || out_stats == NULL) {
        return 0;
    }

    pool_lock(&pool->mutex);
    out_stats->workers_busy = pool->workers_busy;
    out_stats->pool_queued = pool->queued_tasks;
    out_stats->queue_wait_average_ms = pool->queue_wait_average_ms;
    out_stats->queue_wait_max_ms = pool->queue_wait_max_ms;
    out_stats->queue_wait_samples = pool->queue_wait_samples;
    pool_unlock(&pool->mutex);
    return 1;
}

void aither_transport_pool_event_dispose(
    aither_transport_pool_event *event
)
{
    if (event == NULL) {
        return;
    }
    free(event->data);
    memset(event, 0, sizeof(*event));
}
