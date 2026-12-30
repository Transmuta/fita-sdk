package sh.fita.android.replay;

import android.view.View;
import androidx.recyclerview.widget.DividerItemDecoration;
import androidx.recyclerview.widget.ItemTouchHelper;
import androidx.recyclerview.widget.RecyclerView;

/** A RecyclerView of the app's, whose decorations may write over the rows. The app may not have it. */
final class Lists {
    private static final boolean PRESENT = isPresent();

    private Lists() {}

    private static boolean isPresent() {
        try {
            return RecyclerView.class.getName() != null;
        } catch (Throwable e) {
            return false;
        }
    }

    /** May something be written over what {@code v} holds? */
    static boolean isDrawnOver(View v) {
        return PRESENT && Decorations.has(v);
    }

    // apart, so that nothing of AndroidX is looked for in an app without it
    private static final class Decorations {
        static boolean has(View v) {
            if (!(v instanceof RecyclerView)) return false;
            RecyclerView list = (RecyclerView) v;
            for (int i = 0; i < list.getItemDecorationCount(); i++) {
                RecyclerView.ItemDecoration each = list.getItemDecorationAt(i);
                if (!(each instanceof DividerItemDecoration) && !(each instanceof ItemTouchHelper)) return true;
            }
            return false;
        }
    }
}
