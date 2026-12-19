package io.aither.sdk.internal.runtime;

import io.aither.sdk.runtime.AitherRuntime;
import java.io.IOException;
import java.io.InputStream;
import java.net.URISyntaxException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.Comparator;
import java.util.List;
import java.util.Locale;
import java.util.jar.JarEntry;
import java.util.jar.JarFile;
import java.util.stream.Stream;

/** Internal resource extraction and JNI loading implementation. */
public final class NativeRuntimeLoader {
    private static final String RUNTIME_RESOURCE_PREFIX = "META-INF/aither/runtime/";
    private static final String NATIVE_RESOURCE_PREFIX = "META-INF/aither/native/";
    public static final String TEMP_DIRECTORY_PREFIX = "aither-java-sdk-";
    public static final String OWNER_MARKER = ".aither-owner";

    private NativeRuntimeLoader() {}

    public static RuntimeFiles load() {
        String platform = currentPlatform();
        try {
            Path artifact = Path.of(
                AitherRuntime.class.getProtectionDomain().getCodeSource().getLocation().toURI()
            );
            Path tempDirectory = Path.of(System.getProperty("java.io.tmpdir"));
            // Native libraries stay loaded for this process, so clean up only dead owners.
            cleanupStaleDirectories(tempDirectory);
            Path root = Files.createTempDirectory(
                tempDirectory,
                TEMP_DIRECTORY_PREFIX
            ).toAbsolutePath();
            long processId = ProcessHandle.current().pid();
            Files.writeString(
                root.resolve(OWNER_MARKER),
                Long.toString(processId),
                StandardCharsets.US_ASCII
            );
            extractPrefix(artifact, RUNTIME_RESOURCE_PREFIX, root, "");
            extractPrefix(
                artifact,
                NATIVE_RESOURCE_PREFIX + platform + "/",
                root.resolve("native").resolve(platform),
                ""
            );

            Path nativeRoot = root.resolve("native").resolve(platform);
            loadWindowsOpenSslLibraries(nativeRoot, platform);
            loadLibrary(nativeRoot.resolve(luaLibraryName(platform)));
            loadLibrary(nativeRoot.resolve(shimLibraryName(platform)));
            loadLibrary(nativeRoot.resolve(javaLibraryName(platform)));

            return new RuntimeFiles(root, platform);
        } catch (IOException | URISyntaxException error) {
            UnsatisfiedLinkError loadError = new UnsatisfiedLinkError(
                "Could not extract the bundled Aither runtime: " + error.getMessage()
            );
            loadError.initCause(error);
            throw loadError;
        }
    }

    public static void cleanupStaleDirectories(Path tempDirectory) {
        if (!Files.isDirectory(tempDirectory)) {
            return;
        }
        try (Stream<Path> paths = Files.list(tempDirectory)) {
            paths
                .filter(path -> path.getFileName().toString().startsWith(TEMP_DIRECTORY_PREFIX))
                .filter(path -> Files.isDirectory(path, LinkOption.NOFOLLOW_LINKS))
                .forEach(path -> {
                    try {
                        Long processId = readOwnerProcessId(path);
                        if (processId == null
                            || ProcessHandle.of(processId)
                                .map(ProcessHandle::isAlive)
                                .orElse(false)) {
                            return;
                        }
                        deleteOwnedDirectory(path, processId);
                    } catch (IOException error) {
                        System.err.println(
                            "Could not remove stale Aither runtime directory "
                                + path + ": " + error.getMessage()
                        );
                    }
                });
        } catch (IOException error) {
            System.err.println(
                "Could not scan for stale Aither runtime directories in "
                    + tempDirectory + ": " + error.getMessage()
            );
        }
    }

    private static Long readOwnerProcessId(Path root) throws IOException {
        Path marker = root.resolve(OWNER_MARKER);
        if (!Files.isRegularFile(marker, LinkOption.NOFOLLOW_LINKS)) {
            return null;
        }
        try {
            long processId = Long.parseLong(
                Files.readString(marker, StandardCharsets.US_ASCII).trim()
            );
            return processId > 0 ? processId : null;
        } catch (NumberFormatException error) {
            System.err.println(
                "Skipping Aither runtime directory with an invalid owner marker: " + root
            );
            return null;
        }
    }

    private static void deleteOwnedDirectory(Path root, long processId) throws IOException {
        if (!root.getFileName().toString().startsWith(TEMP_DIRECTORY_PREFIX)
            || !Files.isDirectory(root, LinkOption.NOFOLLOW_LINKS)
            || !Long.valueOf(processId).equals(readOwnerProcessId(root))) {
            throw new IOException("Aither runtime directory ownership could not be verified");
        }
        List<Path> paths;
        try (Stream<Path> walk = Files.walk(root)) {
            paths = walk.sorted(Comparator.reverseOrder()).toList();
        }
        for (Path path : paths) {
            Files.deleteIfExists(path);
        }
    }

    private static String currentPlatform() {
        String operatingSystem = System.getProperty("os.name").toLowerCase(Locale.ROOT);
        String architecture = System.getProperty("os.arch").toLowerCase(Locale.ROOT);
        if (operatingSystem.contains("win")
            && (architecture.equals("amd64") || architecture.equals("x86_64"))) {
            return "windows-x86_64";
        }
        if (operatingSystem.contains("linux")
            && (architecture.equals("amd64") || architecture.equals("x86_64"))) {
            return "linux-x86_64";
        }
        if (operatingSystem.contains("linux")
            && (architecture.equals("aarch64") || architecture.equals("arm64"))) {
            return "linux-aarch64";
        }
        if (operatingSystem.contains("mac")
            && (architecture.equals("aarch64") || architecture.equals("arm64"))) {
            return "macos-aarch64";
        }
        throw new UnsatisfiedLinkError(
            "This Aither Java artifact supports Windows x86_64, Linux "
                + "x86_64/aarch64 with glibc 2.17 or newer, and macOS arm64"
        );
    }

    private static String luaLibraryName(String platform) {
        return switch (platform) {
            case "windows-x86_64" -> "lua55.dll";
            case "macos-aarch64" -> "liblua5.5.dylib";
            default -> "liblua5.5.so.0";
        };
    }

    private static String shimLibraryName(String platform) {
        return switch (platform) {
            case "windows-x86_64" -> "aither_shim.dll";
            case "macos-aarch64" -> "libaither_shim.dylib";
            default -> "libaither_shim.so";
        };
    }

    private static String javaLibraryName(String platform) {
        return switch (platform) {
            case "windows-x86_64" -> "aither_java.dll";
            case "macos-aarch64" -> "libaither_java.dylib";
            default -> "libaither_java.so";
        };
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

    private static void loadWindowsOpenSslLibraries(Path nativeRoot, String platform)
        throws IOException {
        if (!platform.equals("windows-x86_64")) {
            return;
        }
        try (Stream<Path> paths = Files.list(nativeRoot)) {
            List<Path> libraries = paths
                .filter(Files::isRegularFile)
                .filter(path -> {
                    String name = path.getFileName().toString().toLowerCase(Locale.ROOT);
                    return name.endsWith(".dll")
                        && (name.startsWith("libcrypto") || name.startsWith("libssl"));
                })
                .sorted(Comparator.comparingInt(path ->
                    path.getFileName().toString().toLowerCase(Locale.ROOT)
                        .startsWith("libcrypto") ? 0 : 1
                ))
                .toList();
            for (Path library : libraries) {
                System.load(library.toAbsolutePath().toString());
            }
        }
    }

    /** Internal paths derived from the extracted runtime bundle. */
    public record RuntimeFiles(Path root, String platform) {
        public String bootstrapPath() {
            return runtimePath("aither/host/bootstrap.lua");
        }

        public String luaPath() {
            String source = runtimePath("");
            return source + "/?.lua;" + source + "/?/init.lua";
        }

        public String luaCPath() {
            String extension = platform.equals("windows-x86_64") ? ".dll" : ".so";
            return runtimePath("native/" + platform + "/lua") + "/?" + extension;
        }

        private String runtimePath(String path) {
            return root.resolve(path).toString().replace('\\', '/');
        }
    }
}
