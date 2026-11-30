#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2022 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.

# Arm Compiler for Linux (armgcc: its GNU compilers and Arm Performance Libraries), the only
# compiler of this builder. The archive is checked against modules/sources.lock before it is
# extracted (see install_arm_compiler).
ARM_COMPILER_VERSION=${2:-24.04}

# ARM Compiler
# https://developer.arm.com/downloads/-/arm-compiler-for-linux
#
# ARM Compiler 24.10
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/24-04/arm-compiler-for-linux_24.04_AmazonLinux-2_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/24-04/arm-compiler-for-linux_24.04_AmazonLinux-2023_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/24-04/arm-compiler-for-linux_24.04_RHEL-7_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/24-04/arm-compiler-for-linux_24.04_RHEL-8_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/24-04/arm-compiler-for-linux_24.04_RHEL-9_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/24-04/arm-compiler-for-linux_24.04_SLES-15_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/24-04/arm-compiler-for-linux_24.04_Ubuntu-20.04_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/24-04/arm-compiler-for-linux_24.04_Ubuntu-22.04_aarch64.tar
#
# ARM Compiler 23.10
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/$(echo ${ARM_COMPILER_VERSION} | tr '.' '-')/arm-compiler-for-linux_${ARM_COMPILER_VERSION}_{OS}-${S_VERSION_ID}_${SARCH}.tar"
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/23-10/arm-compiler-for-linux_23.10_AmazonLinux-2_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/23-10/arm-compiler-for-linux_23.10_AmazonLinux-2023_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/23-10/arm-compiler-for-linux_23.10_RHEL-7_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/23-10/arm-compiler-for-linux_23.10_RHEL-8_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/23-10/arm-compiler-for-linux_23.10_RHEL-9_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/23-10/arm-compiler-for-linux_23.10_SLES-15_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/23-10/arm-compiler-for-linux_23.10_Ubuntu-20.04_aarch64.tar
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-compiler-for-linux/23-10/arm-compiler-for-linux_23.10_Ubuntu-22.04_aarch64.tar

# ARM Compiler 22.02
#https://armkeil.blob.core.windows.net/developer/Files/downloads/hpc/arm-allinea-studio/$(echo ${ARM_COMPILER_VERSION} | tr '.' '-')/arm-compiler-for-linux_${ARM_COMPILER_VERSION}_RHEL-${S_VERSION_ID}_${SARCH}.tar"
#
# ARM Compiler 22.1
#https://developer.arm.com/-/media/Files/downloads/hpc/arm-compiler-for-linux/22-1/arm-compiler-for-linux_22.1_RHEL-7_aarch64.tar
#https://developer.arm.com/-/media/Files/downloads/hpc/arm-compiler-for-linux/22-1/arm-compiler-for-linux_22.1_RHEL-8_aarch64.tar
#https://developer.arm.com/-/media/Files/downloads/hpc/arm-compiler-for-linux/22-1/arm-compiler-for-linux_22.1_Ubuntu-18.04_aarch64.tar
#https://developer.arm.com/-/media/Files/downloads/hpc/arm-compiler-for-linux/22-1/arm-compiler-for-linux_22.1_Ubuntu-20.04_aarch64.tar

if [ "${HPC_PACKAGE_TYPE}" == "rpm" ]
then
    # Amazon Linux 使用真实系统版本，其他 RPM 系统使用 RHEL 的系统版本
    if [ "${S_NAME}" == "Amazon Linux" ]
    then
	S_TYPE="AmazonLinux"
	ARM_COMPILER_SRC=arm-compiler-for-linux_${ARM_COMPILER_VERSION}_${S_TYPE}-${VERSION_ID}_${SARCH}.tar
    else
	S_TYPE="RHEL"
	ARM_COMPILER_SRC=arm-compiler-for-linux_${ARM_COMPILER_VERSION}_${S_TYPE}-${S_VERSION_ID}_${SARCH}.tar
    fi
elif [ "${HPC_PACKAGE_TYPE}" == "deb" ]
then
    ARM_COMPILER_SRC=arm-compiler-for-linux_${ARM_COMPILER_VERSION}_Ubuntu-${S_VERSION_ID}.04_${SARCH}.tar
fi


install_sys_dependency_for_compiler()
{
    # packages for build gcc/binutils ref: https://wiki.osdev.org/Building_GCC
    # packages for build llvm/clang/cmake(openssl)
    # packages for build elfutils ref: https://github.com/iovisor/bcc/issues/3601  sqlite-devel, libcurl-devel libmicrohttpd-devel and libarchive-devel
    # packages for build wrf
    # packages for build wps
    # packages for install Intel OneAPI compiler and toolchains
    case ${S_VERSION_ID} in
	7)
	    hpc_system_update
	    #sudo yum -y install hdf5-devel zlib-devel libcurl-devel cmake3 m4 openmpi-devel libxml2-devel libtirpc-devel bzip2-devel jasper-devel libpng-devel zlib-devel libjpeg-turbo-devel tmux patch git
	    sudo yum -y install \
		gcc gcc-c++ gcc-gfortran make bison flex gmp-devel libmpc-devel mpfr-devel texinfo \
		openssl-devel ninja-build \
		sqlite-devel libarchive-devel libmicrohttpd-devel libcurl-devel \
		bzip2 wget time dmidecode tcsh libtirpc-devel \
	       	mesa-libgbm at-spi gtk3 xdg-utils libnotify libxcb tcl environment-modules \
		libXrender-devel expat-devel libX11-devel freetype-devel fontconfig-devel libXext-devel pixman-devel cairo-devel \
	       	zlib-devel libcurl-devel cmake3 m4 libxml2-devel bzip2-devel jasper-devel libpng-devel libjpeg-turbo-devel tmux patch git   

	    case  "${S_NAME}" in
		"Alibaba Cloud Linux (Aliyun Linux)"|"Oracle Linux Server"|"Red Hat Enterprise Linux Server"|"CentOS Linux")
		    return
		    ;;
		"Amazon Linux")
		    # packages for armclang(libtinfo.so.5) | gcc
		    sudo yum -y install ncurses-compat-libs isl-devel
		    ;;
	    esac
	    ;;
	8)
	    # packages for build gcc/binutils ref: https://wiki.osdev.org/Building_GCC
	    # packages for build llvm/clang
	    # packages for armclang(libtinfo.so.5)
	    # packages for build elfutils ref: https://github.com/iovisor/bcc/issues/3601  sqlite-devel, libcurl-devel libmicrohttpd-devel and libarchive-devel
	    # packages for build wrf
	    # packages for build wps
	    # packages for install Intel OneAPI compiler and toolchains
	    hpc_system_update
	    sudo dnf -y install \
		gcc gcc-c++ gcc-gfortran make bison flex gmp-devel libmpc-devel mpfr-devel texinfo isl-devel \
		ninja-build \
		ncurses-compat-libs \
		sqlite-devel libarchive-devel libmicrohttpd-devel libcurl-devel \
	       	bzip2 wget time dmidecode tcsh libtirpc-devel \
		mesa-libgbm gtk3 xdg-utils libnotify libxcb tcl environment-modules \
		libXrender-devel expat-devel libX11-devel freetype-devel fontconfig-devel libXext-devel pixman-devel cairo-devel \
		zlib-devel cmake m4 libxml2-devel bzip2-devel jasper-devel libpng-devel libjpeg-turbo-devel tmux patch git

	    case  "${S_NAME}" in
		"Alibaba Cloud Linux")
		    return
		    ;;
		"Amazon Linux"|"Oracle Linux Server"|"Red Hat Enterprise Linux Server"|"CentOS Linux")
		    sudo dnf -y install libxcrypt-compat
		    ;;
	    esac
	    ;;
	18|20)
	    sudo apt-get -y update
	    sudo apt-get -y install gcc g++ gfortran make bison flex libgmp3-dev libmpc-dev libmpfr-dev texinfo \
		libssl-dev libncurses5 ninja-build \
		libsqlite3-dev libarchive-dev libmicrohttpd-dev libcurl4-nss-dev \
	       	bzip2 wget time dmidecode tcsh libtirpc-dev \
		libgbm1 libgtk-3-0 xdg-utils libnotify4 libxcb1 tcl environment-modules \
		libxrender-dev libexpat1-dev libx11-dev libfreetype6-dev libfontconfig1-dev libxext-dev libpixman-1-dev libcairo2-dev \
		zlib1g-dev cmake m4 libxml2-dev libbz2-dev libpng-dev libturbojpeg0-dev tmux patch git

	    ;;
	*)
	    exit 1
	    ;;
    esac
}

download_compiler() {
    if [ -f ${ARM_COMPILER_SRC} ]
    then
	return
    fi
    curl --retry 3 -JLO "https://developer.arm.com/-/media/Files/downloads/hpc/arm-compiler-for-linux/$(echo ${ARM_COMPILER_VERSION} | tr '.' '-')/${ARM_COMPILER_SRC}"
}


install_arm_compiler()
{
    # Run the installer as a regular user. As root it registers RPM packages, and RPM keeps one
    # install prefix per host: a second install into another PREFIX (or a reinstall) removes
    # the first one, deleting a compiler that other stacks and nodes use from FSx, and leaves
    # libtool archives that point at Arm's build paths. As a regular user it only unpacks the
    # packages into the prefix and writes the right paths.
    # the invoking user; SUDO_USER only matters when hpc_build.sh itself runs under sudo
    local installer_user
    if [ "$(id -u)" -ne 0 ]
    then
	installer_user=$(id -un)
    else
	installer_user=${SUDO_USER:-root}
    fi
    if [ "${installer_user}" == "root" ]
    then
	echo "ERROR: run hpc_build.sh as a regular user with sudo rights (for example ec2-user), not as root." 1>&2
	echo "       The Arm Compiler for Linux installer registers RPM packages when it runs as root." 1>&2
	exit 1
    fi
    sudo rm -rf "${ARM_COMPILER_SRC%_aarch64.tar}"
    verify_sources "${ARM_COMPILER_SRC}" || exit 1
    tar xf "${ARM_COMPILER_SRC}"
    sudo chown -R ${installer_user} "${ARM_COMPILER_SRC%_aarch64.tar}"
    # The installer writes into ${HPC_PREFIX}/opt as ${installer_user} (who has sudo rights for
    # this build anyway; the directory stays 0755, so other users can read but not write it).
    # Root then adopts the tree only if it holds no setuid/setgid files and nothing owned by
    # another user.
    sudo install -d -m 0755 ${HPC_PREFIX}/opt
    sudo chown ${installer_user} ${HPC_PREFIX}/opt
    cd "${ARM_COMPILER_SRC%_aarch64.tar}"
    sudo -u ${installer_user} bash "${ARM_COMPILER_SRC%_aarch64.tar}.sh" -a -i ${HPC_PREFIX}/opt -f && \
	cd .. && \
	sudo rm -rf "${ARM_COMPILER_SRC%_aarch64.tar}" || exit 1
    local unexpected
    unexpected=$(sudo find ${HPC_PREFIX}/opt -xdev \( -perm /6000 -o \( ! -user ${installer_user} ! -user root \) \) -print 2>/dev/null | head -n 5)
    if [ -n "${unexpected}" ]
    then
	echo "ERROR: ${HPC_PREFIX}/opt has setuid/setgid files or files of other users after the Arm compiler install; not adopting it as root:" 1>&2
	echo "${unexpected}" 1>&2
	exit 1
    fi
    # the rest of the stack is installed by root
    sudo chown -R root:root ${HPC_PREFIX}/opt
    relocate_arm_compiler
    check_arm_compiler_libtool
}

# Every libdir recorded in the compiler's libtool archives must exist, otherwise libtool fails
# much later (for example while linking PnetCDF) with "is not a valid libtool archive".
check_arm_compiler_libtool()
{
    local la dir bad=0
    while read -r la
    do
	dir=$(sed -n "s/^libdir='\(.*\)'$/\1/p" "${la}")
	if [ -n "${dir}" ] && [ ! -d "${dir}" ]
	then
	    echo "ERROR: ${la} points at a missing libdir ${dir}" 1>&2
	    bad=1
	fi
    done < <(find ${HPC_PREFIX}/opt -name '*.la' -path '*gcc-*' 2>/dev/null)
    [ ${bad} -eq 0 ] || exit 1
}

# Run as root, the Arm Compiler for Linux installer keeps its default prefix /opt/arm in the
# modulefiles and libtool archives even with -i. "module load gnu" then puts a directory that
# does not exist on PATH and every build silently falls back to the system gcc. Point those
# text files at the real install directory.
relocate_arm_compiler()
{
    # match the prefix itself, not names such as /opt/arm-linux-compiler in the HTML docs
    local pattern='/opt/arm([^-_a-zA-Z0-9]|$)' stale
    stale=$(sudo grep -rIlE "${pattern}" ${HPC_PREFIX}/opt 2>/dev/null)
    if [ -n "${stale}" ]
    then
	echo "zzz *** $(date) *** Relocating $(echo "${stale}" | wc -l) Arm compiler files from /opt/arm to ${HPC_PREFIX}/opt"
	echo "${stale}" | sed "s#^${HPC_PREFIX}/opt/#    #"
	echo "${stale}" | sudo xargs -d '\n' sed -i -E "s#/opt/arm([^-_a-zA-Z0-9]|\$)#${HPC_PREFIX}/opt\1#g"
    fi
    if sudo grep -rIlE "${pattern}" ${HPC_PREFIX}/opt > /dev/null 2>&1
    then
	echo "ERROR: Arm compiler files under ${HPC_PREFIX}/opt still reference /opt/arm" 1>&2
	exit 1
    fi
}

install_compiler()
{
    if [ "${HPC_COMPILER}" != "armgcc" ]
    then
	echo "ERROR: unsupported compiler ${HPC_COMPILER}; this builder only installs armgcc (Arm Compiler for Linux)" 1>&2
	return 1
    fi
    sudo mkdir -p ${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib
    sudo ln -snf ${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/{lib,lib64}
    install_arm_compiler
}

update_compiler_version()
{
    MODULE_VERSION=${ARM_COMPILER_VERSION}
}
