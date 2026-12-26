package io.aither.sdk.retrieval;

import org.jspecify.annotations.Nullable;

/**
 * Options for pruning VectorStore tombstones older than the retention
 * window. Built-in stores also prune opportunistically on writes past
 * the configured {@code tombstone_retention_seconds} window, which
 * defaults to 30 days.
 *
 * @param retentionSeconds override the store retention window for
 *     this call, or {@code null} for the configured window; zero
 *     prunes every timestamped tombstone
 * @param nowEpochSeconds pin the clock for this call, for tests and
 *     backfill runs, or {@code null} for the current time
 */
public record PruneTombstonesOptions(
    @Nullable Double retentionSeconds,
    @Nullable Double nowEpochSeconds
) {
    /** Validates the prune options. */
    public PruneTombstonesOptions {
        if (retentionSeconds != null
            && (!Double.isFinite(retentionSeconds)
                || retentionSeconds < 0)) {
            throw new IllegalArgumentException(
                "retentionSeconds must be finite and non-negative"
            );
        }
        if (nowEpochSeconds != null
            && (!Double.isFinite(nowEpochSeconds)
                || nowEpochSeconds < 0)) {
            throw new IllegalArgumentException(
                "nowEpochSeconds must be finite and non-negative"
            );
        }
    }

    /** Returns options that prune with the configured window. */
    public static PruneTombstonesOptions defaults() {
        return new PruneTombstonesOptions(null, null);
    }

    /** Returns a builder for prune options. */
    public static Builder builder() {
        return new Builder();
    }

    /** Builder for {@link PruneTombstonesOptions}. */
    public static final class Builder {
        private Double retentionSeconds;
        private Double nowEpochSeconds;

        private Builder() {}

        /** Overrides the retention window for this call. */
        public Builder retentionSeconds(Double retentionSeconds) {
            this.retentionSeconds = retentionSeconds;
            return this;
        }

        /** Pins the clock for this call. */
        public Builder nowEpochSeconds(Double nowEpochSeconds) {
            this.nowEpochSeconds = nowEpochSeconds;
            return this;
        }

        /** Creates immutable prune options. */
        public PruneTombstonesOptions build() {
            return new PruneTombstonesOptions(
                retentionSeconds, nowEpochSeconds);
        }
    }
}
