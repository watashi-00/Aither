package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.time.Duration;
import java.util.LinkedHashMap;
import java.util.Map;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.validation.annotation.Validated;

/** External configuration for the Aither Spring Boot starter. */
@Validated
@ConfigurationProperties(prefix = "aither")
public class AitherProperties {
    private Transport transport = Transport.AUTO;
    private double timeoutSeconds = 90;
    private Double totalTimeoutSeconds;
    private Provider chat = new Provider();
    private Provider embedding = new Provider();
    private Store vectorStore = new Store();
    private Store sessionStore = new Store();
    private Aitherons aitherons = new Aitherons();
    private Concurrency concurrency = new Concurrency();
    private Service service = new Service();

    /** Creates properties with the starter defaults. */
    public AitherProperties() {}

    /** Validates values before they are passed to an SDK builder. */
    public void validate() {
        if (transport == null) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.transport must not be null");
        }
        if (!Double.isFinite(timeoutSeconds) || timeoutSeconds <= 0) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.timeout-seconds must be finite and positive");
        }
        if (totalTimeoutSeconds != null
            && (!Double.isFinite(totalTimeoutSeconds) || totalTimeoutSeconds <= 0)) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "aither.total-timeout-seconds must be finite and positive"
            );
        }
        validateProvider("aither.chat", chat);
        validateProvider("aither.embedding", embedding);
        validateStore("aither.vector-store", vectorStore);
        validateStore("aither.session-store", sessionStore);
        validateAitherons();
        validateConcurrency();
        validateService();
    }

    private static void validateProvider(String name, Provider provider) {
        if (provider == null) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, name + " configuration must not be null");
        }
        boolean hasOptions = provider.options != null && !provider.options.isEmpty();
        if (provider.provider == null || provider.provider.isBlank()) {
            if (provider.model != null || hasOptions) {
                throw AitherConfigurationException.providerOrModelMissing(
                    name + ".provider is required when model or options are set"
                );
            }
            return;
        }
        if (provider.model == null || provider.model.isBlank()) {
            throw AitherConfigurationException.providerOrModelMissing(
                name + ".model is required when provider is set"
            );
        }
        if (provider.options != null
            && provider.options.containsKey("model")
            && !provider.model.equals(provider.options.get("model"))) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                name + ".options.model must match the configured model"
            );
        }
    }

    private static void validateStore(String name, Store store) {
        if (store == null) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, name + " configuration must not be null");
        }
        boolean hasOptions = store.options != null && !store.options.isEmpty();
        if ((store.provider == null || store.provider.isBlank()) && hasOptions) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, name + ".provider is required when options are set");
        }
    }

    private void validateAitherons() {
        if (aitherons == null) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.aitherons configuration must not be null");
        }
        if (aitherons.maxResident != null && aitherons.maxResident <= 0) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.aitherons.max-resident must be positive");
        }
        if (aitherons.maxHistoryTurns != null && aitherons.maxHistoryTurns <= 0) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.aitherons.max-history-turns must be positive");
        }
        if (!aitherons.enabled
            && (aitherons.maxResident != null || aitherons.maxHistoryTurns != null)) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "aither.aitherons.enabled must be true when Aitheron limits are configured"
            );
        }
    }

    private void validateConcurrency() {
        if (concurrency == null) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.concurrency configuration must not be null");
        }
        boolean configured = concurrency.maxInFlight != null
            || concurrency.maxQueued != null
            || concurrency.workerCount != null
            || concurrency.maxPendingEvents != null;
        if (!configured) {
            return;
        }
        if (concurrency.maxInFlight == null) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "aither.concurrency.max-in-flight is required when concurrency is configured"
            );
        }
        if (concurrency.maxPendingEvents != null && concurrency.workerCount == null) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "aither.concurrency.worker-count is required with max-pending-events"
            );
        }
    }

    private void validateService() {
        if (service == null) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.service configuration must not be null");
        }
        if (service.connectTimeout == null || service.connectTimeout.isZero()
            || service.connectTimeout.isNegative()) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.service.connect-timeout must be positive");
        }
        if (service.requestTimeout == null || service.requestTimeout.isZero()
            || service.requestTimeout.isNegative()) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.service.request-timeout must be positive");
        }
        boolean hasToken = service.bearerToken != null && !service.bearerToken.isBlank();
        boolean hasTokenFile = service.bearerTokenFile != null
            && !service.bearerTokenFile.isBlank();
        if (hasToken && hasTokenFile) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "Configure only one of aither.service.bearer-token and bearer-token-file"
            );
        }
        if (transport == Transport.SERVICE
            && (service.uri == null || service.uri.isBlank())) {
            throw AitherConfigurationException.serviceUriRequired();
        }
        if (service.ssl == null) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "aither.service.ssl configuration must not be null");
        }
        if (transport != Transport.EMBEDDED
            && service.ssl.bundle != null
            && !service.ssl.bundle.isBlank()
            && (service.uri == null
                || !service.uri.regionMatches(true, 0, "https://", 0, 8))) {
            throw AitherConfigurationException.sslBundleRequiresHttps();
        }
    }

    /**
     * Returns the selected transport.
     *
     * @return configured transport
     */
    public Transport getTransport() {
        return transport;
    }

    /**
     * Sets the selected transport.
     *
     * @param transport embedded, service, or auto
     */
    public void setTransport(Transport transport) {
        this.transport = transport;
    }

    /**
     * Returns the embedded Runtime timeout in seconds.
     *
     * @return positive timeout in seconds
     */
    public double getTimeoutSeconds() {
        return timeoutSeconds;
    }

    /**
     * Sets the embedded Runtime timeout.
     *
     * @param timeoutSeconds finite positive seconds
     */
    public void setTimeoutSeconds(double timeoutSeconds) {
        this.timeoutSeconds = timeoutSeconds;
    }

    /**
     * Returns the optional total streaming deadline in seconds.
     *
     * @return nullable finite positive deadline
     */
    public Double getTotalTimeoutSeconds() {
        return totalTimeoutSeconds;
    }

    /**
     * Sets the optional total streaming deadline.
     *
     * @param totalTimeoutSeconds finite positive seconds, or {@code null}
     */
    public void setTotalTimeoutSeconds(Double totalTimeoutSeconds) {
        this.totalTimeoutSeconds = totalTimeoutSeconds;
    }

    /**
     * Returns chat provider configuration.
     *
     * @return chat provider settings
     */
    public Provider getChat() {
        return chat;
    }

    /**
     * Sets chat provider configuration.
     *
     * @param chat provider, model, and options
     */
    public void setChat(Provider chat) {
        this.chat = chat;
    }

    /**
     * Returns embedding provider configuration.
     *
     * @return embedding provider settings
     */
    public Provider getEmbedding() {
        return embedding;
    }

    /**
     * Sets embedding provider configuration.
     *
     * @param embedding provider, model, and options
     */
    public void setEmbedding(Provider embedding) {
        this.embedding = embedding;
    }

    /**
     * Returns VectorStore adapter configuration.
     *
     * @return VectorStore settings
     */
    public Store getVectorStore() {
        return vectorStore;
    }

    /**
     * Sets VectorStore adapter configuration.
     *
     * @param vectorStore adapter and options
     */
    public void setVectorStore(Store vectorStore) {
        this.vectorStore = vectorStore;
    }

    /**
     * Returns SessionStore adapter configuration.
     *
     * @return SessionStore settings
     */
    public Store getSessionStore() {
        return sessionStore;
    }

    /**
     * Sets SessionStore adapter configuration.
     *
     * @param sessionStore adapter and options
     */
    public void setSessionStore(Store sessionStore) {
        this.sessionStore = sessionStore;
    }

    /**
     * Returns resident Aitheron settings.
     *
     * @return Aitheron settings
     */
    public Aitherons getAitherons() {
        return aitherons;
    }

    /**
     * Sets resident Aitheron settings.
     *
     * @param aitherons management and capacity options
     */
    public void setAitherons(Aitherons aitherons) {
        this.aitherons = aitherons;
    }

    /**
     * Returns Runtime concurrency settings.
     *
     * @return concurrency settings
     */
    public Concurrency getConcurrency() {
        return concurrency;
    }

    /**
     * Sets Runtime concurrency settings.
     *
     * @param concurrency queue and worker limits
     */
    public void setConcurrency(Concurrency concurrency) {
        this.concurrency = concurrency;
    }

    /**
     * Returns standalone service client settings.
     *
     * @return service settings
     */
    public Service getService() {
        return service;
    }

    /**
     * Sets standalone service client settings.
     *
     * @param service endpoint and client options
     */
    public void setService(Service service) {
        this.service = service;
    }

    /** Available Runtime transport selections. */
    public enum Transport {
        /** Prefer the embedded Runtime and fall back only when native linkage fails. */
        AUTO,
        /** Require an embedded Runtime. */
        EMBEDDED,
        /** Require the standalone HTTP service. */
        SERVICE
    }

    /** Configuration for a chat or embedding provider. */
    public static class Provider {
        private String provider;
        private String model;
        private Map<String, Object> options = new LinkedHashMap<>();

        /** Creates an empty provider configuration. */
        public Provider() {}

        /**
         * Returns the provider identifier.
         *
         * @return provider name
         */
        public String getProvider() {
            return provider;
        }

        /**
         * Sets the provider identifier.
         *
         * @param provider provider name
         */
        public void setProvider(String provider) {
            this.provider = provider;
        }

        /**
         * Returns the provider model.
         *
         * @return model name
         */
        public String getModel() {
            return model;
        }

        /**
         * Sets the provider model.
         *
         * @param model model name
         */
        public void setModel(String model) {
            this.model = model;
        }

        /**
         * Returns provider-specific options.
         *
         * @return mutable provider option map
         */
        public Map<String, Object> getOptions() {
            return options;
        }

        /**
         * Sets provider-specific options.
         *
         * @param options adapter option map
         */
        public void setOptions(Map<String, Object> options) {
            this.options = options;
        }
    }

    /** Configuration for a VectorStore or SessionStore adapter. */
    public static class Store {
        private String provider;
        private Map<String, Object> options = new LinkedHashMap<>();

        /** Creates an empty store configuration. */
        public Store() {}

        /**
         * Returns the adapter identifier.
         *
         * @return adapter name
         */
        public String getProvider() {
            return provider;
        }

        /**
         * Sets the adapter identifier.
         *
         * @param provider adapter name
         */
        public void setProvider(String provider) {
            this.provider = provider;
        }

        /**
         * Returns adapter-specific options.
         *
         * @return mutable adapter option map
         */
        public Map<String, Object> getOptions() {
            return options;
        }

        /**
         * Sets adapter-specific options.
         *
         * @param options adapter option map
         */
        public void setOptions(Map<String, Object> options) {
            this.options = options;
        }
    }

    /** Configuration for resident Aitheron management. */
    public static class Aitherons {
        private boolean enabled;
        private Integer maxResident;
        private Integer maxHistoryTurns;

        /** Creates default Aitheron settings. */
        public Aitherons() {}

        /**
         * Returns whether Aitheron management is enabled.
         *
         * @return whether management is enabled
         */
        public boolean isEnabled() {
            return enabled;
        }

        /**
         * Enables or disables Aitheron management.
         *
         * @param enabled whether management is enabled
         */
        public void setEnabled(boolean enabled) {
            this.enabled = enabled;
        }

        /**
         * Returns the optional resident Aitheron capacity.
         *
         * @return nullable resident capacity
         */
        public Integer getMaxResident() {
            return maxResident;
        }

        /**
         * Sets resident Aitheron capacity.
         *
         * @param maxResident positive capacity
         */
        public void setMaxResident(Integer maxResident) {
            this.maxResident = maxResident;
        }

        /**
         * Returns the optional retained history capacity in turns.
         *
         * @return nullable history capacity
         */
        public Integer getMaxHistoryTurns() {
            return maxHistoryTurns;
        }

        /**
         * Sets retained history capacity.
         *
         * @param maxHistoryTurns positive turn count
         */
        public void setMaxHistoryTurns(Integer maxHistoryTurns) {
            this.maxHistoryTurns = maxHistoryTurns;
        }
    }

    /** Configuration for the Runtime's bounded execution queue and worker pool. */
    public static class Concurrency {
        private Integer maxInFlight;
        private Integer maxQueued;
        private Integer workerCount;
        private Integer maxPendingEvents;

        /** Creates empty concurrency settings. */
        public Concurrency() {}

        /**
         * Returns the maximum number of in-flight executions.
         *
         * @return nullable execution limit
         */
        public Integer getMaxInFlight() {
            return maxInFlight;
        }

        /**
         * Sets the maximum in-flight executions.
         *
         * @param maxInFlight positive execution limit
         */
        public void setMaxInFlight(Integer maxInFlight) {
            this.maxInFlight = maxInFlight;
        }

        /**
         * Returns the maximum number of queued executions.
         *
         * @return nullable queue limit
         */
        public Integer getMaxQueued() {
            return maxQueued;
        }

        /**
         * Sets the maximum queued executions.
         *
         * @param maxQueued non-negative queue limit
         */
        public void setMaxQueued(Integer maxQueued) {
            this.maxQueued = maxQueued;
        }

        /**
         * Returns the optional native worker count.
         *
         * @return nullable worker count
         */
        public Integer getWorkerCount() {
            return workerCount;
        }

        /**
         * Sets the native worker count.
         *
         * @param workerCount positive worker count
         */
        public void setWorkerCount(Integer workerCount) {
            this.workerCount = workerCount;
        }

        /**
         * Returns the optional native pending-event limit.
         *
         * @return nullable event limit
         */
        public Integer getMaxPendingEvents() {
            return maxPendingEvents;
        }

        /**
         * Sets the native pending-event limit.
         *
         * @param maxPendingEvents positive event limit
         */
        public void setMaxPendingEvents(Integer maxPendingEvents) {
            this.maxPendingEvents = maxPendingEvents;
        }
    }

    /** Configuration for the standalone HTTP client. */
    public static class Service {
        private String uri;
        private String bearerToken;
        private String bearerTokenFile;
        private Duration connectTimeout = Duration.ofSeconds(2);
        private Duration requestTimeout = Duration.ofSeconds(30);
        private Ssl ssl = new Ssl();

        /** Creates service settings with the client timeout defaults. */
        public Service() {}

        /**
         * Returns the service endpoint URI.
         *
         * @return service URI, or {@code null}
         */
        public String getUri() {
            return uri;
        }

        /**
         * Sets the service endpoint URI.
         *
         * @param uri HTTP or HTTPS service endpoint
         */
        public void setUri(String uri) {
            this.uri = uri;
        }

        /**
         * Returns the optional bearer token.
         *
         * @return bearer token, or {@code null}
         */
        public String getBearerToken() {
            return bearerToken;
        }

        /**
         * Sets the optional bearer token.
         *
         * @param bearerToken service credential
         */
        public void setBearerToken(String bearerToken) {
            this.bearerToken = bearerToken;
        }

        /**
         * Returns the optional bearer-token file path.
         *
         * @return file path, or {@code null}
         */
        public String getBearerTokenFile() {
            return bearerTokenFile;
        }

        /**
         * Sets the bearer-token file path.
         *
         * @param bearerTokenFile path relative to the process directory
         */
        public void setBearerTokenFile(String bearerTokenFile) {
            this.bearerTokenFile = bearerTokenFile;
        }

        /**
         * Returns the HTTP connection timeout.
         *
         * @return connection timeout
         */
        public Duration getConnectTimeout() {
            return connectTimeout;
        }

        /**
         * Sets the HTTP connection timeout.
         *
         * @param connectTimeout positive duration
         */
        public void setConnectTimeout(Duration connectTimeout) {
            this.connectTimeout = connectTimeout;
        }

        /**
         * Returns the HTTP request timeout.
         *
         * @return request timeout
         */
        public Duration getRequestTimeout() {
            return requestTimeout;
        }

        /**
         * Sets the HTTP request timeout.
         *
         * @param requestTimeout positive duration
         */
        public void setRequestTimeout(Duration requestTimeout) {
            this.requestTimeout = requestTimeout;
        }

        /**
         * Returns TLS settings for HTTPS service connections.
         *
         * @return SSL bundle selection
         */
        public Ssl getSsl() {
            return ssl;
        }

        /**
         * Sets TLS settings for HTTPS service connections.
         *
         * @param ssl SSL bundle selection
         */
        public void setSsl(Ssl ssl) {
            this.ssl = ssl;
        }
    }

    /** TLS settings for the standalone service client. */
    public static class Ssl {
        private String bundle;

        /** Creates empty TLS settings. */
        public Ssl() {}

        /**
         * Returns the Spring SSL bundle name.
         *
         * @return bundle name, or {@code null}
         */
        public String getBundle() {
            return bundle;
        }

        /**
         * Selects a Spring SSL bundle.
         *
         * @param bundle Spring SSL bundle name
         */
        public void setBundle(String bundle) {
            this.bundle = bundle;
        }
    }
}
