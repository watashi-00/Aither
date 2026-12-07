package io.aither.spring.ai;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;

import io.aither.sdk.client.AitherClient;
import io.aither.spring.boot.autoconfigure.AitherProperties;
import org.junit.jupiter.api.Test;
import org.springframework.ai.embedding.EmbeddingModel;
import org.springframework.boot.autoconfigure.AutoConfigurations;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

final class AitherSpringAiAutoConfigurationTest {
    private final ApplicationContextRunner contextRunner = new ApplicationContextRunner()
        .withConfiguration(AutoConfigurations.of(AitherSpringAiAutoConfiguration.class))
        .withUserConfiguration(TestConfiguration.class);

    @Test
    void activatesEmbeddingModelOnlyWhenSelected() {
        contextRunner.run(context ->
            assertFalse(context.getBeansOfType(EmbeddingModel.class).size() > 0)
        );

        contextRunner
            .withPropertyValues(
                "spring.ai.model.embedding=aither",
                "spring.ai.aither.embedding.options.dimensions=2"
            )
            .run(context -> {
                assertEquals(1, context.getBeansOfType(EmbeddingModel.class).size());
                AitherEmbeddingModel model = context.getBean(AitherEmbeddingModel.class);
                assertEquals("embedding-model", model.getOptions().model());
                assertEquals(2, model.getOptions().dimensions());
                assertFalse(context.getBeansOfType(
                    org.springframework.ai.chat.model.ChatModel.class
                ).size() > 0);
            });
    }

    @Configuration(proxyBeanMethods = false)
    static class TestConfiguration {
        @Bean
        AitherProperties aitherProperties() {
            AitherProperties properties = new AitherProperties();
            properties.setTransport(AitherProperties.Transport.SERVICE);
            properties.getService().setUri("http://127.0.0.1:8080");
            properties.getEmbedding().setProvider("ollama");
            properties.getEmbedding().setModel("embedding-model");
            return properties;
        }

        @Bean(destroyMethod = "close")
        AitherClient aitherClient() {
            return AitherClient.builder()
                .mode(AitherClient.Mode.SERVICE_ONLY)
                .serviceUri("http://127.0.0.1:8080")
                .build();
        }
    }
}
