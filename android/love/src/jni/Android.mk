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
    # Short commands write their response files with $(file ...) into the
    # object directories. AGP's configure pass is a dry run (make -n): make
    # still expands every recipe -- so the $(file) writes happen -- but runs
    # none, so the `md` recipes that would create those directories never
    # execute, and the write fails ("open: ...SDL.o.cflags.tmp: No such
    # file"). host-mkdir (NDK build/core/definitions-host.mk) is the command
    # every directory rule expands; doing the mkdir in a $(shell) at
    # EXPANSION time makes it happen in a dry run too. The returned command
    # is a no-op. Same quoting as the NDK's own definition.
    host-mkdir = $(shell md $(subst /,\,"$1") >NUL 2>NUL || rem)rem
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
