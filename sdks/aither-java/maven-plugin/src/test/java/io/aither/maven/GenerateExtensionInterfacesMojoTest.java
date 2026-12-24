package io.aither.maven;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.io.File;
import java.util.List;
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
}
