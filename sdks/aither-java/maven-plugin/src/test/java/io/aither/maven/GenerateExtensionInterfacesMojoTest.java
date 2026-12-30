package io.aither.maven;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.File;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.apache.maven.plugin.MojoExecutionException;
import org.junit.jupiter.api.Test;

class GenerateExtensionInterfacesMojoTest {

    @Test
    void defaultInterfaceNameFollowsTheDeclaredName() {
        assertEquals(
            "MetricsExtension",
            GenerateExtensionInterfacesMojo.defaultInterfaceName("metrics"));
        assertEquals(
            "ComAcmeGreetingExtension",
            GenerateExtensionInterfacesMojo.defaultInterfaceName(
                "com.acme.greeting"));
        assertEquals(
            "SampleSearchExtension",
            GenerateExtensionInterfacesMojo.defaultInterfaceName(
                "sample-search"));
    }

    @Test
    void missingConfigurationFailsNamingTheRequirement() {
        GenerateExtensionInterfacesMojo mojo =
            new GenerateExtensionInterfacesMojo();
        mojo.setOutputDirectory(new File("target/generated"));
        MojoExecutionException error = assertThrows(
            MojoExecutionException.class, mojo::execute);
        assertEquals(
            "aither-maven-plugin requires at least one configured"
                + " extension with a manifest path",
            error.getMessage());

        GenerateExtensionInterfacesMojo.ExtensionConfig extension =
            new GenerateExtensionInterfacesMojo.ExtensionConfig();
        mojo.setExtensions(List.of(extension));
        error = assertThrows(MojoExecutionException.class, mojo::execute);
        assertEquals(
            "Each configured extension requires a manifest path",
            error.getMessage());
    }

    @Test
    void generatedInterfaceCollisionNamesBothExtensions()
        throws Exception {
        Map<Path, String> generated = new LinkedHashMap<>();
        Path file = Path.of("target/generated/com/example/MetricsExtension.java");
        GenerateExtensionInterfacesMojo.claimGeneratedFile(
            generated, file, "dev.aither.metrics",
            "com.example.MetricsExtension");
        MojoExecutionException error = assertThrows(
            MojoExecutionException.class,
            () -> GenerateExtensionInterfacesMojo.claimGeneratedFile(
                generated, file, "com.acme.metrics",
                "com.example.MetricsExtension"));
        assertTrue(error.getMessage().contains(
            "Generated interface com.example.MetricsExtension"
                + " for extension com.acme.metrics collides with"
                + " the interface already generated for extension"
                + " dev.aither.metrics"),
            error.getMessage());
        assertTrue(error.getMessage().contains(
            "distinct interfaceName or packageName"),
            error.getMessage());
    }
}
