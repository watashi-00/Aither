package io.aither.sdk.runtime;

import java.util.Objects;

/**
 * Result of an asynchronous tool or storage operation.
 *
 * <p>Instances are returned by {@link AitherRuntime#pollAsyncTools()} and describe
 * either a successful completion or a cancellation that was acknowledged by the
 * Runtime scheduler.</p>
 */
public final class AsyncToolResult {
    private final long id;
    private final String name;
    private final String capability;
    private final AsyncToolState state;
    private final Object result;

    public AsyncToolResult(
        long id,
        String name,
        String capability,
        AsyncToolState state,
        Object result
    ) {
        this.id = id;
        this.name = name;
        this.capability = capability;
        this.state = Objects.requireNonNull(state, "state");
        this.result = result;
    }

    /** Returns the async execution identifier assigned by the Runtime. */
    public long id() {
        return id;
    }

    /** Returns the tool name for tool operations, or null for storage operations. */
    public String name() {
        return name;
    }

    /** Returns the storage capability for storage operations, or null for tool operations. */
    public String capability() {
        return capability;
    }

    /** Returns the completion state. */
    public AsyncToolState state() {
        return state;
    }

    /** Returns the operation result for successful completions, or null otherwise. */
    public Object result() {
        return result;
    }

    @Override
    public String toString() {
        return "AsyncToolResult{id=" + id + ", name=" + name + ", capability=" + capability
            + ", state=" + state + ", result=" + result + "}";
    }

    /** Completion state of an asynchronous operation. */
    public enum AsyncToolState {
        SUCCEEDED,
        FAILED,
        TIMED_OUT,
        CANCELLED
    }
}
