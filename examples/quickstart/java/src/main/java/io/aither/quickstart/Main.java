package io.aither.quickstart;

import io.aither.sdk.retrieval.VectorStoreConfig;
import io.aither.sdk.runtime.AitherRuntime;
import java.io.IOException;
import java.nio.file.Path;
import java.util.concurrent.CountDownLatch;

public final class Main {
    private Main() {
    }

    public static void main(String[] args) throws Exception {
        int port = readPort(System.getenv("AITHER_PORT"));
        Path workspaceFile = configuredPath(
            "AITHER_DATA_FILE",
            "examples/quickstart/java/data/workspace.json"
        );
        Path webDirectory = configuredPath(
            "AITHER_WEB_DIST",
            "examples/quickstart/web/dist"
        );

        AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider("ollama", "llama3.2:latest")
            .embeddingProvider("ollama", "nomic-embed-text:latest")
            .vectorStore(VectorStoreConfig.builder("memory").build())
            .timeoutSeconds(90)
            .maxInstructionsPerCall(100_000_000L)
            .build()
            .start();

        QuickstartServer server;
        try {
            WorkspaceStore store = WorkspaceStore.open(workspaceFile);
            server = new QuickstartServer(runtime, store, webDirectory, port);
            server.start();
        } catch (IOException | RuntimeException error) {
            runtime.close();
            throw error;
        }

        Runtime.getRuntime().addShutdownHook(new Thread(server::close, "aither-shutdown"));
        new CountDownLatch(1).await();
    }

    private static Path configuredPath(String environmentName, String defaultValue) {
        String configured = System.getenv(environmentName);
        return Path.of(configured == null || configured.isBlank() ? defaultValue : configured)
            .toAbsolutePath()
            .normalize();
    }

    private static int readPort(String configured) {
        int port = configured == null || configured.isBlank()
            ? 3001
            : Integer.parseInt(configured);
        if (port < 1 || port > 65_535) {
            throw new IllegalArgumentException("AITHER_PORT must be between 1 and 65535.");
        }
        return port;
    }
}
