# The app may have neither of the two: the SDK looks before it uses them.
-dontwarn androidx.compose.ui.**
-dontwarn androidx.recyclerview.widget.**
-dontwarn kotlin.Function
-dontwarn kotlin.jvm.functions.**
# The selected one of these is a tab, and not an answer of the user's (Kinds.isTab).
-keepnames class com.google.android.material.tabs.TabLayout
-keepnames class com.google.android.material.navigation.NavigationBarView
