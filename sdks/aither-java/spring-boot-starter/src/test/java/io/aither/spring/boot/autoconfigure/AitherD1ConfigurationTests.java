package io.aither.spring.boot.autoconfigure;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpServer;
import io.aither.sdk.client.AitherClient;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.Enumeration;
import java.util.List;
import java.util.Properties;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BiConsumer;
import java.util.function.Consumer;
import org.junit.jupiter.api.Test;
import org.springframework.boot.autoconfigure.AutoConfigurations;
import org.springframework.boot.diagnostics.FailureAnalysis;
import org.springframework.boot.diagnostics.FailureAnalyzer;
import org.springframework.boot.ssl.SslBundle;
import org.springframework.boot.ssl.SslBundles;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;

final class AitherD1ConfigurationTests {
    private final ApplicationContextRunner contextRunner = new ApplicationContextRunner()
        .withConfiguration(AutoConfigurations.of(
            AitherAutoConfiguration.class,
            AitherClientAutoConfiguration.class
        ));

    @Test
    void clientCustomizerAndBearerTokenPropertyWorkWithoutNativeRuntime() throws IOException {
        AtomicReference<String> authorization = new AtomicReference<>();
        AtomicReference<String> requestId = new AtomicReference<>();
        HttpServer server = startHealthServer(authorization, requestId);
        try {
            contextRunner
                .withPropertyValues(
                    "aither.transport=service",
                    "aither.service.uri=http://127.0.0.1:" + server.getAddress().getPort(),
                    "aither.service.bearer-token=config-tree-token-0123456789abcdefghij\n"
                )
                .withBean(
                    AitherClientCustomizer.class,
                    () -> builder -> builder.requestId("customizer-request")
                )
                .run(context -> {
                    assertNull(context.getStartupFailure());
                    assertTrue(context.getBean(AitherClient.class).health());
                    assertEquals("Bearer config-tree-token-0123456789abcdefghij", authorization.get());
                    assertEquals("customizer-request", requestId.get());
                });
        } finally {
            server.stop(0);
        }
    }

    @Test
    void sslBundleIsAppliedToTheHttpsClient() {
        TestSslBundles sslBundles = new TestSslBundles();
        contextRunner
            .withPropertyValues(
                "aither.transport=service",
                "aither.service.uri=https://localhost:8443",
                "aither.service.ssl.bundle=test-client"
            )
            .withBean(SslBundles.class, () -> sslBundles)
            .run(context -> {
                assertNull(context.getStartupFailure());
                assertEquals(
                    AitherClient.Transport.SERVICE,
                    context.getBean(AitherClient.class).transport()
                );
                assertEquals("test-client", sslBundles.requestedBundle.get());
            });
    }

    @Test
    void failureAnalyzerExplainsCommonConfigurationErrors() throws IOException {
        AitherFailureAnalyzer analyzer = new AitherFailureAnalyzer();
        Enumeration<URL> resources = getClass().getClassLoader()
            .getResources("META-INF/spring.factories");
        boolean registered = false;
        while (resources.hasMoreElements()) {
            Properties factories = new Properties();
            try (var input = resources.nextElement().openStream()) {
                factories.load(input);
            }
            String analyzers = factories.getProperty(FailureAnalyzer.class.getName(), "");
            for (String factory : analyzers.split(",")) {
                if (AitherFailureAnalyzer.class.getName().equals(factory.trim())) {
                    registered = true;
                    break;
                }
            }
        }
        assertTrue(registered);

        AitherProperties missingProvider = new AitherProperties();
        missingProvider.getChat().setProvider("ollama");
        AitherConfigurationException providerFailure = assertThrows(
            AitherConfigurationException.class,
            missingProvider::validate
        );
        FailureAnalysis providerAnalysis = analyzer.analyze(providerFailure);
        assertNotNull(providerAnalysis);
        assertTrue(providerAnalysis.getDescription().contains("aither.chat.model"));
        assertTrue(providerAnalysis.getAction().contains("provider and model"));

        AitherProperties missingUri = new AitherProperties();
        missingUri.setTransport(AitherProperties.Transport.SERVICE);
        AitherConfigurationException uriFailure = assertThrows(
            AitherConfigurationException.class,
            missingUri::validate
        );
        FailureAnalysis uriAnalysis = analyzer.analyze(uriFailure);
        assertNotNull(uriAnalysis);
        assertTrue(uriAnalysis.getAction().contains("aither.service.uri"));

        AitherProperties insecureService = new AitherProperties();
        insecureService.setTransport(AitherProperties.Transport.SERVICE);
        insecureService.getService().setUri("http://192.0.2.1:8080");
        insecureService.getService().setBearerToken("test-token-0123456789-abcdefghij");
        AitherConfigurationException bearerFailure = assertThrows(
            AitherConfigurationException.class,
            () -> AitherClientAutoConfiguration.createClient(
                insecureService,
                null,
                () -> {
                    throw new AssertionError("service transport must not create a Runtime");
                }
            )
        );
        FailureAnalysis bearerAnalysis = analyzer.analyze(
            new IllegalStateException("client creation failed", bearerFailure)
        );
        assertNotNull(bearerAnalysis);
        assertTrue(bearerAnalysis.getAction().contains("Use HTTPS"));

        FailureAnalysis nativeAnalysis = analyzer.analyze(
            AitherRuntimeFactory.embeddedUnavailable(
                new UnsatisfiedLinkError("simulated native load failure")
            )
        );
        assertNotNull(nativeAnalysis);
        assertTrue(nativeAnalysis.getAction().contains("aither.transport=service"));
    }

    @Test
    void missingServiceUriIsAnalyzedDuringSpringStartup() {
        contextRunner
            .withPropertyValues("aither.transport=service")
            .run(context -> {
                Throwable failure = context.getStartupFailure();
                assertNotNull(failure);
                FailureAnalysis analysis = new AitherFailureAnalyzer().analyze(failure);
                assertNotNull(analysis);
                assertTrue(analysis.getAction().contains("aither.service.uri"));
            });
    }

    private static HttpServer startHealthServer(
        AtomicReference<String> authorization,
        AtomicReference<String> requestId
    ) throws IOException {
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/healthz", exchange -> {
            authorization.set(exchange.getRequestHeaders().getFirst("Authorization"));
            requestId.set(exchange.getRequestHeaders().getFirst("X-Request-ID"));
            byte[] body = "{\"status\":\"ok\"}".getBytes(StandardCharsets.UTF_8);
            exchange.getResponseHeaders().set("Content-Type", "application/json");
            exchange.sendResponseHeaders(200, body.length);
            try (var output = exchange.getResponseBody()) {
                output.write(body);
            }
        });
        server.start();
        return server;
    }

    private static final class TestSslBundles implements SslBundles {
        private final AtomicReference<String> requestedBundle = new AtomicReference<>();

        @Override
        public SslBundle getBundle(String bundleName) {
            requestedBundle.set(bundleName);
            return SslBundle.systemDefault();
        }

        @Override
        public void addBundleUpdateHandler(
            String bundleName,
            Consumer<SslBundle> updateHandler
        ) {}

        @Override
        public void addBundleRegisterHandler(
            BiConsumer<String, SslBundle> registerHandler
        ) {}

        @Override
        public List<String> getBundleNames() {
            return List.of("test-client");
        }
    }
}
