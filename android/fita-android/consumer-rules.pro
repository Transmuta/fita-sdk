# The SDK loads no class by name: the app's R8 can shrink and rename everything. The only thing it looks up by
# name are the codes on an error (getStatusCode, getSqlState): of an app class that R8 renamed, they do not go.

# R8 merges similar exceptions into a single class (the app's with each other, and with the SDK's), and an error
# of one would reach Fita with the type of another. This way they still shrink and change names, but each one
# stays its own.
-keep,allowshrinking,allowobfuscation class * extends java.lang.Throwable
