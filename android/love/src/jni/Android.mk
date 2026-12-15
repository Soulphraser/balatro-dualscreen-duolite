LOVE_JNI_DIR := $(call my-dir)

ifeq ($(OS),Windows_NT)
    SHELL_EXECUTOR := powershell -executionpolicy unrestricted
    SCRIPT_EXTENSION := ps1
    # Windows caps a command line at 32 KiB and liblove's link line is far
    # longer. Application.mk asks for short commands (response files) for
    # exactly this reason, but the Android Gradle Plugin passes
    # LOCAL_SHORT_COMMANDS=false on the command line, which beats any plain
    # makefile assignment -- only `override` can win against it.
    override LOCAL_SHORT_COMMANDS := true
else
    SHELL_EXECUTOR := sh
    SCRIPT_EXTENSION := sh
endif

IS_NDK_R17 := $(shell ${SHELL_EXECUTOR} ${LOVE_JNI_DIR}/detect_ndkrel.${SCRIPT_EXTENSION} $(NDK_ROOT)/source.properties 17)
IS_ANDROID_21 := $(shell ${SHELL_EXECUTOR} ${LOVE_JNI_DIR}/detect_androidapi.${SCRIPT_EXTENSION} $(TARGET_PLATFORM) 21)
HAS_LOVE := $(shell ${SHELL_EXECUTOR} ${LOVE_JNI_DIR}/detect_love.${SCRIPT_EXTENSION} ${LOVE_JNI_DIR})

ifneq (${HAS_LOVE},yes)
    $(error Missing LOVE. Make sure to initialize the submodule correctly!)
endif

include $(call all-subdir-makefiles)
