package io.aither.spring.ai;

import io.aither.sdk.client.AitherClient;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.spring.boot.autoconfigure.AitherClientAutoConfiguration;
import io.aither.spring.boot.autoconfigure.AitherProperties;
import io.aither.spring.boot.autoconfigure.AitherRuntimeAccess;
import java.math.BigDecimal;
import java.util.LinkedHashMap;
import java.util.Map;
import org.springframework.ai.chat.model.ChatModel;
import org.springframework.ai.embedding.EmbeddingModel;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnClass;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;

/** Auto-configures the opt-in Aither Spring AI model adapters. */
@AutoConfiguration(after = AitherClientAutoConfiguration.class)
@ConditionalOnClass(name = {
    "org.springframework.ai.chat.model.ChatModel",
    "org.springframework.ai.embedding.EmbeddingModel"
})
@EnableConfigurationProperties(AitherSpringAiProperties.class)
public class AitherSpringAiAutoConfiguration {
    /** Creates the auto-configuration. */
    public AitherSpringAiAutoConfiguration() {}

    @Bean
    @ConditionalOnProperty(name = "spring.ai.model.embedding", havingValue = "aither")
    @ConditionalOnBean(AitherClient.class)
    @ConditionalOnMissingBean(EmbeddingModel.class)
    AitherEmbeddingModel aitherEmbeddingModel(
        AitherClient client,
        AitherProperties properties,
        AitherSpringAiProperties springAiProperties
    ) {
        properties.validate();
        AitherProperties.Provider embedding = requireConfiguredProvider(
            properties.getEmbedding(),
            "aither.embedding"
        );
        Integer dimensions = embeddingDimensions(
            embedding,
            springAiProperties.getEmbedding()
        );
        return new AitherEmbeddingModel(client, embedding.getModel(), dimensions);
    }

    @Bean
    @ConditionalOnProperty(name = "spring.ai.model.chat", havingValue = "aither")
    @ConditionalOnBean({AitherClient.class, AitherRuntimeAccess.class})
    @ConditionalOnMissingBean(ChatModel.class)
    AitherChatModel aitherChatModel(
        AitherClient client,
        AitherRuntimeAccess runtimeAccess,
        AitherProperties properties,
        AitherSpringAiProperties springAiProperties
    ) {
        properties.validate();
        AitherProperties.Provider chat = requireConfiguredProvider(
            properties.getChat(),
            "aither.chat"
        );
        if (client.transport() != AitherClient.Transport.EMBEDDED) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "The Aither Spring AI ChatModel requires embedded transport; "
                    + "remote chat is not available yet"
            );
        }
        AitherRuntime runtime = runtimeAccess.runtime().orElseThrow(() ->
            new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "The embedded Aither Runtime is not available to the ChatModel"
            )
        );
        Map<String, Object> defaultOptions = chat.getOptions() == null
            ? new LinkedHashMap<>()
            : new LinkedHashMap<>(chat.getOptions());
        defaultOptions.putAll(springAiProperties.getChat().getOptions());
        return new AitherChatModel(runtime, chat.getModel(), defaultOptions);
    }

    private static AitherProperties.Provider requireConfiguredProvider(
        AitherProperties.Provider provider,
        String property
    ) {
        if (provider.getProvider() == null || provider.getProvider().isBlank()
            || provider.getModel() == null || provider.getModel().isBlank()) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                property + ".provider and " + property + ".model are required"
            );
        }
        return provider;
    }

    private static Integer embeddingDimensions(
        AitherProperties.Provider provider,
        AitherSpringAiProperties.Model springAiOptions
    ) {
        Map<String, Object> options = springAiOptions.getOptions();
        if (options == null) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "spring.ai.aither.embedding.options must not be null"
            );
        }
        for (String key : options.keySet()) {
            if (!key.equals("model") && !key.equals("dimensions")) {
                throw new AitherException(
                    AitherErrorCode.INVALID_CONFIGURATION, 
                    "spring.ai.aither.embedding.options supports only model and dimensions"
                );
            }
        }
        Object requestedModel = options.get("model");
        if (requestedModel != null && !provider.getModel().equals(requestedModel)) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "spring.ai.aither.embedding.options.model cannot change the configured model"
            );
        }
        Map<String, Object> configuredOptions = provider.getOptions();
        Object configuredDimensions = configuredOptions == null
            ? null
            : configuredOptions.get("dimensions");
        Object requestedDimensions = options.get("dimensions");
        Integer configured = parseDimensions(
            configuredDimensions,
            "aither.embedding.options.dimensions"
        );
        Integer requested = parseDimensions(
            requestedDimensions,
            "spring.ai.aither.embedding.options.dimensions"
        );
        if (configured != null && requested != null && !configured.equals(requested)) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "Spring AI embedding dimensions must match aither.embedding.options.dimensions"
            );
        }
        return requested == null ? configured : requested;
    }

    private static Integer parseDimensions(Object value, String property) {
        if (value == null) {
            return null;
        }
        try {
            int dimensions = new BigDecimal(value.toString()).intValueExact();
            if (dimensions <= 0) {
                throw new AitherException(
                    AitherErrorCode.INVALID_CONFIGURATION, property + " must be positive");
            }
            return dimensions;
        } catch (NumberFormatException | ArithmeticException invalid) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, property + " must be a positive integer", invalid);
        }
    }
}
