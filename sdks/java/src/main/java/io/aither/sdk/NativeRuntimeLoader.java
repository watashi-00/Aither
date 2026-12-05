package io.aither.sdk;

import java.io.IOException;
import java.io.InputStream;
import java.net.URISyntaxException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.List;
import java.util.Locale;
import java.util.jar.JarEntry;
import java.util.jar.JarFile;
import java.util.stream.Stream;

final class NativeRuntimeLoader {
    private static final String RUNTIME_RESOURCE_PREFIX = "META-INF/aither/runtime/";
    private static final String NATIVE_RESOURCE_PREFIX = "META-INF/aither/native/";

    private NativeRuntimeLoader() {}

    static RuntimeFiles load() {
        String platform = currentPlatform();
        try {
            Path artifact = Path.of(
                AitherRuntime.class.getProtectionDomain().getCodeSource().getLocation().toURI()
            );
            Path root = Files.createTempDirectory("aither-java-sdk-").toAbsolutePath();
            extractPrefix(artifact, RUNTIME_RESOURCE_PREFIX, root, "");
            extractPrefix(
                artifact,
                NATIVE_RESOURCE_PREFIX + platform + "/",
                root.resolve("native").resolve(platform),
                ""
            );

            Path nativeRoot = root.resolve("native").resolve(platform);
            loadLibrary(nativeRoot.resolve("lua55.dll"));
            loadLibrary(nativeRoot.resolve("aither_shim.dll"));
            loadLibrary(nativeRoot.resolve("aither_java.dll"));

            return new RuntimeFiles(root, platform);
        } catch (IOException | URISyntaxException error) {
            UnsatisfiedLinkError loadError = new UnsatisfiedLinkError(
                "Could not extract the bundled Aither runtime: " + error.getMessage()
            );
            loadError.initCause(error);
            throw loadError;
        }
    }

    private static String currentPlatform() {
        String operatingSystem = System.getProperty("os.name").toLowerCase(Locale.ROOT);
        String architecture = System.getProperty("os.arch").toLowerCase(Locale.ROOT);
        if (operatingSystem.contains("win")
            && (architecture.equals("amd64") || architecture.equals("x86_64"))) {
            return "windows-x86_64";
        }
        throw new UnsatisfiedLinkError(
            "This Aither Java artifact bundles native libraries for Windows x86_64 only"
        );
    }

    private static void extractPrefix(
        Path artifact,
        String resourcePrefix,
        Path outputRoot,
        String outputPrefix
    ) throws IOException {
        Files.createDirectories(outputRoot);
        if (Files.isDirectory(artifact)) {
            extractDirectory(
                artifact.resolve(resourcePrefix),
                outputRoot,
                outputPrefix
            );
            return;
        }

        try (JarFile jar = new JarFile(artifact.toFile())) {
            var entries = jar.entries();
            while (entries.hasMoreElements()) {
                JarEntry entry = entries.nextElement();
                if (entry.isDirectory() || !entry.getName().startsWith(resourcePrefix)) {
                    continue;
                }
                String relativePath = entry.getName().substring(resourcePrefix.length());
                copyEntry(
                    jar.getInputStream(entry),
                    outputRoot,
                    outputPrefix + relativePath
                );
            }
        }
    }

    private static void extractDirectory(
        Path resourceRoot,
        Path outputRoot,
        String outputPrefix
    ) throws IOException {
        if (!Files.isDirectory(resourceRoot)) {
            throw new IOException("Missing bundled resource directory: " + resourceRoot);
        }
        List<Path> files;
        try (Stream<Path> paths = Files.walk(resourceRoot)) {
            files = paths.filter(Files::isRegularFile).toList();
        }
        for (Path file : files) {
            String relativePath = resourceRoot.relativize(file).toString().replace('\\', '/');
            copyEntry(
                Files.newInputStream(file),
                outputRoot,
                outputPrefix + relativePath
            );
        }
    }

    private static void copyEntry(
        InputStream input,
        Path outputRoot,
        String relativePath
    ) throws IOException {
        try (InputStream source = input) {
            Path destination = outputRoot.resolve(relativePath).normalize();
            if (!destination.startsWith(outputRoot)) {
                throw new IOException("Invalid path in bundled runtime: " + relativePath);
            }
            Files.createDirectories(destination.getParent());
            Files.copy(source, destination, StandardCopyOption.REPLACE_EXISTING);
        }
    }

    private static void loadLibrary(Path library) {
        if (!Files.isRegularFile(library)) {
            throw new UnsatisfiedLinkError("Missing bundled native library: " + library);
        }
        System.load(library.toAbsolutePath().toString());
    }

    record RuntimeFiles(Path root, String platform) {
        String bootstrapPath() {
            return runtimePath("src/aither/shim_bootstrap.lua");
        }

        String luaPath() {
            String source = runtimePath("src");
            return source + "/?.lua;" + source + "/?/init.lua";
        }

        String luaCPath() {
            return runtimePath("native/" + platform + "/lua") + "/?.dll";
        }

        private String runtimePath(String path) {
            return root.resolve(path).toString().replace('\\', '/');
        }
    }
}
