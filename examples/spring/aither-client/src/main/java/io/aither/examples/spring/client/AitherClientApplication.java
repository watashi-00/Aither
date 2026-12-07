package io.aither.examples.spring.client;

import io.aither.sdk.client.AitherClient;
import io.aither.sdk.embedding.Embedding;
import org.springframework.boot.ApplicationRunner;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.context.annotation.Bean;

@SpringBootApplication
public class AitherClientApplication {
    public static void main(String[] args) {
        SpringApplication.run(AitherClientApplication.class, args);
    }

    @Bean
    ApplicationRunner embeddingExample(AitherClient client) {
        return args -> {
            Embedding embedding = client.embed("Aither is an embeddable AI runtime.");
            System.out.printf(
                "Model: %s%nDimensions: %d%n",
                embedding.model(),
                embedding.dimensions()
            );
        };
    }
}
