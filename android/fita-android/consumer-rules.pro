# The SDK uses no reflection and loads no class by name: the app's R8 can shrink and rename everything.

# R8 merges similar exceptions into a single class (the app's with each other, and with the SDK's), and an error
# of one would reach Fita with the type of another. This way they still shrink and change names, but each one
# stays its own.
-keep,allowshrinking,allowobfuscation class * extends java.lang.Throwable
