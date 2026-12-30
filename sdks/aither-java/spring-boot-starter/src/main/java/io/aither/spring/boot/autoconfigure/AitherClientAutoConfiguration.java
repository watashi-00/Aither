package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.client.AitherClient;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.runtime.AitherRuntime;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.InvalidPathException;
import java.nio.file.Path;
import java.util.List;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Supplier;
import java.util.logging.Level;
import java.util.logging.Logger;
import javax.net.ssl.SSLParameters;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.boot.autoconfigure.condition.ConditionalOnClass;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.ssl.NoSuchSslBundleException;
import org.springframework.boot.ssl.SslBundle;
import org.springframework.boot.ssl.SslBundles;
import org.springframework.boot.ssl.SslOptions;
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
        AitherRuntimeAccess runtimeAccess,
        ObjectProvider<AitherRuntimeBuilderCustomizer> runtimeCustomizers,
        ObjectProvider<AitherClientCustomizer> clientCustomizers,
        ObjectProvider<SslBundles> sslBundles
    ) {
        properties.validate();
        AitherRuntime runtime = properties.getTransport() == AitherProperties.Transport.SERVICE
            ? null
            : runtimes.getIfAvailable();
        List<AitherRuntimeBuilderCustomizer> orderedRuntimeCustomizers =
            runtimeCustomizers.orderedStream().toList();
        AtomicReference<AitherRuntime> candidate = new AtomicReference<>();
        AitherClient client = createClient(properties, runtime, () -> {
            AitherRuntime created = AitherRuntimeFactory.build(
                properties,
                orderedRuntimeCustomizers
            );
            candidate.set(created);
            return created;
        }, clientCustomizers.orderedStream().toList(), sslBundles.getIfAvailable());
        if (client.transport() == AitherClient.Transport.EMBEDDED) {
            AitherRuntime selected = runtime != null ? runtime : candidate.get();
            if (selected == null) {
                throw new AitherException(
                    AitherErrorCode.INVALID_CONFIGURATION, 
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
        return createClient(
            properties,
            runtime,
            runtimeFactory,
            List.of(),
            null
        );
    }

    static AitherClient createClient(
        AitherProperties properties,
        AitherRuntime runtime,
        Supplier<AitherRuntime> runtimeFactory,
        List<AitherClientCustomizer> customizers,
        SslBundles sslBundles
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
        if (properties.getTransport() != AitherProperties.Transport.EMBEDDED) {
            configureSslBundle(service, sslBundles, builder);
        }
        for (AitherClientCustomizer customizer : customizers) {
            customizer.customize(builder);
        }

        try {
            switch (properties.getTransport()) {
                case SERVICE:
                    return builder.mode(AitherClient.Mode.SERVICE_ONLY).build();
                case EMBEDDED:
                    if (runtime == null) {
                        throw new AitherException(
                            AitherErrorCode.INVALID_CONFIGURATION, 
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
                    throw new AitherException(
                        AitherErrorCode.INVALID_CONFIGURATION, 
                        "Unsupported Aither transport: " + properties.getTransport()
                    );
            }
        } catch (IllegalArgumentException error) {
            if ("Bearer tokens may only be sent over HTTPS or loopback HTTP"
                .equals(error.getMessage())) {
                throw AitherConfigurationException.insecureBearerTransport(error);
            }
            throw error;
        }
    }

    private static void configureSslBundle(
        AitherProperties.Service service,
        SslBundles sslBundles,
        AitherClient.Builder builder
    ) {
        AitherProperties.Ssl ssl = service.getSsl();
        if (ssl.getBundle() == null || ssl.getBundle().isBlank()) {
            return;
        }
        if (sslBundles == null) {
            throw AitherConfigurationException.sslBundleUnavailable(null);
        }
        SslBundle bundle;
        try {
            bundle = sslBundles.getBundle(ssl.getBundle());
        } catch (NoSuchSslBundleException error) {
            throw AitherConfigurationException.sslBundleUnavailable(error);
        }
        builder.sslContext(bundle.createSslContext());
        SslOptions options = bundle.getOptions();
        SSLParameters parameters = new SSLParameters();
        String[] protocols = options.getEnabledProtocols();
        if (protocols != null && protocols.length > 0) {
            parameters.setProtocols(protocols);
        }
        String[] ciphers = options.getCiphers();
        if (ciphers != null && ciphers.length > 0) {
            parameters.setCipherSuites(ciphers);
        }
        builder.sslParameters(parameters);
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
            return service.getBearerToken().strip();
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
                throw new AitherException(
                    AitherErrorCode.INVALID_CONFIGURATION, "aither.service.bearer-token-file is empty");
            }
            return token;
        } catch (IOException | InvalidPathException error) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "Could not read aither.service.bearer-token-file",
                error
            );
        }
    }
}
