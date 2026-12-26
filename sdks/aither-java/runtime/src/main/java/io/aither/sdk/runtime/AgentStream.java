package io.aither.sdk.runtime;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.util.Iterator;
import java.util.NoSuchElementException;

/**
 * A pull-based agent run stream whose reads can block while waiting for
 * provider output, host tool execution, or approval decisions.
 *
 * <p>Host tool batches and approval batches are dispatched internally
 * through the registered handlers, matching {@link ChatStream};
 * consumers see step, tool lifecycle, and terminal events. The terminal
 * event is {@code completed} or {@code stopped} and carries the run
 * result.</p>
 */
public final class AgentStream
        implements Iterator<AgentEvent>, Iterable<AgentEvent>, AutoCloseable {
    private final AitherRuntime runtime;
    private final long streamId;
    private final long cancelToken;
    private final AgentRunOptions options;
    private final Object stateLock = new Object();
    private AgentEvent next;
    private boolean fetched;
    private boolean completed;
    private boolean reading;
    private volatile boolean closed;

    AgentStream(
        AitherRuntime runtime,
        long streamId,
        long cancelToken,
        AgentRunOptions options
    ) {
        this.runtime = runtime;
        this.streamId = streamId;
        this.cancelToken = cancelToken;
        this.options = options;
    }

    @Override
    public Iterator<AgentEvent> iterator() {
        return this;
    }

    /**
     * Reads whether another event exists, blocking until output arrives
     * or a deadline expires.
     */
    @Override
    public boolean hasNext() {
        synchronized (stateLock) {
            while (reading && !closed) {
                try {
                    stateLock.wait();
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                    throw new AitherException(AitherErrorCode.CANCELLED, 
                        "Interrupted while waiting for the next agent stream event",
                        error
                    );
                }
            }
            if (closed) {
                return false;
            }
            if (fetched) {
                return true;
            }
            if (completed) {
                return false;
            }
            reading = true;
        }

        Object value;
        AgentEvent event;
        try {
            value = runtime.nextChatStream(streamId);
            while (runtime.dispatchAgentStreamEvent(streamId, value, options)) {
                value = runtime.nextChatStream(streamId);
            }
            event = value == null ? null : AitherRuntime.readAgentStreamEvent(value);
            if (event != null) {
                options.notifyEvent(event);
            }
        } catch (RuntimeException error) {
            synchronized (stateLock) {
                reading = false;
                stateLock.notifyAll();
            }
            try {
                close();
            } catch (RuntimeException closeError) {
                error.addSuppressed(closeError);
            }
            throw error;
        }

        boolean releaseToken = false;
        boolean hasNext;
        synchronized (stateLock) {
            reading = false;
            stateLock.notifyAll();
            if (closed) {
                return false;
            }
            if (value == null) {
                completed = true;
                closed = true;
                releaseToken = true;
                hasNext = false;
            } else {
                next = event;
                completed = next.type() == AgentEvent.Type.COMPLETED
                    || next.type() == AgentEvent.Type.STOPPED;
                fetched = true;
                releaseToken = completed;
                hasNext = true;
            }
        }
        if (releaseToken) {
            runtime.finishStream(cancelToken);
        }
        return hasNext;
    }

    /** Returns the next step, tool lifecycle, or terminal event. */
    @Override
    public AgentEvent next() {
        if (!hasNext()) {
            throw new NoSuchElementException("Agent stream has completed");
        }
        synchronized (stateLock) {
            if (closed || !fetched) {
                throw new NoSuchElementException("Agent stream has completed");
            }
            AgentEvent result = next;
            next = null;
            fetched = false;
            return result;
        }
    }

    /** Cancels any in-progress native read and releases the stream. */
    @Override
    public void close() {
        synchronized (stateLock) {
            if (closed) {
                return;
            }
            closed = true;
            next = null;
            fetched = false;
            stateLock.notifyAll();
        }
        runtime.cancelStream(cancelToken);
        runtime.closeChatStream(streamId, cancelToken);
    }
}
