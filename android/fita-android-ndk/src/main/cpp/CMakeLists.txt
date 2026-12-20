cmake_minimum_required(VERSION 3.22.1)
project(fita_ndk C)

add_library(fita-ndk SHARED crash.c record.c)
target_compile_options(fita-ndk PRIVATE -std=c11 -Os -Wall -Wextra -Werror -fvisibility=hidden -ffunction-sections -fdata-sections)
# the 16 KB pages Google Play asks for, and only the JNI functions visible
target_link_options(fita-ndk PRIVATE -Wl,-z,max-page-size=16384 -Wl,--gc-sections -Wl,--exclude-libs,ALL)
