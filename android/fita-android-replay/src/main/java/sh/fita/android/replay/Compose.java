package sh.fita.android.replay;

import android.graphics.Matrix;
import android.graphics.RectF;
import android.view.View;
import android.view.ViewGroup;
import androidx.compose.ui.geometry.Rect;
import androidx.compose.ui.layout.LayoutCoordinates;
import androidx.compose.ui.layout.LayoutCoordinatesKt;
import androidx.compose.ui.layout.LayoutInfo;
import androidx.compose.ui.layout.ModifierInfo;
import androidx.compose.ui.node.RootForTest;
import androidx.compose.ui.semantics.AccessibilityAction;
import androidx.compose.ui.semantics.Role;
import androidx.compose.ui.semantics.SemanticsActions;
import androidx.compose.ui.semantics.SemanticsConfiguration;
import androidx.compose.ui.semantics.SemanticsConfigurationKt;
import androidx.compose.ui.semantics.SemanticsNode;
import androidx.compose.ui.semantics.SemanticsProperties;
import androidx.compose.ui.semantics.SemanticsPropertyKey;
import androidx.compose.ui.text.AnnotatedString;
import androidx.compose.ui.text.TextLayoutResult;
import java.util.ArrayList;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Set;
import kotlin.jvm.functions.Function1;

/**
 * Compose, which has no views: what each thing is comes from its semantics, the ones a screen reader reads. What has none
 * (a drawing, an image that says nothing) is only a box of the colour most of it has, and so no piece inside can be shown:
 * what is over it may be one of these. The app may not have Compose.
 */
final class Compose {
    private static final boolean PRESENT = isPresent();

    private Compose() {}

    private static boolean isPresent() {
        try {
            return RootForTest.class.getName() != null;
        } catch (Throwable e) {
            return false;
        }
    }

    /** Does {@code v} hold a composition? */
    static boolean isHere(View v) {
        return PRESENT && Tree.isRoot(v);
    }

    static void read(ViewGroup root, Matrix m, Area limit, boolean shows, Scene scene) {
        try {
            new Tree(m, limit, scene).read((RootForTest) root, shows);
        } catch (Throwable e) {
            // a version of Compose without something this one asks for: nothing of it is told
            scene.coverShown();
            scene.add(Block.QUIET, limit, 0);
            scene.close(limit);
        }
    }

    // apart, so that nothing of Compose is looked for in an app without it
    private static final class Tree {
        private static final int MAX_BOXES = 250;
        private static final int MAX_DEPTH = 100;

        private final Matrix matrix;
        private final Area limit;
        private final Scene scene;
        private final RectF corners = new RectF();
        private final Set<LayoutInfo> boxes = Collections.newSetFromMap(new IdentityHashMap<>());

        Tree(Matrix matrix, Area limit, Scene scene) {
            this.matrix = matrix;
            this.limit = limit;
            this.scene = scene;
        }

        static boolean isRoot(View v) {
            return v instanceof RootForTest;
        }

        void read(RootForTest root, boolean shows) {
            node(root.getSemanticsOwner().getUnmergedRootSemanticsNode(), shows, 0);
        }

        private Area area(Rect r) {
            corners.set(r.getLeft(), r.getTop(), r.getRight(), r.getBottom());
            matrix.mapRect(corners);
            return new Area((int) Math.floor(corners.left), (int) Math.floor(corners.top), (int) Math.ceil(corners.right), (int) Math.ceil(corners.bottom)).in(limit);
        }

        private static <T> T get(SemanticsConfiguration config, SemanticsPropertyKey<T> key) {
            return SemanticsConfigurationKt.getOrNull(config, key);
        }

        /** What it is for a keypad, by the texts in it: one of {@link Keypads.Key}. */
        private int node(SemanticsNode node, boolean shows, int depth) {
            if (depth > MAX_DEPTH || scene.isFull()) return Keypads.Key.MORE;
            Area seen = area(node.getBoundsInRoot());
            if (seen.isEmpty() && depth > 0) return Keypads.Key.NONE;
            SemanticsConfiguration config = node.getConfig();
            String tag = get(config, SemanticsProperties.INSTANCE.getTestTag());
            if (Reader.COVER.equals(tag)) {
                scene.add(Block.QUIET, seen, 0);
                scene.close(seen);
                return Keypads.Key.MORE;
            }
            Role role = get(config, SemanticsProperties.INSTANCE.getRole());
            boolean isTab = role != null && role.toString().equals("Tab");
            if (config.contains(SemanticsProperties.INSTANCE.getToggleableState()) || (config.contains(SemanticsProperties.INSTANCE.getSelected()) && !isTab)) {
                // chosen or not is what the user answered, and its colours say it
                scene.pick(seen);
                return Keypads.Key.MORE;
            }
            if (isField(config)) {
                scene.add(Block.QUIET, seen, 0);
                return Keypads.Key.MORE;
            }
            if (!shows) around(node.getLayoutInfo(), 0);
            int label = shows ? label(get(config, SemanticsProperties.INSTANCE.getText())) : block(node, config, isTab, seen);
            List<SemanticsNode> children = node.getChildren();
            for (SemanticsNode child : children) label = both(label, node(child, shows, depth + 1));
            if (config.contains(SemanticsActions.INSTANCE.getOnClick()) && isKeySized(seen)) {
                List<String> said = get(config, SemanticsProperties.INSTANCE.getContentDescription());
                if (label == Keypads.Key.NONE && said != null && !said.isEmpty()) label = Keypads.label(said.get(0));
                scene.keys.add(new Keypads.Key(seen, label));
            } else if (label == Keypads.Key.ONE && children.isEmpty()) {
                scene.keys.add(new Keypads.Key(seen, label));
            }
            return label;
        }

        private static int both(int a, int b) {
            return a == Keypads.Key.NONE ? b : b == Keypads.Key.NONE ? a : Keypads.Key.MORE;
        }

        private boolean isKeySized(Area a) {
            return a.width() * 2 <= scene.screen.width() && a.height() <= scene.pixels(140);
        }

        private static boolean isField(SemanticsConfiguration config) {
            return config.contains(SemanticsActions.INSTANCE.getSetText()) || config.contains(SemanticsProperties.INSTANCE.getEditableText())
                    || config.contains(SemanticsProperties.INSTANCE.getPassword());
        }

        /** The boxes a node is in, from the outside: the cards and the bars, which say nothing of themselves. */
        private void around(LayoutInfo box, int depth) {
            if (box == null || depth > MAX_DEPTH || boxes.size() >= MAX_BOXES || boxes.contains(box)) return;
            around(box.getParentInfo(), depth + 1);
            if (!boxes.add(box) || !box.isPlaced() || box.getWidth() < scene.pixels(24) || box.getHeight() < scene.pixels(16)) return;
            // with a margin, a background and a padding, one layout has several boxes, one inside the other
            Rect last = null;
            for (ModifierInfo each : box.getModifierInfo()) last = background(each.getCoordinates(), last);
            background(box.getCoordinates(), last);
        }

        private Rect background(LayoutCoordinates at, Rect last) {
            if (!at.isAttached()) return last;
            Rect now = LayoutCoordinatesKt.boundsInRoot(at);
            if (!now.equals(last)) scene.add(Block.BACKGROUND, area(now), 0);
            return now;
        }

        private int block(SemanticsNode node, SemanticsConfiguration config, boolean isTab, Area seen) {
            List<AnnotatedString> texts = get(config, SemanticsProperties.INSTANCE.getText());
            if (isTab && Boolean.TRUE.equals(get(config, SemanticsProperties.INSTANCE.getSelected()))) {
                scene.add(Block.MARK, new Area(seen.left, seen.bottom - scene.pixels(4), seen.right, seen.bottom), 0);
            }
            boolean isSmall = seen.width() <= scene.pixels(64) && seen.height() <= scene.pixels(64);
            if (texts != null && !texts.isEmpty()) {
                if (scene.isOverShown(seen)) scene.add(Block.UNKNOWN, seen, 0);
                lines(node, config, seen);
            } else if (config.contains(SemanticsProperties.INSTANCE.getProgressBarRangeInfo())) {
                scene.add(Block.QUIET, seen, 0);
            } else if (config.contains(SemanticsProperties.INSTANCE.getContentDescription()) && node.getChildren().isEmpty()) {
                int side = Math.min(seen.width(), seen.height());
                scene.add(isSmall ? Block.INK : Block.IMAGE, isSmall ? seen.wider(-side / 5) : seen, 0);
            }
            return label(texts);
        }

        private static int label(List<AnnotatedString> texts) {
            if (texts == null || texts.isEmpty()) return Keypads.Key.NONE;
            return texts.size() > 1 ? Keypads.Key.MORE : Keypads.label(texts.get(0));
        }

        private void lines(SemanticsNode node, SemanticsConfiguration config, Area seen) {
            List<TextLayoutResult> results = new ArrayList<>();
            AccessibilityAction<Function1<List<TextLayoutResult>, Boolean>> ask = get(config, SemanticsActions.INSTANCE.getGetTextLayoutResult());
            Function1<List<TextLayoutResult>, Boolean> answer = ask == null ? null : ask.getAction();
            if (answer != null) answer.invoke(results);
            if (results.isEmpty()) {
                // how the lines are is not known: all of them together
                scene.add(Block.INK, seen, 0);
                return;
            }
            TextLayoutResult text = results.get(0);
            // where it is, also when part of it is out of the screen
            LayoutCoordinates at = node.getLayoutInfo().getCoordinates();
            Rect box = LayoutCoordinatesKt.findRootCoordinates(at).localBoundingBoxOf(at, false);
            for (int i = 0; i < Math.min(text.getLineCount(), 40); i++) {
                float from = text.getLineLeft(i);
                float to = text.getLineRight(i);
                if (to <= from) continue;
                Area line = area(new Rect(box.getLeft() + from, box.getTop() + text.getLineTop(i), box.getLeft() + to, box.getTop() + text.getLineBottom(i)));
                scene.add(Block.INK, Lines.block(line.left, line.top, line.right, line.bottom, from > 1 ? 0 : -1, seen), 0);
            }
        }
    }
}
