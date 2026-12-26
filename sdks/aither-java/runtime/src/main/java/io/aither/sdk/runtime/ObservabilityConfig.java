package io.aither.sdk.runtime;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import org.jspecify.annotations.Nullable;

/**
 * Structured observability configuration for one Runtime.
 *
 * <p>Events are emitted by default with payloads redacted. Cost is
 * estimated only from the host-supplied price table; the Runtime ships
 * no provider pricing, and cost stays absent, not zero, when no table
 * priced a call.</p>
 *
 * @param enabled whether events are emitted; defaults to {@code true}
 * @param includePayloads include bounded prompt and tool payloads in
 *                        events; defaults to {@code false}
 * @param maxEvents maximum buffered events, 1 to 65536; defaults to 1024
 * @param currency price table currency label; required with prices
 * @param prices host-supplied model prices, at most 128 entries
 */
public record ObservabilityConfig(
    @Nullable Boolean enabled,
    @Nullable Boolean includePayloads,
    @Nullable Integer maxEvents,
    @Nullable String currency,
    @Nullable List<ModelPrice> prices
) {
    /**
     * Host-supplied price for one model, per million tokens.
     *
     * @param provider provider name this price applies to; {@code null}
     *                 matches any provider
     * @param model model name this price applies to
     * @param promptPerMillion price per million prompt tokens
     * @param completionPerMillion price per million completion tokens
     */
    public record ModelPrice(
        @Nullable String provider,
        String model,
        double promptPerMillion,
        double completionPerMillion
    ) {
        /** Validates the price fields. */
        public ModelPrice {
            if (provider != null && (provider.isBlank()
                || provider.length() > 128)) {
                throw new IllegalArgumentException(
                    "price provider must be a non-empty string");
            }
            if (model == null || model.isBlank() || model.length() > 256) {
                throw new IllegalArgumentException(
                    "price model must be a non-empty string");
            }
            if (!Double.isFinite(promptPerMillion) || promptPerMillion < 0
                || !Double.isFinite(completionPerMillion)
                || completionPerMillion < 0) {
                throw new IllegalArgumentException(
                    "model prices must be finite non-negative numbers");
            }
        }

        /** Creates a price that matches the model on any provider. */
        public static ModelPrice of(
            String model,
            double promptPerMillion,
            double completionPerMillion
        ) {
            return new ModelPrice(null, model, promptPerMillion,
                completionPerMillion);
        }

        /** Creates a price scoped to one provider and model. */
        public static ModelPrice of(
            String provider,
            String model,
            double promptPerMillion,
            double completionPerMillion
        ) {
            return new ModelPrice(provider, model, promptPerMillion,
                completionPerMillion);
        }
    }

    /** Validates the observability fields. */
    public ObservabilityConfig {
        if (maxEvents != null && (maxEvents < 1 || maxEvents > 65_536)) {
            throw new IllegalArgumentException(
                "maxEvents must be between 1 and 65536");
        }
        if (prices != null) {
            if (currency == null || currency.isBlank()
                || currency.length() > 16) {
                throw new IllegalArgumentException(
                    "currency must be a non-empty string of at most "
                        + "16 characters when prices are configured");
            }
            if (prices.isEmpty() || prices.size() > 128) {
                throw new IllegalArgumentException(
                    "prices must contain between 1 and 128 entries");
            }
            Set<String> seen = new HashSet<>();
            for (ModelPrice price : prices) {
                Objects.requireNonNull(price, "prices entry");
                String identity = (price.provider() == null
                    ? "" : price.provider()) + "\0" + price.model();
                if (!seen.add(identity)) {
                    throw new IllegalArgumentException(
                        "prices contain a duplicate provider and model: "
                            + price.model());
                }
            }
            prices = List.copyOf(prices);
        } else if (currency != null) {
            throw new IllegalArgumentException(
                "currency requires prices to be configured");
        }
    }

    /** Returns a builder for an observability configuration. */
    public static Builder builder() {
        return new Builder();
    }

    /** Returns the Runtime configuration value for this policy. */
    Map<String, Object> toRuntimeValue() {
        Map<String, Object> value = new LinkedHashMap<>();
        if (enabled != null) {
            value.put("enabled", enabled);
        }
        if (includePayloads != null) {
            value.put("include_payloads", includePayloads);
        }
        if (maxEvents != null) {
            value.put("max_events", maxEvents);
        }
        if (prices != null) {
            List<Map<String, Object>> models = new ArrayList<>();
            for (ModelPrice price : prices) {
                Map<String, Object> entry = new LinkedHashMap<>();
                if (price.provider() != null) {
                    entry.put("provider", price.provider());
                }
                entry.put("model", price.model());
                entry.put("prompt_per_million", price.promptPerMillion());
                entry.put("completion_per_million",
                    price.completionPerMillion());
                models.add(entry);
            }
            Map<String, Object> table = new LinkedHashMap<>();
            table.put("currency", currency);
            table.put("models", models);
            value.put("prices", table);
        }
        return value;
    }

    /** Builder for {@link ObservabilityConfig}. */
    public static final class Builder {
        private Boolean enabled;
        private Boolean includePayloads;
        private Integer maxEvents;
        private String currency;
        private List<ModelPrice> prices;

        private Builder() {}

        /** Sets whether events are emitted (default true). */
        public Builder enabled(boolean enabled) {
            this.enabled = enabled;
            return this;
        }

        /** Sets whether bounded payloads are included (default false). */
        public Builder includePayloads(boolean includePayloads) {
            this.includePayloads = includePayloads;
            return this;
        }

        /** Sets the maximum buffered events (default 1024, max 65536). */
        public Builder maxEvents(int maxEvents) {
            this.maxEvents = maxEvents;
            return this;
        }

        /** Sets the host price table used for cost estimation. */
        public Builder prices(String currency, List<ModelPrice> prices) {
            this.currency = currency;
            this.prices = prices;
            return this;
        }

        /** Builds the configuration. */
        public ObservabilityConfig build() {
            return new ObservabilityConfig(
                enabled, includePayloads, maxEvents, currency, prices);
        }
    }
}
