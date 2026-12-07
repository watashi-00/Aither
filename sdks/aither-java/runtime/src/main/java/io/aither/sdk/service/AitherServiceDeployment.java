package io.aither.sdk.service;

import java.util.Map;
import java.util.Objects;

/**
 * Declarative standalone-service deployment intent for the host application.
 *
 * <p>This value does not start processes, invoke Docker, or manage service
 * lifecycle. The host decides whether and how to apply the configuration.</p>
 */
public final class AitherServiceDeployment {
    public enum Target {
        VM,
        DOCKER
    }

    private final boolean enabled;
    private final Target target;
    private final int port;

    private AitherServiceDeployment(Builder builder) {
        enabled = builder.enabled;
        target = builder.target;
        port = builder.port;
    }

    public static Builder builder() {
        return new Builder();
    }

    public boolean enabled() {
        return enabled;
    }

    public Target target() {
        return target;
    }

    public int port() {
        return port;
    }

    /**
     * Returns process configuration for the service host; it has no side effects.
     */
    public Map<String, String> serviceEnvironment() {
        return Map.of(
            "AITHER_SERVICE_DEPLOYMENT", target.name(),
            "AITHER_SERVICE_PORT", Integer.toString(port)
        );
    }

    public static final class Builder {
        private boolean enabled;
        private Target target = Target.VM;
        private int port = 8080;

        private Builder() {}

        public Builder enabled(boolean enabled) {
            this.enabled = enabled;
            return this;
        }

        public Builder target(Target target) {
            this.target = Objects.requireNonNull(target, "target");
            return this;
        }

        public Builder port(int port) {
            if (port < 1 || port > 65535) {
                throw new IllegalArgumentException("port must be between 1 and 65535");
            }
            this.port = port;
            return this;
        }

        public AitherServiceDeployment build() {
            return new AitherServiceDeployment(this);
        }
    }
}
