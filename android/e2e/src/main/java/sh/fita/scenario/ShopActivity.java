package sh.fita.scenario;

import android.os.Bundle;
import android.view.LayoutInflater;
import android.view.View;
import android.view.ViewGroup;
import android.widget.FrameLayout;
import android.widget.TextView;
import androidx.fragment.app.DialogFragment;
import androidx.fragment.app.Fragment;
import androidx.fragment.app.FragmentActivity;
import androidx.navigation.NavController;
import androidx.navigation.fragment.NavHostFragment;

/** An {@code Activity} that only holds Navigation's Fragments: they are the screens, and it is not one. */
public class ShopActivity extends FragmentActivity {
    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        FrameLayout content = new FrameLayout(this);
        content.setId(R.id.content);
        setContentView(content);
        if (saved == null) {
            getSupportFragmentManager().beginTransaction().add(R.id.content, first()).commit();
        }
    }

    Fragment first() {
        return NavHostFragment.create(R.navigation.shop);
    }

    NavController nav() {
        return ((NavHostFragment) getSupportFragmentManager().findFragmentById(R.id.content)).getNavController();
    }

    /** The same shop without Navigation: the app itself changes the Fragments. */
    public static class SearchActivity extends ShopActivity {
        @Override
        Fragment first() {
            return new SearchFragment();
        }

        void results() {
            getSupportFragmentManager().beginTransaction().replace(R.id.content, new SearchResultFragment()).addToBackStack(null).commit();
        }

        void coupon() {
            new CouponFragment().show(getSupportFragmentManager(), "coupon");
        }
    }

    /** A Fragment with a view. */
    public static class Screen extends Fragment {
        @Override
        public View onCreateView(LayoutInflater inflater, ViewGroup container, Bundle saved) {
            TextView text = new TextView(getContext());
            text.setText(getClass().getName());
            return text;
        }
    }

    /** The start of the graph. */
    public static class OrdersFragment extends Screen {}

    /** An order: its id is in the arguments. */
    public static class OrderFragment extends Screen {}

    /** A destination with only an id. */
    public static class HelpCenterFragment extends Screen {}

    /** Created by the code, and so renamed by R8 without the package's rule. */
    public static class SearchFragment extends Screen {}

    /** One with a Fragment inside, which is only a part of it. */
    public static class SearchResultFragment extends Screen {
        @Override
        public void onCreate(Bundle saved) {
            super.onCreate(saved);
            if (saved == null) getChildFragmentManager().beginTransaction().add(new PartFragment(), "part").commit();
        }
    }

    /** A part of a screen. */
    public static class PartFragment extends Screen {}

    /** Over the screen. */
    public static class CouponFragment extends DialogFragment {
        @Override
        public View onCreateView(LayoutInflater inflater, ViewGroup container, Bundle saved) {
            return new TextView(getContext());
        }
    }
}
