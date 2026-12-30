package io.aither.sdk.retrieval;

import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;
import java.util.regex.Pattern;
import org.jspecify.annotations.Nullable;

/**
 * Options for retrieving documents.
 *
 * <p>The optional metadata filter restricts results by equality: every
 * key must match. Filter keys must match {@code [A-Za-z0-9_-]+} and
 * values must be strings, finite numbers, or booleans. A filter is never
 * silently ignored: a VectorStore without metadata filter support fails
 * the call explicitly.</p>
 *
 * <p>The optional {@code minScore} keeps only results scoring at least
 * that much in the VectorStore's own score scale; the threshold is
 * inclusive, so a result scoring exactly {@code minScore} is kept. A
 * store without declared min-score support fails the call explicitly
 * instead of returning unthresholded results.</p>
 *
 * @param limit positive maximum number of results
 * @param filter metadata equality filter, or {@code null} for no filter;
 *     when present it must not be empty
 * @param minScore inclusive minimum score in the store's own scale, or
 *     {@code null} for no threshold; when present it must be finite
 */
public record RetrieveOptions(
    int limit,
    @Nullable Map<String, Object> filter,
    @Nullable Double minScore
) {
    private static final Pattern FILTER_KEY = Pattern.compile("[A-Za-z0-9_-]+");

    /** Validates the retrieval options and copies the filter. */
    public RetrieveOptions {
        if (limit <= 0) {
            throw new IllegalArgumentException("limit must be positive");
        }
        if (minScore != null && !Double.isFinite(minScore)) {
            throw new IllegalArgumentException("minScore must be finite");
        }
        if (filter != null) {
            if (filter.isEmpty()) {
                throw new IllegalArgumentException("filter must not be empty");
            }
            Map<String, Object> copy = new LinkedHashMap<>();
            for (Map.Entry<String, Object> entry : filter.entrySet()) {
                String key = entry.getKey();
                if (key == null || !FILTER_KEY.matcher(key).matches()) {
                    throw new IllegalArgumentException(
                        "filter keys must match [A-Za-z0-9_-]+"
                    );
                }
                Object value = entry.getValue();
                boolean valid = value instanceof String
                    || value instanceof Boolean
                    || (value instanceof Number number
                        && Double.isFinite(number.doubleValue()));
                if (!valid) {
                    throw new IllegalArgumentException(
                        "filter values must be strings, finite numbers, or booleans"
                    );
                }
                copy.put(key, value);
            }
            filter = Collections.unmodifiableMap(copy);
        }
    }

    /** Returns options with the given limit and no metadata filter. */
    public static RetrieveOptions of(int limit) {
        return new RetrieveOptions(limit, null, null);
    }

    /** Returns options with the given limit and metadata filter. */
    public static RetrieveOptions of(int limit, Map<String, ?> filter) {
        Objects.requireNonNull(filter, "filter");
        Map<String, Object> copy = new LinkedHashMap<>();
        copy.putAll(filter);
        return new RetrieveOptions(limit, copy, null);
    }

    /** Returns options with limit, metadata filter, and min score. */
    public static RetrieveOptions of(
        int limit,
        Map<String, ?> filter,
        Double minScore
    ) {
        Map<String, Object> copy = null;
        if (filter != null) {
            copy = new LinkedHashMap<>();
            copy.putAll(filter);
        }
        return new RetrieveOptions(limit, copy, minScore);
    }

    /** Returns a builder for retrieval options. */
    public static Builder builder() {
        return new Builder();
    }

    /** Builder for {@link RetrieveOptions}. */
    public static final class Builder {
        private int limit;
        private final Map<String, Object> filter = new LinkedHashMap<>();
        private Double minScore;

        private Builder() {}

        /** Sets the maximum number of results. */
        public Builder limit(int limit) {
            this.limit = limit;
            return this;
        }

        /** Adds one metadata equality condition to the filter. */
        public Builder filter(String key, Object value) {
            filter.put(
                Objects.requireNonNull(key, "key"),
                Objects.requireNonNull(value, "value")
            );
            return this;
        }

        /** Adds metadata equality conditions from a map. */
        public Builder filter(Map<String, ?> values) {
            Objects.requireNonNull(values, "filter");
            for (Map.Entry<String, ?> entry : values.entrySet()) {
                filter(entry.getKey(), entry.getValue());
            }
            return this;
        }

        /** Sets the inclusive minimum score in the store's own scale. */
        public Builder minScore(double minScore) {
            this.minScore = minScore;
            return this;
        }

        /** Validates and builds the options. */
        public RetrieveOptions build() {
            return new RetrieveOptions(
                limit,
                filter.isEmpty() ? null : filter,
                minScore
            );
        }
    }
}
