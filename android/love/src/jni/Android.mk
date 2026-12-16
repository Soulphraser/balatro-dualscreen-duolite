LOVE_JNI_DIR := $(call my-dir)

ifeq ($(OS),Windows_NT)
    SHELL_EXECUTOR := powershell -executionpolicy unrestricted
    SCRIPT_EXTENSION := ps1
    # Windows caps a command line at 8 KiB (NDK build-binary.mk:471) and
    # liblove's link line is far longer. Application.mk asks for short
    # commands (response files) for exactly this reason, but the Android
    # Gradle Plugin passes LOCAL_SHORT_COMMANDS=false on the command line,
    # which beats any plain makefile assignment -- only `override` wins.
    #
    # But ONLY for AGP's build pass, never its configure pass. Configure is a
    # dry run (make -B -n, no goals) whose printed commands AGP parses, and
    # its parser rejects @response-file arguments outright
    # ("> @...archiver.list"). Two independent signals that this is the
    # real build: AGP names the targets to build (configure names none), and
    # MAKEFLAGS' single-letter flags carry no 'n'. Both must agree, so a
    # wrong guess falls back to the plain long commands, never to a broken
    # configure.
    DS_SINGLE_FLAGS := $(filter-out --% -j% j% -O% O% -l% l% -I% I% -C% C% -f% f% -o% o% -W% W%,\
        $(foreach w,$(MAKEFLAGS),$(if $(findstring =,$(w)),,$(w))))
    ifneq ($(strip $(MAKECMDGOALS)),)
        ifeq (,$(findstring n,$(DS_SINGLE_FLAGS)))
            override LOCAL_SHORT_COMMANDS := true
        endif
    endif
    # Short commands write their response files with $(file ...) into the
    # object directories while the recipe is expanded, before any recipe
    # runs. host-mkdir (NDK definitions-host.mk) is the command every
    # directory rule expands; doing the mkdir in a $(shell) at expansion
    # time guarantees the directory exists by then. The returned command is
    # a no-op. Same quoting as the NDK's own definition.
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
