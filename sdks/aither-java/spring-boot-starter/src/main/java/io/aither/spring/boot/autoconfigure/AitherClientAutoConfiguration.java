package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.client.AitherClient;
import io.aither.sdk.runtime.AitherRuntime;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.InvalidPathException;
import java.nio.file.Path;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Supplier;
import java.util.logging.Level;
import java.util.logging.Logger;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.boot.autoconfigure.condition.ConditionalOnClass;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.context.annotation.Bean;

/** Auto-configures the optional Aither service client. */
@AutoConfiguration(after = AitherAutoConfiguration.class)
@ConditionalOnClass(name = "io.aither.sdk.client.AitherClient")
public class AitherClientAutoConfiguration {
    private static final Logger LOGGER =
        Logger.getLogger(AitherClientAutoConfiguration.class.getName());

    /** Creates the auto-configuration. */
    public AitherClientAutoConfiguration() {}

    @Bean
    @ConditionalOnMissingBean(AitherRuntimeAccess.class)
    AitherRuntimeAccess aitherRuntimeAccess() {
        return new AitherRuntimeAccess();
    }

    @Bean(destroyMethod = "close")
    @ConditionalOnMissingBean(AitherClient.class)
    AitherClient aitherClient(
        AitherProperties properties,
        ObjectProvider<AitherRuntime> runtimes,
        AitherRuntimeAccess runtimeAccess
    ) {
        properties.validate();
        AitherRuntime runtime = properties.getTransport() == AitherProperties.Transport.SERVICE
            ? null
            : runtimes.getIfAvailable();
        AtomicReference<AitherRuntime> candidate = new AtomicReference<>();
        AitherClient client = createClient(properties, runtime, () -> {
            AitherRuntime created = AitherRuntimeFactory.build(properties);
            candidate.set(created);
            return created;
        });
        if (client.transport() == AitherClient.Transport.EMBEDDED) {
            AitherRuntime selected = runtime != null ? runtime : candidate.get();
            if (selected == null) {
                throw new IllegalStateException(
                    "Embedded transport selected without an AitherRuntime"
                );
            }
            runtimeAccess.setRuntime(selected);
        } else {
            runtimeAccess.clear();
        }
        return client;
    }

    static AitherClient createClient(
        AitherProperties properties,
        AitherRuntime runtime,
        Supplier<AitherRuntime> runtimeFactory
    ) {
        properties.validate();
        AitherProperties.Service service = properties.getService();
        AitherClient.Builder builder = AitherClient.builder()
            .connectTimeout(service.getConnectTimeout())
            .requestTimeout(service.getRequestTimeout());
        if (properties.getTransport() != AitherProperties.Transport.EMBEDDED
            && service.getUri() != null && !service.getUri().isBlank()) {
            builder.serviceUri(service.getUri());
        }
        String bearerToken = properties.getTransport() == AitherProperties.Transport.EMBEDDED
            ? null
            : readBearerToken(service);
        if (bearerToken != null) {
            builder.bearerToken(bearerToken);
        }

        switch (properties.getTransport()) {
            case SERVICE:
                return builder.mode(AitherClient.Mode.SERVICE_ONLY).build();
            case EMBEDDED:
                if (runtime == null) {
                    throw new IllegalStateException(
                        "No AitherRuntime bean is available for embedded transport"
                    );
                }
                return builder.mode(AitherClient.Mode.EMBEDDED_ONLY)
                    .embeddedRuntime(runtime)
                    .build();
            case AUTO:
                if (runtime != null) {
                    return builder.mode(AitherClient.Mode.AUTO)
                        .embeddedRuntime(runtime)
                        .build();
                }
                return builder.mode(AitherClient.Mode.AUTO)
                    .embeddedRuntime(() -> createForAuto(properties, runtimeFactory))
                    .build();
            default:
                throw new IllegalStateException(
                    "Unsupported Aither transport: " + properties.getTransport()
                );
        }
    }

    private static AitherRuntime createForAuto(
        AitherProperties properties,
        Supplier<AitherRuntime> runtimeFactory
    ) {
        try {
            return runtimeFactory.get();
        } catch (LinkageError unavailable) {
            String serviceUri = properties.getService().getUri();
            if (serviceUri != null && !serviceUri.isBlank()) {
                LOGGER.log(
                    Level.WARNING,
                    "Aither embedded Runtime could not load on {0}/{1}; a service fallback is configured.",
                    new Object[] {
                        System.getProperty("os.name", "unknown"),
                        System.getProperty("os.arch", "unknown")
                    }
                );
                throw unavailable;
            }
            throw AitherRuntimeFactory.embeddedUnavailable(unavailable);
        }
    }

    private static String readBearerToken(AitherProperties.Service service) {
        if (service.getBearerToken() != null && !service.getBearerToken().isBlank()) {
            return service.getBearerToken();
        }
        if (service.getBearerTokenFile() == null || service.getBearerTokenFile().isBlank()) {
            return null;
        }
        try {
            String token = Files.readString(
                Path.of(service.getBearerTokenFile()),
                StandardCharsets.UTF_8
            ).strip();
            if (token.isEmpty()) {
                throw new IllegalStateException("aither.service.bearer-token-file is empty");
            }
            return token;
        } catch (IOException | InvalidPathException error) {
            throw new IllegalStateException(
                "Could not read aither.service.bearer-token-file",
                error
            );
        }
    }
}
