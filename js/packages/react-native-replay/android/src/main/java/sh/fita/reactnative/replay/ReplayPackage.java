package sh.fita.reactnative.replay;

import androidx.annotation.Nullable;
import com.facebook.react.BaseReactPackage;
import com.facebook.react.bridge.NativeModule;
import com.facebook.react.bridge.ReactApplicationContext;
import com.facebook.react.module.model.ReactModuleInfo;
import com.facebook.react.module.model.ReactModuleInfoProvider;
import java.util.Collections;

/** The package React Native's autolinking finds and puts in the app: a single module, {@link ReplayModule}. */
public final class ReplayPackage extends BaseReactPackage {
    @Override
    public @Nullable NativeModule getModule(String name, ReactApplicationContext context) {
        return ReplayModule.NAME.equals(name) ? new ReplayModule(context) : null;
    }

    @Override
    public ReactModuleInfoProvider getReactModuleInfoProvider() {
        return () -> Collections.singletonMap(
                ReplayModule.NAME,
                new ReactModuleInfo(ReplayModule.NAME, ReplayModule.class.getName(), false, false, false, true));
    }
}
