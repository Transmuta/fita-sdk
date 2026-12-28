# A Fragment's screen is named after its class, which R8 would rename (the manifest keeps the names of the Activities,
# and nothing keeps those of the Fragments the code creates). One nobody uses is still removed.
-keepnames class * extends androidx.fragment.app.Fragment

# Fragment and Navigation are the app's, and it may have only one of them, or none
-dontwarn androidx.fragment.app.**
-dontwarn androidx.navigation.**
-dontwarn androidx.lifecycle.**
