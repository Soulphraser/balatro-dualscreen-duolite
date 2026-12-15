LOVE_JNI_DIR := $(call my-dir)

ifeq ($(OS),Windows_NT)
    SHELL_EXECUTOR := powershell -executionpolicy unrestricted
    SCRIPT_EXTENSION := ps1
    # Windows caps a command line at 32 KiB and liblove's link line is far
    # longer. Application.mk asks for short commands (response files) for
    # exactly this reason, but the Android Gradle Plugin passes
    # LOCAL_SHORT_COMMANDS=false on the command line, which beats any plain
    # makefile assignment -- only `override` can win against it.
    #
    # NOT during AGP's configure pass. That pass is a dry run (make -n) used
    # to harvest compile commands; short commands write their list files
    # while the makefile is expanded, into object directories a dry run
    # never creates, so it dies with "open: ...cflags.tmp: No such file".
    # MAKEFLAGS' first word holds the single-letter flags, so 'n' there
    # means -n. The real build has no -n and gets response files.
    ifeq (,$(findstring n,$(firstword -$(MAKEFLAGS))))
        override LOCAL_SHORT_COMMANDS := true
    endif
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
