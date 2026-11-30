#!/bin/bash
# Copyright (C) 2022 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.
# SPDX-License-Identifier: MIT

if [ "${HPC_ENV_SET}" == "yes" ]
then
    echo $"AWS HPC Builder environment has been set, deactivate it with \"hpc_deactivate\" first."
    return
fi

hpc_deactivate () {
    # reset old environment variables
    if [ -n "${_OLD_PATH:-}" ]
    then
        export PATH="${_OLD_PATH:-}"
	export MANPATH="${_OLD_MANPATH:-}"
	export LD_LIBRARY_PATH="${_OLD_LD_LIBRARY_PATH:-}"
	export LIBRARY_PATH="${_OLD_LIBRARY_PATH:-}"
	export PKG_CONFIG_PATH="${_OLD_PKG_CONFIG_PATH:-}"
	export MODULEPATH="${_OLD_MODULEPATH:-}"
	export LOADEDMODULES="${_OLD_LOADEDMODULES:-}"
	unset _OLD_PATH
	unset _OLD_MANPATH
	unset _OLD_LD_LIBRARY_PATH
	unset _OLD_LIBRARY_PATH
	unset _OLD_PKG_CONFIG_PATH
	unset _OLD_MODULEPATH
	unset _OLD_LOADEDMODULES

	unset PREFIX
	unset SARCH
	unset HPC_PREFIX
	unset HPC_TARGET
	unset HPC_COMPILER
	unset HPC_MPI
	unset HPC_CFLAGS
	unset HPC_FFT_LIB
	unset HPC_INCS
	unset HPC_INC_DIR
	unset HPC_LLIBS
	unset PROG_MODEL

	unset -f install_ld_conf
	unset -f fix_lib_missing
	unset -f set_compiler_env
	unset -f unset_compiler_env
	unset -f validate_compiler
	unset -f print_msg
	unset -f print_mark

	unset HPC_ENV_SET
    fi

    # This should detect bash and zsh, which have a hash command that must
    # be called to get it to forget past commands.  Without forgetting
    # past commands the $PATH changes we made may not be respected
    if [ -n "${BASH:-}" -o -n "${ZSH_VERSION:-}" ]
    then
        hash -r 2> /dev/null
    fi

    if [ -n "${_OLD_PS1:-}" ]
    then
        export PS1="${_OLD_PS1:-}"
        unset _OLD_PS1
    fi

    if [ ! "${1:-}" == "nondestructive" ]
    then
    # Self destruct!
        unset -f hpc_deactivate
    fi
}

# unset irrelevant variables
hpc_deactivate nondestructive

export _OLD_PATH="${PATH}"
export _OLD_MANPATH="${_OLD_MANPATH}"
export _OLD_LD_LIBRARY_PATH="${LD_LIBRARY_PATH}"
export _OLD_LIBRARY_PATH="${LIBRARY_PATH}"
export _OLD_PKG_CONFIG_PATH="${PKG_CONFIG_PATH}"

if [ -z "${HPC_ENV_DISABLE_PROMPT:-}" ]
then
    export _OLD_PS1="${PS1}"
    PS1="\[\e[1m\e[93m\](AWS HPC Builder)\[\e[0m\] ${PS1:-}"
    export PS1
    HPC_ENV_PROMPT="(AWS HPC Builder) "
    export HPC_ENV_PROMPT
fi

# This should detect bash and zsh, which have a hash command that must
# be called to get it to forget past commands.  Without forgetting
# past commands the $PATH changes we made may not be respected
if [ -n "${BASH:-}" -o -n "${ZSH_VERSION:-}" ]
then
    hash -r 2> /dev/null
fi

# Write /etc/ld.so.conf.d/<name>.conf as root directly (no file in /tmp is trusted) and refresh
# the loader cache.
install_ld_conf()
{
    [ -n "$2" ] || return 0
    printf '%s\n' "$2" | sudo tee "/etc/ld.so.conf.d/$1.conf" > /dev/null && \
	sudo chmod 644 "/etc/ld.so.conf.d/$1.conf" && \
	sudo ldconfig > /dev/null 2>&1
}

fix_lib_missing()
{
    # ARM 编译器找不到 libgfortran 的问题
    ARM_GCC_VERSION=$(module avail 2>&1 | grep -A1 "${HPC_PREFIX}" | tail -n1 | awk '{print $3}' | sed s"%gnu/%%g")
    if [ "${HPC_PACKAGE_TYPE}" == "rpm" ]
    then
	ld_conf_dir="${HPC_PREFIX}/opt/gcc-${ARM_GCC_VERSION}_Generic-AArch64_RHEL-${S_VERSION_ID}_aarch64-linux/lib64/"; ld_conf_name=libgfortran
    elif [ "${HPC_PACKAGE_TYPE}" == "deb" ]
    then
	ld_conf_dir="${HPC_PREFIX}/opt/gcc-${ARM_GCC_VERSION}_Generic-AArch64_Ubuntu-${S_VERSION_ID}.04_aarch64-linux/lib64/"; ld_conf_name=libgfortran
    fi
    install_ld_conf "${ld_conf_name}" "${ld_conf_dir}"
}

# The stack is aarch64 + Arm Compiler for Linux (armgcc) + Open MPI only.
validate_compiler()
{
    [ "${SARCH}" == "aarch64" ] && [ "${HPC_COMPILER}" == "armgcc" ] && [ "${HPC_MPI}" == "openmpi" ]
}

# the GNU compilers of Arm Compiler for Linux, by full path (Open MPI cannot find them otherwise)
set_compiler_env()
{
    if (! validate_compiler)
    then
	echo "Unknown compiler or unsupported compiler, please check the compiler settings"
	exit 1
    fi

    export FC=$(which gfortran)
    export F77=$(which gfortran)
    export F90=$(which gfortran)
    export CC=$(which gcc)
    export CXX=$(which g++)
    export AR=$(which $(${CC} -dumpmachine)-gcc-ar)
    export NM=$(which $(${CC} -dumpmachine)-gcc-nm)
    export RANLIB=$(which $(${CC} -dumpmachine)-gcc-ranlib)
}

unset_compiler_env()
{
	unset FC
	unset F77
	unset F90
	unset CC
	unset CXX
	unset AR
	unset NM
	unset RANLIB
}

export SARCH=$(arch)
export HPC_COMPILER=armgcc
export PROG_MODEL=lp64

export HPC_PREFIX="${PREFIX}/${SARCH}"

if (! validate_compiler)
then
    echo -e "\e[1m\e[31mOnly aarch64 + armgcc + openmpi is supported (got ${SARCH} ${HPC_COMPILER} ${HPC_MPI}), deactivate AWS HPC Builder environment.\e[0m"
    hpc_deactivate
    return
fi

if [ ! -f ${PREFIX}/${SARCH}/.world ] || (! grep -q "^${HPC_COMPILER}" ${PREFIX}/${SARCH}/.world)
then
    echo -e "\e[1m\e[31mCompiler not found, deactivate AWS HPC Builder environment.\e[0m"
    hpc_deactivate
    return
fi

source /etc/profile.d/modules.sh
export MODULEPATH=${HPC_PREFIX}/opt/modulefiles:${MODULEPATH}
module load gnu/$(ls ${HPC_PREFIX}/opt/modulefiles/gnu)
module load armpl/$(ls ${HPC_PREFIX}/opt/moduledeps/gnu/[0-9.]*/armpl)
export HPC_TARGET=$(gcc -dumpmachine)
export HPC_CFLAGS="-Ofast -mcpu=${HPC_CPU_TARGET:-native}"
export HPC_CXXFLAGS="-Ofast -mcpu=${HPC_CPU_TARGET:-native}"
export HPC_FCFLAGS="-Ofast -mcpu=${HPC_CPU_TARGET:-native}"
export HPC_FFLAGS="-Ofast -mcpu=${HPC_CPU_TARGET:-native}"
export HPC_LDFLAGS="-L${ARMPL_DIR}/lib -larmpl_${PROG_MODEL} -lamath -lm -lastring"
export HPC_LLIBS="-L${ARMPL_DIR}/lib -larmpl_${PROG_MODEL} -lamath -lm -lastring"
export HPC_INC_DIR="${ARMPL_DIR}/include"
export C_INCLUDE_PATH="${HPC_INC_DIR}:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/include"
export CPLUS_INCLUDE_PATH="${HPC_INC_DIR}:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/include"
export HPC_INCS="-I${ARMPL_DIR}/include"
export HPC_FFT_LIB="${ARMPL_DIR}/lib/libarmpl.so"

export LD_LIBRARY_PATH=${LIBRARY_PATH}:${LD_LIBRARY_PATH}
# Keep only absolute entries: an empty entry (from appending to an unset variable) or a relative
# one makes the loader search the current directory, which is often a shared job directory.
export LD_LIBRARY_PATH=$(printf '%s' "${LD_LIBRARY_PATH}" | tr ':' '\n' | grep '^/' | paste -sd: -)
export HPC_ENV_SET="yes"
