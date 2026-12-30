package io.aither.sdk.runtime;

/** How {@link AitherRuntime#stop(RuntimeStopMode)} ends in-flight work. */
public enum RuntimeStopMode {
    /**
     * Let in-flight executions run to completion, reject new
     * submissions, and cancel queued executions. The Runtime stops
     * once the scheduler is idle or the stop deadline expires.
     */
    DRAIN("drain"),
    /** Cancel every queued and in-flight execution immediately. */
    CANCEL("cancel");

    private final String wireName;

    RuntimeStopMode(String wireName) {
        this.wireName = wireName;
    }

    /** Returns the Runtime wire name, for example {@code drain}. */
    public String wireName() {
        return wireName;
    }
}
