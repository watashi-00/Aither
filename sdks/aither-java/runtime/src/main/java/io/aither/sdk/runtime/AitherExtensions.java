package io.aither.sdk.runtime;

import java.lang.annotation.ElementType;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import java.lang.annotation.Target;

/**
 * Declares static extensions whose typed interfaces are generated in
 * this project during compilation.
 *
 * <p>Each value names an installed extension directory under
 * {@code extensions/} (for example {@code "metrics"} resolves
 * {@code extensions/metrics/manifest.lua}), a directory containing a
 * {@code manifest.lua}, or a manifest path. The annotation processor
 * shipped in the SDK reads the extension declaration and generates
 * the interface and its records in the annotated element's package
 * during the same {@code javac} invocation, so the generated type can
 * be written in the same code with no separate generation or
 * compilation step:
 *
 * <pre>{@code
 * @AitherExtensions("metrics")
 * public class Main {
 *     MetricsExtension metrics =
 *         runtime.loadExtension(MetricsExtension.class);
 * }
 * }</pre>
 *
 * <p>An IDE without annotation processing enabled for this project
 * may mark the generated type unresolved until a build or a project
 * synchronization runs the processor. The build itself needs no IDE
 * plugin and no build plugin. The generated interface embeds the
 * conventional manifest path, so the annotation is the single
 * declaration and the load site repeats no path.
 */
@Retention(RetentionPolicy.SOURCE)
@Target({ElementType.TYPE, ElementType.PACKAGE})
public @interface AitherExtensions {
    /** Extension names, directories, or manifest paths. */
    String[] value();
}
