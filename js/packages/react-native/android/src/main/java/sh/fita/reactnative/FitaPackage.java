package sh.fita.reactnative;

import androidx.annotation.Nullable;
import com.facebook.react.BaseReactPackage;
import com.facebook.react.bridge.NativeModule;
import com.facebook.react.bridge.ReactApplicationContext;
import com.facebook.react.module.model.ReactModuleInfo;
import com.facebook.react.module.model.ReactModuleInfoProvider;
import java.util.Collections;

/** The package React Native's autolinking finds and puts in the app: a single module, {@link FitaModule}. */
public final class FitaPackage extends BaseReactPackage {
    @Override
    public @Nullable NativeModule getModule(String name, ReactApplicationContext context) {
        return FitaModule.NAME.equals(name) ? new FitaModule(context) : null;
    }

    @Override
    public ReactModuleInfoProvider getReactModuleInfoProvider() {
        return () -> Collections.singletonMap(
                FitaModule.NAME,
                new ReactModuleInfo(FitaModule.NAME, FitaModule.class.getName(), false, false, false, true));
    }
}
