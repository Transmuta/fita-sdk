cmake_minimum_required(VERSION 3.22.1)
project(checkout C)

# the way a customer's app would build it: optimized, with the symbols in the .so that the strip removes before
# the APK. On the emulator (x86), the NDK only keeps the frame pointer, which the stack follows, with the
# option; on ARM, always
add_library(checkout SHARED checkout.c)
target_compile_options(checkout PRIVATE -O2 -g -fno-omit-frame-pointer -Wall -Wno-infinite-recursion)
target_link_options(checkout PRIVATE -Wl,-z,max-page-size=16384)
