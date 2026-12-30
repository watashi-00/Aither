package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.error.AitherException;
import io.aither.sdk.runtime.AitherRuntime;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.config.BeanDefinition;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.boot.autoconfigure.condition.ConditionalOnClass;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Role;
import org.springframework.validation.Errors;
import org.springframework.validation.Validator;

/** Auto-configures the embedded Aither Runtime when explicitly requested. */
@AutoConfiguration
@ConditionalOnClass(AitherRuntime.class)
@EnableConfigurationProperties(AitherProperties.class)
public class AitherAutoConfiguration {
    /** Creates the auto-configuration. */
    public AitherAutoConfiguration() {}

    @Bean(name = EnableConfigurationProperties.VALIDATOR_BEAN_NAME)
    @ConditionalOnMissingBean(name = EnableConfigurationProperties.VALIDATOR_BEAN_NAME)
    @Role(BeanDefinition.ROLE_INFRASTRUCTURE)
    static Validator aitherPropertiesValidator() {
        return new Validator() {
            @Override
            public boolean supports(Class<?> type) {
                return AitherProperties.class.isAssignableFrom(type);
            }

            @Override
            public void validate(Object target, Errors errors) {
                try {
                    ((AitherProperties) target).validate();
                } catch (AitherConfigurationException invalid) {
                    throw invalid;
                } catch (AitherException invalid) {
                    errors.reject("aither.properties.invalid", invalid.getMessage());
                }
            }
        };
    }

    @Bean(destroyMethod = "close")
    @ConditionalOnProperty(prefix = "aither", name = "transport", havingValue = "embedded")
    @ConditionalOnMissingBean(AitherRuntime.class)
    AitherRuntime aitherRuntime(
        AitherProperties properties,
        ObjectProvider<AitherRuntimeBuilderCustomizer> customizers
    ) {
        properties.validate();
        try {
            return AitherRuntimeFactory.build(
                properties,
                customizers.orderedStream().toList()
            ).start();
        } catch (LinkageError unavailable) {
            throw AitherRuntimeFactory.embeddedUnavailable(unavailable);
        }
    }
}
