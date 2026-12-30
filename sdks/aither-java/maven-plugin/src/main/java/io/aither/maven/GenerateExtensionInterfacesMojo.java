package io.aither.maven;

import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.ExtensionCodegen;
import io.aither.sdk.runtime.ExtensionDeclarationDocument;
import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.apache.maven.plugin.AbstractMojo;
import org.apache.maven.plugin.MojoExecutionException;
import org.apache.maven.project.MavenProject;

/**
 * Generates typed Java interfaces for Aither extensions in the
 * {@code generate-sources} phase.
 *
 * <p>For each configured extension the goal reads the normalized
 * declaration document through
 * {@link AitherRuntime#readExtensionDeclaration(String)}, which
 * evaluates the manifest and declaration without loading or
 * executing the extension, and writes the generated interface under
 * {@code target/generated-sources/aither-extensions}. The directory
 * is added as a compile source root, so the interface compiles with
 * the rest of the build and no manual generation program is needed.
 *
 * <p>Configuration example:
 *
 * <pre>{@code
 * <plugin>
 *   <groupId>io.github.watashi-00</groupId>
 *   <artifactId>aither-maven-plugin</artifactId>
 *   <version>0.9.0</version>
 *   <executions>
 *     <execution>
 *       <goals>
 *         <goal>generate-extension-interfaces</goal>
 *       </goals>
 *     </execution>
 *   </executions>
 *   <configuration>
 *     <extensions>
 *       <extension>
 *         <manifest>extensions/metrics/manifest.lua</manifest>
 *         <!-- optional; defaults to ${project.groupId}.extensions -->
 *         <packageName>com.example.extensions</packageName>
 *         <!-- optional; defaults to the extension name in
 *              PascalCase plus "Extension" -->
 *         <interfaceName>MetricsExtension</interfaceName>
 *       </extension>
 *     </extensions>
 *   </configuration>
 * </plugin>
 * }</pre>
 *
 * <p>Gradle is not covered by this goal. A Gradle build can generate
 * the same source from the declaration document with
 * {@code ExtensionCodegen.javaSource} in a build task; the document
 * contract is shared, only the build integration differs.
 */
public class GenerateExtensionInterfacesMojo extends AbstractMojo {

    /** One extension to generate a typed interface for. */
    public static class ExtensionConfig {
        private File manifest;
        private String packageName;
        private String interfaceName;

        public File getManifest() {
            return manifest;
        }

        public void setManifest(File manifest) {
            this.manifest = manifest;
        }

        public String getPackageName() {
            return packageName;
        }

        public void setPackageName(String packageName) {
            this.packageName = packageName;
        }

        public String getInterfaceName() {
            return interfaceName;
        }

        public void setInterfaceName(String interfaceName) {
            this.interfaceName = interfaceName;
        }
    }

    private List<ExtensionConfig> extensions;
    private File outputDirectory;
    private MavenProject project;

    public void setExtensions(List<ExtensionConfig> extensions) {
        this.extensions = extensions;
    }

    public void setOutputDirectory(File outputDirectory) {
        this.outputDirectory = outputDirectory;
    }

    public void setProject(MavenProject project) {
        this.project = project;
    }

    @Override
    public void execute() throws MojoExecutionException {
        if (extensions == null || extensions.isEmpty()) {
            throw new MojoExecutionException(
                "aither-maven-plugin requires at least one configured"
                    + " extension with a manifest path");
        }
        for (ExtensionConfig extension : extensions) {
            if (extension.getManifest() == null) {
                throw new MojoExecutionException(
                    "Each configured extension requires a manifest path");
            }
        }
        Path output = outputDirectory.toPath();
        Map<Path, String> generatedFiles = new LinkedHashMap<>();
        try (AitherRuntime runtime = AitherRuntime.builder().build()) {
            for (ExtensionConfig extension : extensions) {
                generate(runtime, extension, output, generatedFiles);
            }
        } catch (IOException e) {
            throw new MojoExecutionException(
                "Could not write generated extension interfaces", e);
        }
        project.addCompileSourceRoot(output.toString());
    }

    private void generate(
        AitherRuntime runtime,
        ExtensionConfig extension,
        Path output,
        Map<Path, String> generatedFiles
    ) throws IOException, MojoExecutionException {
        ExtensionDeclarationDocument document =
            runtime.readExtensionDeclaration(
                extension.getManifest().getPath());
        if (document.declaration() == null) {
            throw new MojoExecutionException(
                "Extension " + document.name()
                    + " declares no typed functions; there is no"
                    + " interface to generate");
        }
        String packageName = extension.getPackageName() != null
            ? extension.getPackageName()
            : project.getGroupId() + ".extensions";
        String interfaceName = extension.getInterfaceName() != null
            ? extension.getInterfaceName()
            : defaultInterfaceName(document.name());
        String source = ExtensionCodegen.javaSource(
            document.name(), document.version(), document.compatibility(),
            document.declaration(), packageName, interfaceName,
            extension.getManifest().getPath().replace('\\', '/'));
        Path directory = output.resolve(packageName.replace('.', '/'));
        Path file = directory.resolve(interfaceName + ".java");
        claimGeneratedFile(
            generatedFiles, file, document.name(),
            packageName + "." + interfaceName);
        Files.createDirectories(directory);
        Files.writeString(file, source, StandardCharsets.UTF_8);
        getLog().info(
            "Generated " + packageName + "." + interfaceName
                + " from extension " + document.name() + " "
                + document.version());
    }

    /**
     * Two extensions generating the same interface type must fail
     * naming both, instead of the second silently overwriting the
     * first generated source.
     */
    static void claimGeneratedFile(
        Map<Path, String> generatedFiles,
        Path file,
        String extensionName,
        String qualifiedInterface
    ) throws MojoExecutionException {
        String claimedBy = generatedFiles.putIfAbsent(file, extensionName);
        if (claimedBy != null) {
            throw new MojoExecutionException(
                "Generated interface " + qualifiedInterface
                    + " for extension " + extensionName
                    + " collides with the interface already generated"
                    + " for extension " + claimedBy
                    + "; set a distinct interfaceName or packageName"
                    + " for one of them in the plugin configuration");
        }
    }

    /**
     * Default interface name for an extension: its declared name in
     * PascalCase plus {@code Extension}, so {@code metrics} becomes
     * {@code MetricsExtension} and {@code com.acme.greeting} becomes
     * {@code ComAcmeGreetingExtension}. An explicit
     * {@code interfaceName} in the plugin configuration overrides it.
     */
    static String defaultInterfaceName(String extensionName) {
        StringBuilder name = new StringBuilder();
        for (String segment : extensionName.split("[^A-Za-z0-9]+")) {
            if (segment.isEmpty()) {
                continue;
            }
            name.append(Character.toUpperCase(segment.charAt(0)));
            name.append(segment.substring(1));
        }
        if (name.length() == 0
            || Character.isDigit(name.charAt(0))) {
            name.insert(0, "Aither");
        }
        return name.append("Extension").toString();
    }
}
