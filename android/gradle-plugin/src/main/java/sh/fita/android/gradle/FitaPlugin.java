package sh.fita.android.gradle;

import com.android.build.api.artifact.SingleArtifact;
import com.android.build.api.variant.ApplicationAndroidComponentsExtension;
import com.android.build.api.variant.ApplicationVariant;
import com.android.build.api.variant.SourceDirectories;
import com.android.build.api.variant.VariantOutput;
import java.util.Set;
import org.gradle.api.Action;
import org.gradle.api.Plugin;
import org.gradle.api.Project;
import org.gradle.api.provider.Provider;
import org.gradle.api.provider.ProviderFactory;
import org.gradle.api.tasks.TaskProvider;

/**
 * The {@code sh.fita.android} plugin, next to {@code com.android.application}. For each variant with R8
 * ({@code minifyEnabled}), an id in the app's assets and the upload of {@code mapping.txt}; and, for each
 * variant that leaves the developer's computer (the one that is not {@code debuggable}), the upload of the
 * {@code .so} files. The upload goes along with the variant's {@code assemble} and {@code bundle}, and also
 * runs on its own: {@code ./gradlew uploadFitaSymbolsRelease}.
 */
public final class FitaPlugin implements Plugin<Project> {
    /** For Gradle to create it. */
    public FitaPlugin() {}

    @Override
    public void apply(Project project) {
        FitaExtension fita = project.getExtensions().create("fita", FitaExtension.class);
        fita.getUpload().convention(true);
        fita.getUploadNativeSymbols().convention(true);
        fita.getFailOnError().convention(false);
        fita.getHost().convention(project.getProviders().environmentVariable("FITA_HOST"));
        // in a library there is no app to build: the app module is the one that applies it
        project.getPluginManager().withPlugin("com.android.application", applied -> {
            ApplicationAndroidComponentsExtension android =
                    project.getExtensions().getByType(ApplicationAndroidComponentsExtension.class);
            Action<ApplicationVariant> each = variant -> configure(project, fita, variant);
            android.onVariants(android.selector().all(), each);
        });
        project.afterEvaluate(p -> {
            if (!p.getPluginManager().hasPlugin("com.android.application")) {
                p.getLogger().warn("fita: the sh.fita.android plugin belongs in the app module (com.android.application), and does nothing here.");
            }
        });
    }

    private static void configure(Project project, FitaExtension fita, ApplicationVariant variant) {
        boolean minified = variant.isMinifyEnabled();
        if (!minified && variant.getDebuggable()) return;
        String name = variant.getName();
        String suffix = Character.toUpperCase(name.charAt(0)) + name.substring(1);
        VariantOutput output = variant.getOutputs().get(0);
        Provider<String> id = fita.getSymbolsId().orElse(variant.getApplicationId().zip(
                output.getVersionName().orElse("").zip(output.getVersionCode().orElse(0), Version::new),
                (app, version) -> SymbolsIdTask.derive(app, name, version.name, version.code)));

        if (minified) {
            TaskProvider<SymbolsIdTask> write = project.getTasks().register("fitaSymbolsId" + suffix, SymbolsIdTask.class, task -> {
                task.setDescription("Puts in the app the id of the " + name + " variant's mapping.txt.");
                task.getSymbolsId().set(id);
            });
            SourceDirectories.Layered assets = variant.getSources().getAssets();
            if (assets != null) assets.addGeneratedSourceDirectory(write, SymbolsIdTask::getOutputDir);
        }

        ProviderFactory providers = project.getProviders();
        TaskProvider<UploadSymbolsTask> upload = project.getTasks().register("uploadFitaSymbols" + suffix, UploadSymbolsTask.class, task -> {
            task.setGroup("fita");
            task.setDescription("Sends to Fita the mapping.txt and the native symbols of the " + name + " variant.");
            if (minified) {
                task.getMapping().from(variant.getArtifacts().get(SingleArtifact.OBFUSCATION_MAPPING_FILE.INSTANCE));
                task.getSymbolsId().set(id.map(SymbolsIdTask::checked));
            }
            if (fita.getUploadNativeSymbols().get()) {
                task.getNativeLibs().from(variant.getArtifacts().get(SingleArtifact.MERGED_NATIVE_LIBS.INSTANCE));
            }
            task.getRelease().set(fita.getRelease().orElse(output.getVersionName()));
            task.getHost().set(fita.getHost());
            task.getFailOnError().set(fita.getFailOnError());
            task.getOffline().set(project.getGradle().getStartParameter().isOffline());
            task.getKey().set(providers.environmentVariable("FITA_KEY").orElse(providers.gradleProperty("fitaKey")));
        });
        Set<String> builds = Set.of("assemble" + suffix, "bundle" + suffix);
        project.getTasks().configureEach(task -> {
            if (builds.contains(task.getName()) && fita.getUpload().get()) task.dependsOn(upload);
        });
    }

    private record Version(String name, int code) {}
}
