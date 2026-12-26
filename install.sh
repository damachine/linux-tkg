#!/usr/bin/env bash

# Stop the script at any ecountered error
set -e

###################### Definition of helper variables and functions

_where=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
srcdir="$_where"
_build_profile_dir=""

cd "$_where"

# Command used for superuser privileges (`sudo`, `doas`, `su`)
if [ ! -x "$(command -v sudo)" ]; then
  if [ -x "$(command -v doas)" ]; then
    sudo() { doas "$@"; }
  elif [ -x "$(command -v su)" ]; then
    sudo() {
      local _command
      printf -v _command '%q ' "$@"
      su -s /bin/bash -c "$_command"
    }
  fi
fi

_sudo_make() {
  if [ -n "$_compiler_bin" ]; then
    sudo sh -c 'export PATH="$1:$PATH"; shift; exec make "$@"' sh \
      "$_compiler_bin" "$@"
  else
    sudo make "$@"
  fi
}

msg2() {
 echo -e " \033[1;34m->\033[1;0m \033[1;1m$1\033[1;0m" >&2
}

error() {
 echo -e " \033[1;31m==> ERROR: $1\033[1;0m" >&2
}

warning() {
 echo -e " \033[1;33m==> WARNING: $1\033[1;0m" >&2
}

plain() {
 echo -e "$1" >&2
}

# Discard anything typed while the previous step was running, so that stray
# keypresses during a long build don't get eaten by the next prompt.
_flush_stdin() {
  [ -t 0 ] || return 0
  local _discard
  while read -r -t 0; do
    read -r _discard || break
  done
}

# Set optional CPU and I/O priorities for the current build shell.
_run_schedtool() {
  if command -v schedtool >/dev/null 2>&1; then
    msg2 "Using schedtool"
    schedtool -B -n 1 "$BASHPID" >/dev/null 2>&1 || :
  fi
  if command -v ionice >/dev/null 2>&1; then
    ionice -n 1 -p "$BASHPID" >/dev/null 2>&1 || :
  fi
}

####################################################################

################### Config sourcing

source linux-tkg-config/prepare
_frog_banner
source linux-tkg-config/staging # This will source the staging files for the 'knobs' configs
aggregate_user_config
source "$_where/BIG_UGLY_FROGMINER"

####################################################################

_distro_prompt() {
  echo "Which linux distribution are you running ?"
  echo "if it's not on the list, chose the closest one to it: Fedora/Suse for RPM, Ubuntu/Debian for DEB"
  _prompt_from_array "Arch" "Debian" "Fedora" "Suse" "Ubuntu" "Gentoo" "Generic"
  _distro="${_selected_value}"
}

_arch_makepkg() {
  local _action="$1"

  if (( EUID == 0 )); then
    _die "Arch packages must be built as a regular user. Re-run ./install.sh ${_action} without sudo; makepkg will ask for privileges when needed."
  fi

  msg2 "Using the Arch PKGBUILD through makepkg"

  if [ "${_action}" = "config" ]; then
    msg2 "Preparing Arch package sources"
    makepkg --syncdeps --needed --nobuild
  elif [ "${_action}" = "install" ]; then
    msg2 "Building and installing Arch packages"
    makepkg --syncdeps --needed --install
  fi
}

_install_dependencies() {
  if [ "$_distro" = "Debian" -o "$_distro" = "Ubuntu" ]; then
    msg2 "Installing dependencies"
    sudo apt install bc bison build-essential ccache cpio fakeroot flex git kmod libdw-dev libelf-dev libncurses-dev libssl-dev lz4 qtbase5-dev rsync schedtool wget zstd debhelper llvm clang lld bsdutils -y
  elif [ "$_distro" = "Fedora" ]; then
    msg2 "Installing dependencies"
    sudo dnf install hostname perl bison ccache dwarves elfutils-devel elfutils-libelf-devel fedora-packager fedpkg flex gcc-c++ git libXi-devel lz4 make ncurses-devel openssl openssl-devel perl-devel perl-generators pesign python3-devel qt5-qtbase-devel rpm-build rpmdevtools schedtool zstd bc rsync llvm clang lld util-linux-script -y
  elif [ "$_distro" = "Suse" ]; then
    msg2 "Installing dependencies"
    sudo zypper install -y hostname bc bison ccache dwarves elfutils flex gcc-c++ git libXi-devel libelf-devel libqt5-qtbase-common-devel libqt5-qtbase-devel lz4 make ncurses-devel openssl-devel patch pesign rpm-build rpmdevtools schedtool python3 rsync zstd libdw-devel llvm clang lld util-linux
  fi
}

if [ "$1" != "install" ] && [ "$1" != "config" ] && [ "$1" != "uninstall" ] && [ "$1" != "uninstall-help" ]; then
  msg2 "Argument not recognised, options are:
        - config : interactive script that shallow clones the linux kernel git tree into the folder \$_kernel_work_folder, then applies extra patches and prepares the .config file
                   by copying the one from the currently running linux system and updates it.
        - install : does the config step, proceeds to compile, then prompts to install
                    - 'DEB' distros: it creates .deb packages that will be installed then stored in the DEBS folder.
                    - 'RPM' distros: it creates .rpm packages that will be installed then stored in the RPMS folder.
                    - 'Arch' distro: it delegates to the PKGBUILD through makepkg.
                    - 'Generic' distro: it uses 'make modules_install' and 'make install', uses 'dracut' to create an initramfs, then updates grub's boot entry.
        - uninstall : interactively removes a selected tkg kernel (Generic/Gentoo).
        - uninstall-help : lists the installed kernels in this system, then gives hints on how to uninstall them manually."
  exit 0
fi

if [ "$1" = "install" ] || [ "$1" = "config" ]; then

  if [[ -z "$_distro" || ! "$_distro" =~ ^(Arch|Ubuntu|Debian|Fedora|Suse|Gentoo|Generic)$ ]]; then
    msg2 "Variable \"_distro\" in \"customization.cfg\" has been set to an unknown value. Prompting..."
    _distro_prompt
  fi

  if [ "$_distro" = "Arch" ]; then
    _arch_makepkg "$1"
    exit 0
  fi

  if [ "$_noccache" = "true" ]; then
    export CCACHE_DISABLE=1
  fi

  # Run init script that is also run in PKGBUILD, it will define some env vars that we will use
  _tkg_initscript
  _set_compiler_path

  # Use LLVM libunwind for Kbuild host tools when requested.
  if [[ "${_compiler}" = "llvm" && "${_distro}" =~ ^(Generic|Gentoo)$ && "${_libunwind_replace}" = "true" ]]; then
    export HOSTLDFLAGS="-rtlib=compiler-rt -unwindlib=libunwind"
  fi

  # Install the needed dependencies if the user wants to install the kernel
  # Not needed if the user asks for install.sh config
  if [ "$1" == "install" ]; then
    _install_dependencies
  fi

  _tkg_srcprep

  if [[ "$_distro" =~ ^(Generic|Gentoo)$ ]]; then
    _run_staging_knob _prepare_after_link
  fi

  _build_dir="$_kernel_work_folder_abs/.."

  # Uppercase characters are not allowed in source package name for debian based distros
  if [[ "$_distro" =~ ^(Debian|Ubuntu)$ && "$_cpusched" = "MuQSS" ]]; then
    _cpusched="muqss"
  fi

  msg2 "Configuration done."
fi

if [ "$1" = "install" ]; then

  if [ -e "${_where}/winesync.rules" ]; then
    msg2 "Installing udev rule for winesync"
    sudo cp "${_where}"/winesync.rules /etc/udev/rules.d/winesync.rules
    sudo chmod 644 /etc/udev/rules.d/winesync.rules

    msg2 "Adding winesync to '/etc/modules-load.d' for auto-loading by systemd - Password prompt incoming!"
    sudo sh -c 'echo "winesync" >/etc/modules-load.d/winesync.conf'
  fi

  if [ "$_force_all_threads" = "true" ]; then
    _thread_num=(-j "$(nproc)")
  else
    _thread_num=()
    if [ "$_distro" = "Gentoo" ] && [ -r /etc/portage/make.conf ]; then
      read -r -a _thread_num <<< "$(bash -c 'source "$1" && printf "%s" "$MAKEOPTS"' _ /etc/portage/make.conf)"
    fi

    if (( ${#_thread_num[@]} == 0 )); then
      _thread_num_count=$(( $(nproc) / 4 ))
      if (( _thread_num_count == 0 )); then
        _thread_num_count=1
      fi
      _thread_num=(-j "$_thread_num_count")
    fi
  fi

  _vanilla_tag=""
  _vanilla_mode && _vanilla_tag="vanilla-"
  if [ -z "$_kernel_localversion" ]; then
    if [ "$_preempt_rt" = "1" ]; then
      _kernel_flavor="tkg-${_vanilla_tag}${_cpusched}-rt${_compiler_name}"
    else
      _kernel_flavor="tkg-${_vanilla_tag}${_cpusched}${_compiler_name}"
    fi
  else
    if [[ "$_kernel_localversion" != *tkg* ]]; then
      _localversion_tag="tkg-"
    else
      _localversion_tag=""
    fi
    _kernel_flavor="${_localversion_tag}${_kernel_localversion}"
  fi

  cd "$_kernel_work_folder_abs"

  msg2 "Add patched files to the diff.patch"
  git add .

  export KCPPFLAGS
  export KCFLAGS
  export KRUSTFLAGS
  _kernel_profile_flags=()
  _run_staging_knob _build_make_flags

  if [[ "$_distro" =~ ^(Ubuntu|Debian)$ ]]; then

    msg2 "Building kernel DEB packages"
    (
      _enable_ccache
      _run_schedtool
      set -o pipefail
      time make "${BUILD_FLAGS[@]}" "${_kernel_profile_flags[@]}" "${_thread_num[@]}" bindeb-pkg LOCALVERSION=-${_kernel_flavor} |& tee "$_where/logs/build.log.txt"
    )
    msg2 "Building successfully finished!"

    # Create DEBS folder if it doesn't exist
    cd "$_where"
    mkdir -p DEBS

    # Move deb files to DEBS folder inside the linux-tkg folder
    mv "$_build_dir"/*.deb "$_where"/DEBS/

    # Install only the winesync header in whatever kernel src there is, if there is
    if [ -e "${_where}/winesync.rules" ]; then
      sudo mkdir -p /usr/include/linux/
      # install winesync header
      sudo cp "$_kernel_work_folder_abs"/include/uapi/linux/winesync.h /usr/include/linux/winesync.h
    fi

    if [[ "$_install_after_building" = "prompt" ]]; then
      _flush_stdin
      read -p "Do you want to install the new Kernel ? [N]/y: " _install
    fi

    if [[ "$_install_after_building" =~ ^(Y|y|Yes|yes)$ || "$_install" =~ ^(Y|y|Yes|yes)$ ]]; then
      cd "$_where"
      # Use the same kernel release as bindeb-pkg, including custom local versions.
      _kernelname=$(make -s --no-print-directory -C "$_kernel_work_folder_abs" "${BUILD_FLAGS[@]}" "${_kernel_profile_flags[@]}" kernelrelease LOCALVERSION="-${_kernel_flavor}")
      _headers_deb="linux-headers-${_kernelname}*.deb"
      _image_deb="linux-image-${_kernelname}_*.deb"

      cd DEBS
      sudo dpkg -i $_headers_deb $_image_deb
    fi

  elif [[ "$_distro" =~ ^(Fedora|Suse)$ ]]; then

    # Replace dashes with underscores, it seems that it's being done by binrpm-pkg
    # Se we can actually refer properly to the rpm files.
    _kernel_flavor=${_kernel_flavor//-/_}

    if [[ "$_sub" == rc* ]]; then
      _extra_ver_str="_${_sub}_${_kernel_flavor}"
    else
      _extra_ver_str="_${_kernel_flavor}"
    fi

    _fedora_work_dir="$_kernel_work_folder_abs/rpmbuild"

    msg2 "Building kernel RPM packages"
    export RPMOPTS="--define '_topdir ${_fedora_work_dir}' --define 'install_mod_strip 1'"
    (
      _enable_ccache
      _run_schedtool
      set -o pipefail
      time make "${BUILD_FLAGS[@]}" "${_kernel_profile_flags[@]}" "${_thread_num[@]}" binrpm-pkg LOCALVERSION="${_extra_ver_str}" |& tee "$_where/logs/build.log.txt"
    )
    msg2 "Building successfully finished!"

    # Create RPMS folder if it doesn't exist
    cd "$_where"
    mkdir -p RPMS

    # Move rpm files to RPMS folder inside the linux-tkg folder
    mv ${_fedora_work_dir}/RPMS/x86_64/*tkg* "$_where"/RPMS/

    # Install only the winesync header in whatever kernel src there is, if there is
    if [ -e "${_where}/winesync.rules" ]; then
      sudo mkdir -p /usr/include/linux/
      # install winesync header
      sudo cp "$_kernel_work_folder_abs"/include/uapi/linux/winesync.h /usr/include/linux/winesync.h
    fi

    if [[ "$_install_after_building" = "prompt" ]]; then
      _flush_stdin
      read -p "Do you want to install the new Kernel ? [N]/y: " _install
    fi

    if [[ "$_install_after_building" =~ ^(Y|y|Yes|yes)$ || "$_install" =~ ^(Y|y|Yes|yes)$ ]]; then

      _kernelname=$(make -s --no-print-directory -C "$_kernel_work_folder_abs" "${BUILD_FLAGS[@]}" "${_kernel_profile_flags[@]}" kernelrelease LOCALVERSION="${_extra_ver_str}")
      # RPM replaces dashes in the kernel release with underscores.
      _kernel_rpm_version=${_kernelname//-/_}

      _kernel_rpm="kernel-${_kernel_rpm_version}*.rpm"
      # The headers are actually contained in the kernel-devel RPM and not the headers one...
      _kernel_devel_rpm="kernel-devel-${_kernel_rpm_version}*.rpm"
      _kernel_syms_rpm="kernel-syms-${_kernel_rpm_version}*.rpm"

      cd RPMS
      if [ "$_distro" = "Fedora" ]; then
        sudo dnf install $_kernel_rpm $_kernel_devel_rpm
      elif [ "$_distro" = "Suse" ]; then
        # It seems there is some weird behavior with relocking existing locks, so let's unlock first
        sudo zypper removelock kernel-default-devel kernel-default kernel-devel kernel-syms

        sudo zypper install --oldpackage --allow-unsigned-rpm $_kernel_rpm $_kernel_devel_rpm $_kernel_syms_rpm

        # Let's lock post install
        warning "By default, system kernel updates will overwrite your custom kernel."
        warning "Adding a lock will prevent this but skip system kernel updates."
        msg2 "You can remove the lock if needed with 'sudo zypper removelock kernel-default-devel kernel-default kernel-devel kernel-syms'"
        _flush_stdin
        read -p "Would you like to lock system kernel packages ? [N]/y: " _lock
        if [[ "$_lock" =~ ^(Y|y|Yes|yes)$ ]]; then
          sudo zypper addlock kernel-default-devel kernel-default kernel-devel kernel-syms
        fi
      fi

      if [ "$_distro" = "Suse" ]; then
        msg2 "Creating initramfs"
        sudo dracut --force --hostonly ${_dracut_options} --kver $_kernelname
        msg2 "Updating GRUB"
        sudo grub2-mkconfig -o /boot/grub2/grub.cfg
      fi

      msg2 "Install successful"
    fi

  elif [[ "$_distro" =~ ^(Gentoo|Generic)$ ]]; then

    ./scripts/config --set-str LOCALVERSION "-${_kernel_flavor}"

    msg2 "Building kernel"
    (
      _enable_ccache
      _run_schedtool
      set -o pipefail
      time make "${BUILD_FLAGS[@]}" "${_kernel_profile_flags[@]}" "${_thread_num[@]}" |& tee "$_where/logs/build.log.txt"

      rm -f tools/bpf/bpftool/vmlinux.h
      if [[ "$_generate_vmlinux_bpf_header" = "true" && $_kver -ge 509 && $(scripts/config -s CONFIG_DEBUG_INFO_BTF) = y ]]; then
        msg2 "Generating BPF kernel type header..."
        CFLAGS= make "${BUILD_FLAGS[@]}" -C tools/bpf/bpftool vmlinux.h feature-clang-bpf-co-re=1 |& tee -a "$_where/logs/build.log.txt"
      fi
    )
    msg2 "Build successful"

    _kernelname=$(make -s --no-print-directory "${BUILD_FLAGS[@]}" "${_kernel_profile_flags[@]}" kernelrelease)

    if [ "$_STRIP" = "true" ]; then
      echo "Stripping vmlinux..."
      "$strip_bin" --strip-debug "vmlinux"
    fi

    _headers_folder_name="linux-$_kernelname"

    msg2 "Removing unneeded architectures..."
    for arch in arch/*/; do
      [[ $arch = */x86/ ]] && continue
      echo "Removing $(basename "$arch")"
      rm -r "$arch"
    done

    msg2 "Removing broken symlinks..."
    find -L . -type l -printf 'Removing %P\n' -delete

    msg2 "Removing loose objects..."
    find . -type f -name '*.o' -printf 'Removing %P\n' -delete

    msg2 "Stripping build tools..."
    while read -rd '' file; do
      case "$(file -Sib "$file")" in
        application/x-sharedlib\;*)      # Libraries (.so)
          "$strip_bin" --strip-unneeded "$file" ;;
        application/x-archive\;*)        # Libraries (.a)
          "$strip_bin" --strip-debug "$file" ;;
        application/x-executable\;*)     # Binaries
          "$strip_bin" --strip-all "$file" ;;
        application/x-pie-executable\;*) # Relocatable binaries
          "$strip_bin" --strip-unneeded "$file" ;;
      esac
    done < <(find . -type f -perm -u+x ! -name vmlinux ! -name 'vdso*.so.dbg' -print0)

    echo -e "\n\n"

    msg2 "The installation process will run the following commands:"
    echo "    # copy the patched and compiled sources to /usr/src/$_headers_folder_name"
    echo "    sudo make modules_install"
    echo "    sudo make vdso_install"
    echo "    sudo make install"

    msg2 "Note: Uninstalling requires manual intervention, use './install.sh uninstall-help' for more information."
    _flush_stdin
    read -p "Continue ? [N]/y: " _continue

    if ! [[ "$_continue" =~ ^(Y|y|Yes|yes)$ ]];then
      exit 0
    fi

    msg2 "Copying files over to /usr/src/$_headers_folder_name"
    if [ -d "/usr/src/$_headers_folder_name" ]; then
      msg2 "Removing old folder in /usr/src/$_headers_folder_name"
      sudo rm -rf "/usr/src/$_headers_folder_name"
    fi
    sudo cp -R . "/usr/src/$_headers_folder_name"
    sudo rm -rf "/usr/src/$_headers_folder_name"/.git*
    cd "/usr/src/$_headers_folder_name"

    msg2 "Installing modules"

    _STRIP_MODS=""
    [[ "$_STRIP" == "true" ]] && _STRIP_MODS="INSTALL_MOD_STRIP=1"

    _sudo_make "${BUILD_FLAGS[@]}" modules_install $_STRIP_MODS

    msg2 "Installing unstripped VDSO..."
    _sudo_make "${BUILD_FLAGS[@]}" vdso_install

    # ntsync
    if [ -e "${_where}/ntsync.conf" ]; then
      # workaround for missing header on <6.14 with ntsync
      if [ "$_kver" -lt 614 ]; then
        if [ -e "${_kernel_work_folder_abs}/include/uapi/linux/ntsync.h" ] && [ ! -e "/usr/include/linux/ntsync.h" ]; then
          msg2 "Workaround missing ntsync header"
          sudo install -Dm644 "${_kernel_work_folder_abs}"/include/uapi/linux/ntsync.h /usr/include/linux/ntsync.h
        fi
      fi
      # load ntsync module at boot
      msg2 "Set the ntsync module to be loaded at boot through /etc/modules-load.d"
      sudo install -Dm644 "${_where}/ntsync.conf" /etc/modules-load.d/ntsync-linux-tkg.conf
    fi

    # install udev rule for ntsync if needed (<6.14)
    if [ -e "${_where}/ntsync.rules" ]; then
      msg2 "Installing udev rule for ntsync"
      sudo install -Dm644 "${_where}"/ntsync.rules /etc/udev/rules.d/ntsync.rules
    fi

    sudo cp "$(make "${BUILD_FLAGS[@]}" -s image_name)" "/lib/modules/$_kernelname/vmlinuz"

    if [ -n "${_module_resolved:-}" ]; then
      (
        _enable_ccache
        _module_build
      )
      _module_install
    fi

    msg2 "Removing modules from source folder in /usr/src/${_kernel_src_gentoo}"
    sudo find . -type f -name '*.ko' -delete
    sudo find . -type f -name '*.ko.cmd' -delete

    if [ "$_distro" = "Gentoo" ]; then

      msg2 "Selecting the kernel source code as default source folder"
      sudo ln -sfn "/usr/src/$_headers_folder_name" "/usr/src/linux"

      # Rebuild external modules before make install so installkernel hooks
      # can include them in a generated initramfs or UKI.
      msg2 "Rebuild kernel modules with \"emerge @module-rebuild\" ?"
      _flush_stdin
      read -p "[N]/y: " _continue
      if [[ "$_continue" =~ ^(Y|y|Yes|yes)$ ]];then
        if ! sudo emerge @module-rebuild --keep-going; then
          warning "External kernel module rebuilds did not complete; continuing with kernel installation."
        fi
      fi
    fi

    msg2 "Installing kernel"
    _sudo_make "${BUILD_FLAGS[@]}" install

  fi
fi

if [ "$1" = "uninstall" ]; then
  if [[ -z "$_distro" || ! "$_distro" =~ ^(Generic|Gentoo)$ ]]; then
    _die "Interactive uninstall is supported only for Generic and Gentoo installations. Run: ./install.sh uninstall-help for more information."
  fi

  _boot_path=""
  for _path in "$(bootctl -x 2>/dev/null || true)" /efi /boot /boot/efi; do
    [[ "${_path}" = /* && -d "${_path%/}/EFI/Linux" ]] || continue
    _boot_path="${_path%/}"
    break
  done
  [[ -n "${_boot_path}" ]] || _die "Unable to find the EFI/Linux directory."

  _running_kernel="$(uname -r)"
  _installed_kernels=()
  for _module_dir in /lib/modules/*tkg*; do
    [[ -d "${_module_dir}" ]] || continue
    _kernel="${_module_dir##*/}"

    if [[ "${_kernel}" = "${_running_kernel}" ]]; then
      if [[ "${_distro}" = "Gentoo" ]]; then
        [[ -f "${_boot_path}/EFI/Linux/gentoo-${_kernel}-old.efi" ]] && _installed_kernels+=("${_kernel}-old")
      else
        for _path in "${_boot_path}"/EFI/Linux/*"${_kernel}"-old.efi; do
          if [[ -f "${_path}" ]]; then
            _installed_kernels+=("${_kernel}-old")
            break
          fi
        done
      fi
    else
      _installed_kernels+=("${_kernel}")
    fi
  done

  if (( ! ${#_installed_kernels[@]} )); then
    msg2 "No removable tkg kernels found."
    exit 0
  fi

  mapfile -t _installed_kernels < <(printf '%s\n' "${_installed_kernels[@]}" | sort -V)

  msg2 "Running kernel: ${_running_kernel} (not selectable)"
  msg2 "Select the tkg kernel to uninstall:"
  _prompt_from_array "${_installed_kernels[@]}"
  _kernel="${_selected_value}"

  _uki_paths=()
  if [[ "${_kernel}" = "${_running_kernel}-old" ]]; then
    if [[ "${_distro}" = "Gentoo" ]]; then
      _path="${_boot_path}/EFI/Linux/gentoo-${_running_kernel}-old.efi"
      [[ -f "${_path}" ]] && _uki_paths+=("${_path}")
    else
      for _path in "${_boot_path}"/EFI/Linux/*"${_running_kernel}"-old.efi; do
        [[ -f "${_path}" ]] && _uki_paths+=("${_path}")
      done
    fi
  elif [[ "${_distro}" = "Gentoo" ]]; then
    _path="${_boot_path}/EFI/Linux/gentoo-${_kernel}.efi"
    [[ -f "${_path}" ]] && _uki_paths+=("${_path}")
  else
    for _path in "${_boot_path}"/EFI/Linux/*"${_kernel}"*.efi; do
      [[ -f "${_path}" ]] && _uki_paths+=("${_path}")
    done
  fi

  warning "The following tkg kernel paths will be removed:"
  if [[ "${_kernel}" = "${_running_kernel}-old" ]]; then
    for _path in "${_uki_paths[@]}"; do
      plain "  ${_path}"
    done
  else
    for _path in "${_uki_paths[@]}" /lib/modules/"${_kernel}" /usr/src/*"${_kernel}" \
      /usr/lib/firmware/"${_kernel}"/gpu-unlock /usr/share/licenses/"${_kernel}"/gpu-unlock; do
      [[ -e "${_path}" || -L "${_path}" ]] && plain "  ${_path}"
    done
  fi
  read -rp "Continue? [N]/y: " _continue

  if [[ "${_continue}" =~ ^(Y|y|Yes|yes)$ ]]; then
    if [[ "${_kernel}" = "${_running_kernel}-old" ]]; then
      (( ${#_uki_paths[@]} )) && sudo rm -f -- "${_uki_paths[@]}"
    else
      sudo rm -rf -- \
        "${_uki_paths[@]}" \
        /lib/modules/"${_kernel}" \
        /usr/src/*"${_kernel}" \
        /usr/lib/firmware/"${_kernel}"/gpu-unlock \
        /usr/share/licenses/"${_kernel}"/gpu-unlock
    fi
    msg2 "Kernel ${_kernel} uninstalled."
  fi
  exit 0
fi

if [ "$1" = "uninstall-help" ]; then

  if [ -z "$_distro" ]; then
    _distro_prompt
  fi

  cd "$_where"

  if [ "$_distro" = "Arch" ]; then
    msg2 "List of installed custom tkg kernels: "
    pacman -Qs "linux.*tkg" || true
    msg2 "To uninstall a version, remove the kernel package and its headers with: "
    msg2 "      sudo pacman -Rns PACKAGE PACKAGE-headers"
    msg2 "       where PACKAGE is the installed linux-tkg package name shown above."
  elif [[ "$_distro" =~ ^(Ubuntu|Debian)$ ]]; then
    msg2 "List of installed custom tkg kernels: "
    dpkg -l "*tkg*" | grep "linux.*tkg"
    dpkg -l "*linux-libc-dev*" | grep "linux.*tkg"
    msg2 "To uninstall a version, you should remove the linux-image, linux-headers and linux-libc-dev associated to it (if installed), with: "
    msg2 "      sudo apt remove linux-image-VERSION linux-headers-VERSION linux-libc-dev-VERSION"
    msg2 "       where VERSION is displayed in the lists above, uninstall only versions that have \"tkg\" in its name"
    msg2 "Note: linux-libc-dev packages are no longer created and installed, you can safely remove any remnants."
  elif [ "$_distro" = "Fedora" ]; then
    msg2 "List of installed custom tkg kernels: "
    dnf list --installed | grep -i "tkg"
    msg2 "To uninstall a version, you should remove the kernel, kernel-headers and kernel-devel associated to it (if installed), with: "
    msg2 "      sudo dnf remove --noautoremove kernel-VERSION kernel-devel-VERSION kernel-headers-VERSION"
    msg2 "       where VERSION is displayed in the second column"
    msg2 "Note: kernel-headers packages are no longer created and installed, you can safely remove any remnants."
  elif [ "$_distro" = "Suse" ]; then
    msg2 "List of installed custom tkg kernels: "
    zypper packages --installed-only | grep "kernel.*tkg"
    msg2 "To uninstall a version, you should remove the kernel, kernel-headers and kernel-devel associated to it (if installed), with: "
    msg2 "      sudo zypper remove --no-clean-deps kernel-VERSION kernel-devel-VERSION kernel-headers-VERSION"
    msg2 "       where VERSION is displayed in the second to last column"
    msg2 "Note: kernel-headers packages are no longer created and installed, you can safely remove any remnants."
  elif [[ "$_distro" =~ ^(Generic|Gentoo)$ ]]; then
    msg2 "Folders in /lib/modules :"
    ls /lib/modules
    msg2 "Files in /boot :"
    ls /boot
    msg2 "To uninstall a kernel version installed through install.sh with 'Generic' as a distro:"
    msg2 "  - Remove manually the corresponding folder in '/lib/modules'"
    msg2 "  - Remove manually the corresponding 'System.map', 'vmlinuz', 'config' and 'initramfs' in the folder :/boot"
    msg2 "  - Update the boot menu. e.g. 'sudo grub-mkconfig -o /boot/grub/grub.cfg'"
    msg2 "To interactively uninstall a Linux-TKG kernel, run: ./install.sh uninstall"
  fi

fi
