package io.aither.sdk.retrieval;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;
import java.util.regex.Pattern;

/**
 * Options for one retrieval call.
 *
 * @param limit positive maximum number of results
 * @param filter metadata equality filter; every key must match, or
 *     {@code null} for no filter. Keys match {@code [A-Za-z0-9_-]+}
 *     and values are strings, finite numbers, or booleans. A store
 *     without metadata-filter support fails explicitly.
 * @param minScore inclusive minimum score in the configured store's
 *     own score scale, or {@code null} for no threshold. Scores are
 *     not portable across stores. A store without declared min-score
 *     support fails explicitly instead of ignoring the threshold.
 */
public record RetrieveOptions(
    int limit,
    Map<String, Object> filter,
    Double minScore
) {
    private static final Pattern FILTER_KEY =
        Pattern.compile("[A-Za-z0-9_-]+");

    /** Validates the retrieval options and copies the filter. */
    public RetrieveOptions {
        if (limit <= 0) {
            throw new IllegalArgumentException("limit must be positive");
        }
        if (minScore != null && !Double.isFinite(minScore)) {
            throw new IllegalArgumentException(
                "minScore must be a finite number"
            );
        }
        if (filter != null) {
            if (filter.isEmpty()) {
                throw new IllegalArgumentException(
                    "filter must not be empty"
                );
            }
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
                        "filter values must be strings, finite numbers, "
                            + "or booleans"
                    );
                }
            }
            filter = Map.copyOf(new LinkedHashMap<>(filter));
        }
    }

    /** Returns options with only a result limit. */
    public static RetrieveOptions limit(int limit) {
        return new RetrieveOptions(limit, null, null);
    }

    /** Returns a builder for retrieval options. */
    public static Builder builder(int limit) {
        return new Builder(limit);
    }

    /** Builder for {@link RetrieveOptions}. */
    public static final class Builder {
        private final int limit;
        private Map<String, Object> filter;
        private Double minScore;

        private Builder(int limit) {
            this.limit = limit;
        }

        /** Sets the metadata equality filter. */
        public Builder filter(Map<String, Object> filter) {
            this.filter = Objects.requireNonNull(filter, "filter");
            return this;
        }

        /** Sets the inclusive minimum score in the store's scale. */
        public Builder minScore(Double minScore) {
            this.minScore = Objects.requireNonNull(minScore, "minScore");
            return this;
        }

        /** Validates and builds the options. */
        public RetrieveOptions build() {
            return new RetrieveOptions(limit, filter, minScore);
        }
    }
}
