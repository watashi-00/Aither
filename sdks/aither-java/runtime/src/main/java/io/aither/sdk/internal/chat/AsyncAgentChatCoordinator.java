package io.aither.sdk.internal.chat;

import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.internal.runtime.RuntimeValueMapper;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CancellationException;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ForkJoinPool;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.LongConsumer;

/** Internal coordinator for asynchronous Agent chat executions. */
public final class AsyncAgentChatCoordinator {
    /**
     * Upper bound for one blocking wait on the owner thread. The wait wakes
     * as soon as the native pool signals an event, so this only bounds how
     * long queued owner-thread work (submissions, cancellations, shutdown)
     * can be delayed behind a wait. It matches the previous fixed polling
     * interval, so that bound does not regress.
     */
    private static final long WAIT_TIMEOUT_MILLIS = 10;
    private static final System.Logger LOGGER =
        System.getLogger(AsyncAgentChatCoordinator.class.getName());

    /** Operations the coordinator delegates to the Runtime owner thread. */
    public interface RuntimeAccess {
        /**
         * Queues work for the owner thread without waiting for its completion.
         *
         * @param requireStarted whether the Runtime must already be started
         * @param operation operation that receives the native Runtime handle
         * @return whether the Runtime accepted the operation
         */
        boolean enqueue(boolean requireStarted, LongConsumer operation);

        /**
         * Queues work for the owner thread and waits for its completion.
         *
         * @param requireStarted whether the Runtime must already be started
         * @param operation operation that receives the native Runtime handle
         * @return whether the Runtime accepted the operation
         */
        boolean run(boolean requireStarted, LongConsumer operation);

        /**
         * Invokes a Runtime operation on the owner thread.
         *
         * @param handle native Runtime handle
         * @param method Runtime operation name
         * @param arguments Runtime operation arguments
         * @param captureResult whether to capture the operation result
         * @return operation result, if captured
         */
        Object invoke(long handle, String method, Object[] arguments, boolean captureResult);

        /**
         * Schedules recurring polling on the owner thread. Each run is
         * requeued behind owner-thread work submitted while the previous
         * run was parked in the blocking wait, with no fixed delay added
         * between runs: the wait itself parks until an event or its
         * bounded timeout, so a delay would only add latency to starting
         * queued executions and delivering completions.
         *
         * @param poll polling operation reporting whether it delivered
         *     completions
         * @return handle that stops further polling runs
         */
        Runnable schedulePoll(java.util.function.BooleanSupplier poll);
    }

    private final RuntimeAccess runtime;
    private final Map<Long, PendingChat> pendingChats = new LinkedHashMap<>();
    private Runnable polling;

    /**
     * Creates the coordinator for the supplied Runtime access boundary.
     *
     * @param runtime Runtime operations used by this coordinator
     */
    public AsyncAgentChatCoordinator(RuntimeAccess runtime) {
        this.runtime = runtime;
    }

    /**
     * Submits an Agent chat and returns its eventual response.
     *
     * @param agentId Agent identifier
     * @param message normalized chat message
     * @param options provider-specific options
     * @return future completed with the chat response
     */
    public CompletableFuture<ChatResponse> submit(
        long agentId,
        Map<String, Object> message,
        Map<String, ?> options
    ) {
        CompletableFuture<ChatResponse> future = new CompletableFuture<>();
        PendingChat pending = new PendingChat(agentId, future);
        Map<String, Object> messageSnapshot = new LinkedHashMap<>(message);
        Map<String, Object> optionsSnapshot = new LinkedHashMap<>();
        optionsSnapshot.putAll(options);
        future.whenComplete((response, failure) -> {
            if (future.isCancelled()) {
                requestCancellation(pending);
            }
        });

        try {
            boolean accepted = runtime.enqueue(
                true,
                handle -> submitOnOwner(handle, pending, messageSnapshot, optionsSnapshot)
            );
            if (!accepted) {
                completeExceptionally(
                    future,
                    new AitherException(
                        AitherErrorCode.RUNTIME_CLOSED, "Runtime is closing")
                );
            }
        } catch (RuntimeException | Error error) {
            completeExceptionally(future, error);
        }
        return future;
    }

    /**
     * Cancels pending executions owned by the specified Agent.
     *
     * @param agentId Agent identifier
     */
    public void cancelAgent(long agentId) {
        runtime.run(false, handle -> cancelAgentOnOwner(handle, agentId));
    }

    /**
     * Cancels pending executions and drains their completions before shutdown.
     *
     * @param handle native Runtime handle
     */
    public void cancelAllOnOwner(long handle) {
        for (PendingChat pending : pendingChats.values()) {
            pending.cancelRequested.set(true);
            pending.future.cancel(false);
            cancelOnOwner(handle, pending);
        }
        while (!pendingChats.isEmpty()) {
            try {
                waitOnOwner(handle);
            } catch (RuntimeException | Error error) {
                failPending(error);
                throw error;
            }
        }
    }

    private void submitOnOwner(
        long handle,
        PendingChat pending,
        Map<String, Object> message,
        Map<String, Object> options
    ) {
        if (pending.future.isCancelled() || handle == 0) {
            return;
        }
        try {
            // Present fields only: an empty options map is not
            // transported at all. The Runtime treats a nil options
            // argument as no options, so the common no-options turn
            // crosses the boundary without an empty object.
            Object result = runtime.invoke(
                handle,
                "submit_aitheron_chat_stream",
                new Object[] {
                    pending.agentId,
                    message,
                    options.isEmpty() ? null : options
                },
                true
            );
            if (result == null) {
                throw new RejectedExecutionException(
                    "Runtime did not accept the Agent chat execution"
                );
            }
            long executionId = RuntimeValueMapper.requirePositiveLong(
                result,
                "Agent execution identifier"
            );
            pending.executionId = executionId;
            pendingChats.put(executionId, pending);
            startPolling(handle);
            if (pending.cancelRequested.get()) {
                cancelOnOwner(handle, pending);
            }
        } catch (RuntimeException | Error error) {
            if (pending.executionId != 0) {
                pendingChats.remove(pending.executionId, pending);
            }
            completeExceptionally(pending.future, error);
        }
    }

    private void startPolling(long handle) {
        if (polling != null) {
            return;
        }
        polling = runtime.schedulePoll(() -> {
            if (handle == 0 || pendingChats.isEmpty()) {
                stopPolling();
                return false;
            }
            try {
                return waitOnOwner(handle);
            } catch (RuntimeException | Error error) {
                failPending(error);
                stopPolling();
                return false;
            }
        });
    }

    private boolean waitOnOwner(long handle) {
        // Host-projected wait: stream delta and terminal batches are
        // consumed inside the Runtime wait, and only projected
        // completions (plus generic requests, cancellations and
        // tool_call_requested events when present) cross the shim.
        // Empty slices return a single empty completions array instead
        // of the full four-array wait shape.
        Object result = runtime.invoke(
            handle,
            "wait_executions_for_host",
            new Object[] { WAIT_TIMEOUT_MILLIS },
            true
        );
        Map<?, ?> output = requireMap(result, "execution wait result");
        Object rawCompletions = output.get("completions");
        List<?> completions;
        if (rawCompletions instanceof List<?> values) {
            completions = values;
        } else if (rawCompletions instanceof Map<?, ?> empty && empty.isEmpty()) {
            completions = List.of();
        } else {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Execution wait result is missing completions");
        }
        for (Object rawCompletion : completions) {
            Map<?, ?> completion = requireMap(rawCompletion, "execution completion");
            long executionId = RuntimeValueMapper.requirePositiveLong(
                completion.get("id"),
                "execution completion identifier"
            );
            PendingChat pending = pendingChats.remove(executionId);
            if (pending != null) {
                completeChat(pending, completion);
            }
        }
        if (pendingChats.isEmpty()) {
            stopPolling();
        }
        // The projection omits empty arrays, so presence of any of
        // these keys means host-visible work arrived in this slice.
        boolean hostVisible = output.containsKey("stream_events")
            || output.containsKey("requests")
            || output.containsKey("cancellations");
        return !completions.isEmpty() || hostVisible;
    }

    private static void completeChat(PendingChat pending, Map<?, ?> completion) {
        String state = requireString(completion.get("state"), "execution state");
        switch (state) {
            case "SUCCEEDED" -> complete(
                pending.future,
                RuntimeValueMapper.readChatResponse(completion.get("result"))
            );
            case "CANCELLED" -> completeExceptionally(
                pending.future,
                new CancellationException("Agent chat execution was cancelled")
            );
            case "TIMED_OUT" -> completeExceptionally(
                pending.future,
                new TimeoutException("Agent chat execution timed out")
            );
            default -> {
                Object rawError = completion.get("error");
                String message = rawError instanceof String error && !error.isBlank()
                    ? error
                    : "Agent chat execution failed with state " + state;
                completeExceptionally(
                    pending.future,
                    AitherException.fromRuntimeMessage(message));
            }
        }
    }

    private void failPending(Throwable failure) {
        for (PendingChat pending : pendingChats.values()) {
            completeExceptionally(pending.future, failure);
        }
        pendingChats.clear();
    }

    private void requestCancellation(PendingChat pending) {
        if (!pending.cancelRequested.compareAndSet(false, true)) {
            return;
        }
        try {
            runtime.enqueue(false, handle -> {
                try {
                    cancelOnOwner(handle, pending);
                } catch (RuntimeException | Error error) {
                    LOGGER.log(
                        System.Logger.Level.WARNING,
                        "Could not cancel Agent chat execution " + pending.executionId,
                        error
                    );
                }
            });
        } catch (RejectedExecutionException error) {
            LOGGER.log(
                System.Logger.Level.WARNING,
                "Could not schedule Agent chat cancellation",
                error
            );
        }
    }

    private void cancelOnOwner(long handle, PendingChat pending) {
        long executionId = pending.executionId;
        if (executionId == 0 || pendingChats.get(executionId) != pending) {
            return;
        }
        runtime.invoke(
            handle,
            "cancel_execution",
            new Object[] { executionId },
            true
        );
    }

    private void cancelAgentOnOwner(long handle, long agentId) {
        for (PendingChat pending : pendingChats.values()) {
            if (pending.agentId == agentId) {
                pending.cancelRequested.set(true);
                pending.future.cancel(false);
                cancelOnOwner(handle, pending);
            }
        }
        while (hasPending(agentId)) {
            waitOnOwner(handle);
        }
    }

    private boolean hasPending(long agentId) {
        for (PendingChat pending : pendingChats.values()) {
            if (pending.agentId == agentId) {
                return true;
            }
        }
        return false;
    }

    private void stopPolling() {
        if (polling != null) {
            polling.run();
            polling = null;
        }
    }

    private static void complete(
        CompletableFuture<ChatResponse> future,
        ChatResponse response
    ) {
        ForkJoinPool.commonPool().execute(() -> future.complete(response));
    }

    private static void completeExceptionally(
        CompletableFuture<?> future,
        Throwable failure
    ) {
        ForkJoinPool.commonPool().execute(() -> future.completeExceptionally(failure));
    }

    private static Map<?, ?> requireMap(Object value, String description) {
        if (value instanceof Map<?, ?> map) {
            return map;
        }
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a map for " + description);
    }

    private static String requireString(Object value, String description) {
        if (value instanceof String string && !string.isBlank()) {
            return string;
        }
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a non-empty string for " + description);
    }

    private static final class PendingChat {
        private final long agentId;
        private final CompletableFuture<ChatResponse> future;
        private final AtomicBoolean cancelRequested = new AtomicBoolean();
        private volatile long executionId;

        private PendingChat(
            long agentId,
            CompletableFuture<ChatResponse> future
        ) {
            this.agentId = agentId;
            this.future = future;
        }
    }
}
