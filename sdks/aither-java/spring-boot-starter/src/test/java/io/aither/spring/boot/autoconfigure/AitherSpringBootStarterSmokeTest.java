package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.client.AitherClient;
import io.aither.sdk.runtime.AitherRuntime;
import java.util.Map;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.WebApplicationType;
import org.springframework.boot.autoconfigure.EnableAutoConfiguration;
import org.springframework.boot.SpringBootConfiguration;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.context.annotation.Bean;

/** Focused executable smoke tests for the starter's transport and lifecycle behavior. */
public final class AitherSpringBootStarterSmokeTest {
    private static int runtimeCustomizerCalls;

    private AitherSpringBootStarterSmokeTest() {}

    public static void main(String[] args) {
        if (args.length != 1) {
            throw new IllegalArgumentException("Expected --service-only or --embedded");
        }
        if ("--service-only".equals(args[0])) {
            serviceModeStartsWithoutEmbeddedRuntime();
            invalidServiceConfigurationFails();
            autoModeFallsBackOnlyForLinkageErrors();
            return;
        }
        if ("--embedded".equals(args[0])) {
            embeddedRuntimeFollowsContextLifecycle();
            return;
        }
        throw new IllegalArgumentException("Unknown smoke-test mode: " + args[0]);
    }

    private static void serviceModeStartsWithoutEmbeddedRuntime() {
        SpringApplication application = application();
        application.setDefaultProperties(Map.of(
            "aither.transport", "service",
            "aither.service.uri", "http://127.0.0.1:8080"
        ));
        try (ConfigurableApplicationContext context = application.run()) {
            AitherClient client = context.getBean(AitherClient.class);
            require(client.transport() == AitherClient.Transport.SERVICE,
                "service mode did not select the service transport");
            require(context.getBeansOfType(AitherRuntime.class).isEmpty(),
                "service mode unexpectedly created an embedded Runtime");
            require(context.getBean(AitherRuntimeAccess.class).runtime().isEmpty(),
                "service mode exposed an embedded Runtime");
        }
    }

    private static void autoModeFallsBackOnlyForLinkageErrors() {
        AitherProperties properties = new AitherProperties();
        properties.setTransport(AitherProperties.Transport.AUTO);
        properties.getService().setUri("http://127.0.0.1:8080");
        AitherClient client = AitherClientAutoConfiguration.createClient(
            properties,
            null,
            () -> {
                throw new UnsatisfiedLinkError("simulated native load failure");
            }
        );
        require(client.transport() == AitherClient.Transport.SERVICE,
            "auto mode did not fall back after a linkage failure");
        client.close();

        expectFailure(IllegalStateException.class, () ->
            AitherClientAutoConfiguration.createClient(
                properties,
                null,
                () -> {
                    throw new IllegalStateException("simulated provider configuration failure");
                }
            )
        );
    }

    private static void invalidServiceConfigurationFails() {
        SpringApplication application = application();
        application.setDefaultProperties(Map.of("aither.transport", "service"));
        boolean failed = false;
        try {
            application.run().close();
        } catch (RuntimeException expected) {
            failed = true;
        }
        require(failed, "service mode without a URI did not fail during startup");
    }

    private static void embeddedRuntimeFollowsContextLifecycle() {
        SpringApplication application = application();
        application.setDefaultProperties(Map.of(
            "aither.transport", "embedded",
            "aither.service.ssl.bundle", "unused-bundle"
        ));
        int customizerCallsBefore = runtimeCustomizerCalls;
        AitherRuntime runtime;
        try (ConfigurableApplicationContext context = application.run()) {
            runtime = context.getBean(AitherRuntime.class);
            require(runtimeCustomizerCalls == customizerCallsBefore + 1,
                "embedded Runtime customizer was not called");
            require(runtime.isStarted(), "embedded Runtime was not started with the context");
            require(context.getBean(AitherRuntimeAccess.class).runtime().orElseThrow() == runtime,
                "Runtime access did not return the context-owned Runtime");
            require(
                context.getBean(AitherClient.class).transport() == AitherClient.Transport.EMBEDDED,
                "the service client did not share the context Runtime"
            );
        }
        require(runtime.isClosed(), "embedded Runtime was not closed with the context");

        AitherRuntime autoRuntime;
        AitherRuntimeAccess autoRuntimeAccess;
        try (ConfigurableApplicationContext context = application().run()) {
            require(
                context.getBean(AitherClient.class).transport() == AitherClient.Transport.EMBEDDED,
                "auto mode did not select the available embedded Runtime"
            );
            require(runtimeCustomizerCalls == customizerCallsBefore + 2,
                "auto Runtime customizer was not called");
            autoRuntimeAccess = context.getBean(AitherRuntimeAccess.class);
            autoRuntime = autoRuntimeAccess.runtime().orElseThrow();
            require(autoRuntime.isStarted(), "auto Runtime was not started with the client");
        }
        require(autoRuntime.isClosed(), "auto Runtime was not closed with the client");
        require(autoRuntimeAccess.runtime().isEmpty(), "closed auto Runtime remained accessible");
    }

    private static SpringApplication application() {
        SpringApplication application = new SpringApplication(SmokeApplication.class);
        application.setWebApplicationType(WebApplicationType.NONE);
        application.setLogStartupInfo(false);
        return application;
    }

    private static void expectFailure(Class<? extends Throwable> expected, Runnable action) {
        try {
            action.run();
        } catch (Throwable failure) {
            if (expected.isInstance(failure)) {
                return;
            }
            throw new AssertionError("Unexpected failure type: " + failure, failure);
        }
        throw new AssertionError("Expected failure of type " + expected.getName());
    }

    private static void require(boolean condition, String message) {
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    @SpringBootConfiguration
    @EnableAutoConfiguration
    static class SmokeApplication {
        @Bean
        AitherRuntimeBuilderCustomizer runtimeBuilderCustomizer() {
            return builder -> {
                builder.timeoutSeconds(60);
                runtimeCustomizerCalls++;
            };
        }
    }
}
