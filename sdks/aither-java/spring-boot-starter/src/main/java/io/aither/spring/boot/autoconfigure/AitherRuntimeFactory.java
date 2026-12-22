package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.embedding.EmbeddingProviderConfig;
import io.aither.sdk.retrieval.VectorStoreConfig;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.AitherRuntimeBuilder;
import io.aither.sdk.runtime.SessionStoreConfig;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

final class AitherRuntimeFactory {
    private AitherRuntimeFactory() {}

    static AitherRuntime build(AitherProperties properties) {
        return build(properties, List.of());
    }

    static AitherRuntime build(
        AitherProperties properties,
        Iterable<AitherRuntimeBuilderCustomizer> customizers
    ) {
        return createBuilder(properties, customizers).build();
    }

    static AitherRuntimeBuilder createBuilder(
        AitherProperties properties,
        Iterable<AitherRuntimeBuilderCustomizer> customizers
    ) {
        properties.validate();
        AitherRuntimeBuilder builder = AitherRuntime.builder()
            .timeoutSeconds(properties.getTimeoutSeconds());
        if (properties.getTotalTimeoutSeconds() != null) {
            builder.totalTimeoutSeconds(properties.getTotalTimeoutSeconds());
        }

        AitherProperties.Provider chat = properties.getChat();
        if (chat.getProvider() != null && !chat.getProvider().isBlank()) {
            builder.chatProvider(ChatProviderConfig.builder(chat.getProvider())
                .options(providerOptions(chat)).build());
        }
        AitherProperties.Provider embedding = properties.getEmbedding();
        if (embedding.getProvider() != null && !embedding.getProvider().isBlank()) {
            builder.embeddingProvider(EmbeddingProviderConfig.builder(embedding.getProvider())
                .options(providerOptions(embedding)).build());
        }
        AitherProperties.Store vectorStore = properties.getVectorStore();
        if (vectorStore.getProvider() != null && !vectorStore.getProvider().isBlank()) {
            builder.vectorStore(VectorStoreConfig.builder(vectorStore.getProvider())
                .options(storeOptions(vectorStore)).build());
        }
        AitherProperties.Store sessionStore = properties.getSessionStore();
        if (sessionStore.getProvider() != null && !sessionStore.getProvider().isBlank()) {
            builder.sessionStore(SessionStoreConfig.builder(sessionStore.getProvider())
                .options(storeOptions(sessionStore)).build());
        }

        AitherProperties.Aitherons aitherons = properties.getAitherons();
        if (aitherons.isEnabled()) {
            builder.enableAitherons();
        }
        if (aitherons.getMaxResident() != null) {
            builder.maxResidentAitherons(aitherons.getMaxResident());
        }
        if (aitherons.getMaxHistoryTurns() != null) {
            builder.maxAitheronHistoryTurns(aitherons.getMaxHistoryTurns());
        }

        AitherProperties.Concurrency concurrency = properties.getConcurrency();
        if (concurrency.getMaxInFlight() != null) {
            int maxInFlight = concurrency.getMaxInFlight();
            int maxQueued = concurrency.getMaxQueued() == null
                ? 0
                : concurrency.getMaxQueued();
            if (concurrency.getMaxPendingEvents() != null) {
                builder.concurrency(
                    maxInFlight,
                    maxQueued,
                    concurrency.getWorkerCount(),
                    concurrency.getMaxPendingEvents()
                );
            } else if (concurrency.getWorkerCount() != null) {
                builder.concurrency(
                    maxInFlight,
                    maxQueued,
                    concurrency.getWorkerCount()
                );
            } else {
                builder.concurrency(maxInFlight, maxQueued);
            }
        }
        for (AitherRuntimeBuilderCustomizer customizer : customizers) {
            customizer.customize(builder);
        }
        return builder;
    }

    static AitherConfigurationException embeddedUnavailable(LinkageError cause) {
        String message = "Aither embedded Runtime could not load native libraries for "
            + System.getProperty("os.name", "unknown") + "/" + System.getProperty("os.arch", "unknown")
            + ". Supported platforms are Windows x86_64, Linux x86_64/aarch64 (glibc 2.17+), and macOS arm64. "
            + "Use aither.transport=service and configure aither.service.uri on other platforms.";
        return AitherConfigurationException.nativeRuntimeUnavailable(message, cause);
    }

    private static Map<String, Object> providerOptions(AitherProperties.Provider provider) {
        Map<String, Object> options = provider.getOptions() == null
            ? new LinkedHashMap<>()
            : new LinkedHashMap<>(provider.getOptions());
        options.put("model", provider.getModel());
        return options;
    }

    private static Map<String, Object> storeOptions(AitherProperties.Store store) {
        return store.getOptions() == null
            ? Map.of()
            : new LinkedHashMap<>(store.getOptions());
    }
}
