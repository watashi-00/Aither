package io.aither.sdk.runtime;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/**
 * Provider resilience policy shared by chat and embedding providers.
 *
 * <p>The policy is executed by the shared Lua Runtime. Retry applies to
 * retryable provider failures, the circuit breaker is per configured
 * provider, and the rate limiter is a token bucket that fails fast with a
 * retryable {@code rate_limited} error instead of blocking the Runtime
 * owner thread. Ordered fallbacks are configured on the provider
 * configuration itself.</p>
 */
public final class ProviderResilience {
    private final Retry retry;
    private final CircuitBreaker circuitBreaker;
    private final RateLimit rateLimit;

    private ProviderResilience(
            Retry retry, CircuitBreaker circuitBreaker, RateLimit rateLimit) {
        if (retry == null && circuitBreaker == null && rateLimit == null) {
            throw new IllegalArgumentException(
                "ProviderResilience must configure retry, circuitBreaker, or rateLimit");
        }
        this.retry = retry;
        this.circuitBreaker = circuitBreaker;
        this.rateLimit = rateLimit;
    }

    /** Returns a resilience policy builder. */
    public static Builder builder() {
        return new Builder();
    }

    /** Returns the retry policy, or {@code null} when not configured. */
    public Retry retry() {
        return retry;
    }

    /** Returns the circuit-breaker policy, or {@code null}. */
    public CircuitBreaker circuitBreaker() {
        return circuitBreaker;
    }

    /** Returns the rate-limit policy, or {@code null}. */
    public RateLimit rateLimit() {
        return rateLimit;
    }

    /** Returns the Runtime provider-configuration representation. */
    public Map<String, Object> asMap() {
        Map<String, Object> configuration = new LinkedHashMap<>();
        if (retry != null) {
            configuration.put("retry", Map.of(
                "max_attempts", retry.maxAttempts(),
                "base_delay", retry.baseDelaySeconds(),
                "max_delay", retry.maxDelaySeconds(),
                "jitter", retry.jitter()));
        }
        if (circuitBreaker != null) {
            configuration.put("circuit_breaker", Map.of(
                "failure_threshold", circuitBreaker.failureThreshold(),
                "reset_timeout", circuitBreaker.resetTimeoutSeconds(),
                "half_open_max_calls", circuitBreaker.halfOpenMaxCalls()));
        }
        if (rateLimit != null) {
            configuration.put("rate_limit", Map.of(
                "requests_per_second", rateLimit.requestsPerSecond(),
                "burst", rateLimit.burst()));
        }
        return Map.copyOf(configuration);
    }

    private static void requirePositiveFinite(double value, String name) {
        if (!Double.isFinite(value) || value <= 0) {
            throw new IllegalArgumentException(
                name + " must be finite and positive");
        }
    }

    /** Bounded exponential-backoff retry with symmetric jitter. */
    public record Retry(
            int maxAttempts,
            double baseDelaySeconds,
            double maxDelaySeconds,
            double jitter) {
        public Retry {
            if (maxAttempts <= 0 || maxAttempts > 10) {
                throw new IllegalArgumentException(
                    "maxAttempts must be between 1 and 10");
            }
            requirePositiveFinite(baseDelaySeconds, "baseDelaySeconds");
            requirePositiveFinite(maxDelaySeconds, "maxDelaySeconds");
            if (maxDelaySeconds < baseDelaySeconds) {
                throw new IllegalArgumentException(
                    "maxDelaySeconds must be no less than baseDelaySeconds");
            }
            if (!Double.isFinite(jitter) || jitter < 0 || jitter > 1) {
                throw new IllegalArgumentException(
                    "jitter must be between 0 and 1");
            }
        }

        /** Default retry policy: 3 attempts, 1s base, 30s cap, 0.2 jitter. */
        public static Retry defaults() {
            return new Retry(3, 1, 30, 0.2);
        }
    }

    /** Per-provider circuit breaker with a bounded half-open probe count. */
    public record CircuitBreaker(
            int failureThreshold,
            double resetTimeoutSeconds,
            int halfOpenMaxCalls) {
        public CircuitBreaker {
            if (failureThreshold <= 0 || failureThreshold > 1000) {
                throw new IllegalArgumentException(
                    "failureThreshold must be between 1 and 1000");
            }
            requirePositiveFinite(resetTimeoutSeconds, "resetTimeoutSeconds");
            if (halfOpenMaxCalls <= 0 || halfOpenMaxCalls > 1000) {
                throw new IllegalArgumentException(
                    "halfOpenMaxCalls must be between 1 and 1000");
            }
        }

        /** Default breaker: 5 failures, 30s reset, 1 half-open probe. */
        public static CircuitBreaker defaults() {
            return new CircuitBreaker(5, 30, 1);
        }
    }

    /** Per-provider token-bucket rate limit, charged once per attempt. */
    public record RateLimit(double requestsPerSecond, int burst) {
        public RateLimit {
            requirePositiveFinite(requestsPerSecond, "requestsPerSecond");
            if (burst <= 0 || burst > 1_000_000) {
                throw new IllegalArgumentException(
                    "burst must be between 1 and 1000000");
            }
        }
    }

    /** Builder for one provider resilience policy. */
    public static final class Builder {
        private Retry retry;
        private CircuitBreaker circuitBreaker;
        private RateLimit rateLimit;

        private Builder() {}

        /** Sets the retry policy. */
        public Builder retry(Retry retry) {
            this.retry = Objects.requireNonNull(retry, "retry");
            return this;
        }

        /** Sets the circuit-breaker policy. */
        public Builder circuitBreaker(CircuitBreaker circuitBreaker) {
            this.circuitBreaker =
                Objects.requireNonNull(circuitBreaker, "circuitBreaker");
            return this;
        }

        /** Sets the rate-limit policy. */
        public Builder rateLimit(RateLimit rateLimit) {
            this.rateLimit = Objects.requireNonNull(rateLimit, "rateLimit");
            return this;
        }

        /** Creates an immutable resilience policy. */
        public ProviderResilience build() {
            return new ProviderResilience(retry, circuitBreaker, rateLimit);
        }
    }
}
