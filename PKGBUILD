# Maintainer: Zoey Bauer <zoey.erin.bauer@gmail.com>
# Maintainer: Caroline Snyder <hirpeng@gmail.com>
pkgbase=shelly
pkgname=('shelly' 'shelly-flatpak-backend')
pkgver=3.4.4
pkgrel=2
arch=('x86_64' 'aarch64')
url="https://github.com/Seafoam-Labs/Shelly-ALPM"
license=('GPL-3.0-only')
makedepends=('libarchive' 'curl' 'sqlite' 'gnupg' 'git' 'pkgconf' 'gtk4' 'libpng' 'patchelf' 'zig>=0.17.1' 'gettext' 'flatpak' 'go-md2man')

# Keep package metadata tied to the compiled native backend variant.
_shelly_libalpm=${SHELLY_LIBALPM:-true}
case $_shelly_libalpm in
  true) _shelly_native_depends=('pacman'); _shelly_native_optdepends=() ;;
  false) _shelly_native_depends=(); _shelly_native_optdepends=('pacman: package-owner lookup for pacfile merging') ;;
  *) printf 'SHELLY_LIBALPM must be true or false\n' >&2; return 1 ;;
esac
makedepends+=('binutils' "${_shelly_native_depends[@]}")

# libpearl is compiled from the latest release at packaging time and shipped
# as the dynamic pearl-1 core; Shelly never bundles it statically.
_libpearl_ver=0.1.4

# Source tarball from GitHub release
source=("${pkgname}-${pkgver}.tar.gz::https://github.com/Seafoam-Labs/Shelly-ALPM/archive/v${pkgver}.tar.gz"
        "libpearl-${_libpearl_ver}.tar.gz::https://github.com/Seafoam-Labs/libpearl/archive/refs/tags/v${_libpearl_ver}.tar.gz"
        'shellybuild.conf'
        'com.shellyorg.shelly.desktop'
        'com.shellyorg.shelly-notifications.desktop'
        'shelly-flatpak-integrate'
        'com.shellyorg.shelly.policy')

sha256sums=('2e13723822efd6a61a56cf3fa1c91780a258ca791be76d10541ed50eff538833'
            '5d7a9ac8d4f5ebe044d42d4482ac093e292fc6e19cadbf2f1fdcfc78d0ec5c4f'
            '14822fabf00c21937d4df2e634d95e1c2d1666ec211ab9d0531f688909208f56'
            '8bad08acc2a96864610fca6154fece5ebb0020d46f983384927cc33a6064c58b'
            'b4b14fd51f4bcaf0c21fcec7a1afbf08ebd36fbc309d13d02853456a39f04f0b'
            '8152640d49126120d93f2ad63c36df485a7edeb9d2c9b665cec7a7c98a157406'
            '17ce8b6518c7141c0ff4089756bffe72ba51071bcac8addcb56170c206dc570d')
# GitHub replaces "+" with "-" in archive top-level directory names.
_source_dir="Shelly-ALPM-${pkgver//+/-}"

prepare() {
  cd "$srcdir/${_source_dir}"

  # fetch zig deps here so build() and check() run offline
  local dir
  for dir in Shelly.Flatpak.Backend Shelly.Ui.Gtk Shelly.Cli.Zig Shelly.Key Shelly.Tui Shelly.Notifications.Zig Shelly.PackageManager; do
    (cd "$dir" && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build --fetch=all \
      --cache-dir "${srcdir}/zig-cache")
  done

  (cd "${srcdir}/libpearl-${_libpearl_ver}" && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build --fetch=all \
    --cache-dir "${srcdir}/zig-cache")
}

_build_libpearl() {
  local out="${srcdir}/libpearl-out"
  (cd "${srcdir}/libpearl-${_libpearl_ver}" && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build \
    --prefix "${out}" \
    --cache-dir "${srcdir}/zig-cache" \
    -Dcpu=baseline \
    -Doptimize=safe \
    -Dcommunity-theme-repository=false)

  # libpearl ships no pkg-config file; expose the staged core so the UI
  # links it exactly like an installed libpearl-1.
  install -d "${out}/lib/pkgconfig"
  cat > "${out}/lib/pkgconfig/pearl-1.pc" <<EOF
prefix=${out}
libdir=\${prefix}/lib

Name: pearl-1
Description: Pearl presentation core (built with Shelly)
Version: ${_libpearl_ver}
Libs: -L\${libdir} -lpearl-1
EOF
}

_use_libpearl() {
  export PKG_CONFIG_PATH="${srcdir}/libpearl-out/lib/pkgconfig${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}"
  export LD_LIBRARY_PATH="${srcdir}/libpearl-out/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
}

_install_libpearl() {
  local libpearl_so
  libpearl_so=$(basename "$(readlink -f "${srcdir}/libpearl-out/lib/libpearl-1.so.0")") || return 1
  if [[ ! -f "${srcdir}/libpearl-out/lib/${libpearl_so}" ]]; then
    printf 'libpearl build did not produce libpearl-1.so.0\n' >&2
    return 1
  fi
  install -d "${pkgdir}/usr/lib/shelly" "${pkgdir}/usr/share"
  install -Dm755 "${srcdir}/libpearl-out/lib/${libpearl_so}" \
    "${pkgdir}/usr/lib/shelly/${libpearl_so}"
  ln -s "${libpearl_so}" "${pkgdir}/usr/lib/shelly/libpearl-1.so.0"
  if ! cmp -s "${srcdir}/libpearl-out/lib/${libpearl_so}" \
      "${pkgdir}/usr/lib/shelly/${libpearl_so}"; then
    printf 'Staged libpearl differs from the built core\n' >&2
    return 1
  fi
  cp -a "${srcdir}/libpearl-out/share/libpearl" "${pkgdir}/usr/share/"
}

_patch_libpearl_ui() {
  local binary="$1"
  patchelf --set-rpath '$ORIGIN/../lib/shelly' "${binary}" || return 1
  if [[ "$(patchelf --print-rpath "${binary}")" != '$ORIGIN/../lib/shelly' ]]; then
    printf 'Installed Shelly UI has an unexpected private-library search path\n' >&2
    return 1
  fi
}

build() {
  cd "$srcdir/${_source_dir}"

  _build_libpearl
  _use_libpearl

  (cd Shelly.Flatpak.Backend && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build --verbose \
    --prefix "${srcdir}/${_source_dir}/out-flatpak-backend" \
    --cache-dir "${srcdir}/zig-cache" \
    -Dcpu=baseline \
    -Doptimize=safe)

  (cd Shelly.Ui.Gtk && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build --verbose \
    --prefix "${srcdir}/${_source_dir}/out" \
    --cache-dir "${srcdir}/zig-cache" \
    -Dflatpak-backend-package=shelly-flatpak-backend \
    -Dcpu=baseline \
    -Doptimize=safe)

  (cd Shelly.Cli.Zig && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build -Dlibalpm="${_shelly_libalpm}" --verbose \
    --prefix "${srcdir}/${_source_dir}/out-cli" \
    --cache-dir "${srcdir}/zig-cache" \
    -Dcpu=baseline \
    -Doptimize=small)

  (cd Shelly.Key && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build --verbose \
    --prefix "${srcdir}/${_source_dir}/out-key" \
    --cache-dir "${srcdir}/zig-cache" \
    -Dcpu=baseline \
    -Doptimize=small)

  # Release builds look up the CLI on PATH; pin it to the packaged binary.
  (cd Shelly.Tui && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build --verbose \
    --prefix "${srcdir}/${_source_dir}/out-tui" \
    --cache-dir "${srcdir}/zig-cache" \
    -Dshelly-bin=/usr/bin/shelly \
    -Dcpu=baseline \
    -Doptimize=safe)

   (cd Shelly.Notifications.Zig && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build --verbose \
     --prefix "${srcdir}/${_source_dir}/out-notifications" \
     --cache-dir "${srcdir}/zig-cache" \
     -Dcpu=baseline \
     -Doptimize=small)

  ./out-cli/bin/shelly utility --completions bash > shelly.bash
  ./out-cli/bin/shelly utility --completions fish > shelly.fish
  ./out-cli/bin/shelly utility --completions zsh  > _shelly

  ./out-cli/bin/shelly utility --docs | go-md2man > shelly.1
  sed -i "s|^\\.TH .*|.TH \"SHELLY\" \"1\" \"\" \"Shelly ${pkgver}\" \"Shelly CLI Manual\"|" shelly.1
  printf '\n.SH AUTHORS\nSeafoam Labs.\n' >> shelly.1

  for po_file in Shelly.Ui.Gtk/po/*.po; do
    [ -f "$po_file" ] || continue
    lang=$(basename "$po_file" .po)
    msgfmt "$po_file" -o "shelly-ui-${lang}.mo"
  done

  for po_file in Shelly.Notifications.Zig/po/*.po; do
    [ -f "$po_file" ] || continue
    lang=$(basename "$po_file" .po)
    msgfmt "$po_file" -o "shelly-notifications-${lang}.mo"
  done

  for po_file in Shelly.Tui/po/*.po; do
    [ -f "$po_file" ] || continue
    lang=$(basename "$po_file" .po)
    msgfmt "$po_file" -o "shelly-tui-${lang}.mo"
  done
}

check() {
  cd "$srcdir/${_source_dir}"

  (cd Shelly.Flatpak.Backend && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build test abi-test integration-test \
    --cache-dir "${srcdir}/zig-cache")
  (cd Shelly.PackageManager && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build -Dlibalpm="${_shelly_libalpm}" flatpak-test \
    --cache-dir "${srcdir}/zig-cache")
  (cd Shelly.Cli.Zig && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build -Dlibalpm="${_shelly_libalpm}" test \
    --cache-dir "${srcdir}/zig-cache")
  (cd Shelly.Tui && ZIG_GLOBAL_CACHE_DIR="${srcdir}/zig-global-cache" zig build -Dshelly-bin=/usr/bin/shelly test \
    --cache-dir "${srcdir}/zig-cache")
}

package_shelly() {
  pkgdesc="Shelly: A Modern Arch Package Manager"
  provides=('shelly' "shelly-tui=${pkgver}")
  conflicts=('shelly-git' 'shelly-bin' 'shelly-tui' 'shelly-tui-git' 'libpearl')
  backup=('etc/shellybuild.conf')
  depends=(
      "${_shelly_native_depends[@]}"
      'gtk4'
      'glib2'
      'libpng'
      'sudo'
      'tar'
      'bash'
      'git'
      'hicolor-icon-theme'
      'dbus'
      'glibc'
      'libarchive'
    'curl'
    'sqlite'
      'dconf'
      'polkit'
      'gnupg'
      'zstd'
  )
  optdepends=(
      "${_shelly_native_optdepends[@]}"
      'fish: Fish shell completions'
      'zsh: Zsh shell completions'
      'libstarfish: dependency viewer for arch packages'
      'shelly-flatpak-backend: Flatpak package management support'
      'fwupd: Firmware page for device firmware updates'
      'util-linux: isolate fresh-root provisioning for --isolated builds'
      'fuse2: run AppImages that require FUSE 2'
  )

  cd "$srcdir/${_source_dir}"
  install -Dm755 out-notifications/bin/shelly-notifications "$pkgdir/usr/bin/shelly-notifications"
  install -Dm755 out/bin/Shelly_Ui_Gtk "$pkgdir/usr/bin/shelly-ui"
  _install_libpearl
  _patch_libpearl_ui "$pkgdir/usr/bin/shelly-ui"
  local ui_dynamic
  ui_dynamic=$(LC_ALL=C readelf -d "$pkgdir/usr/bin/shelly-ui") || return 1
  if [[ $ui_dynamic != *'Shared library: [libpearl-1.so.0]'* ]]; then
    printf 'Shelly UI must link the dynamic libpearl-1 core\n' >&2
    return 1
  fi
  install -Dm755 out-cli/bin/shelly "$pkgdir/usr/bin/shelly"
  local shelly_dynamic
  shelly_dynamic=$(LC_ALL=C readelf -d "$pkgdir/usr/bin/shelly") || return 1
  if [[ $shelly_dynamic != *'Shared library: [libsqlite3.so.0]'* ]]; then
    printf 'Shelly CLI must directly depend on libsqlite3.so.0 (#2059)\n' >&2
    return 1
  fi
  if [[ $_shelly_libalpm == true && $shelly_dynamic != *libalpm.so* ]] ||
     [[ $_shelly_libalpm == false && $shelly_dynamic == *libalpm.so* ]]; then
    printf 'Shelly binary does not match SHELLY_LIBALPM package metadata\n' >&2
    return 1
  fi
  install -Dm755 out-key/bin/shelly-key "$pkgdir/usr/bin/shelly-key"
  install -Dm755 out-tui/bin/Shelly_Tui "$pkgdir/usr/bin/shelly-tui"
  install -Dm644 "$srcdir/shellybuild.conf" "$pkgdir/etc/shellybuild.conf"

  # Install desktop entries
  install -Dm644 "$srcdir/com.shellyorg.shelly.desktop" \
    "$pkgdir/usr/share/applications/com.shellyorg.shelly.desktop"
  install -Dm644 "$srcdir/com.shellyorg.shelly-notifications.desktop" \
    "$pkgdir/usr/share/applications/com.shellyorg.shelly-notifications.desktop"

  # Install Polkit policy for privileged Shelly CLI execution via pkexec
  install -Dm644 "$srcdir/com.shellyorg.shelly.policy" \
    "$pkgdir/usr/share/polkit-1/actions/com.shellyorg.shelly.policy"

  # Install icon
  install -Dm644 assets/shellylogo.png "$pkgdir/usr/share/icons/hicolor/256x256/apps/shelly.png"
  install -Dm644 assets/shelly-updates-symbolic.svg "$pkgdir/usr/share/icons/hicolor/symbolic/apps/shelly-updates-symbolic.svg"
  install -Dm644 assets/shelly-shell-symbolic.svg "$pkgdir/usr/share/icons/hicolor/symbolic/apps/shelly-shell-symbolic.svg"

  install -Dm644 assets/shellylogo-tray.png "$pkgdir/usr/share/icons/hicolor/256x256/apps/shelly-tray.png"
  install -Dm644 assets/shellylogo-update.png "$pkgdir/usr/share/icons/hicolor/256x256/apps/shelly-update.png"

  # Install shell completions
  install -Dm644 shelly.bash "$pkgdir/usr/share/bash-completion/completions/shelly"
  install -Dm644 shelly.fish "$pkgdir/usr/share/fish/vendor_completions.d/shelly.fish"
  install -Dm644 _shelly "$pkgdir/usr/share/zsh/site-functions/_shelly"

  # Install man page
  install -Dm644 shelly.1 "$pkgdir/usr/share/man/man1/shelly.1"

  # Install translations
  for mo_file in shelly-ui-*.mo; do
    if [ -f "$mo_file" ]; then
      lang=$(echo "$mo_file" | sed 's/shelly-ui-\(.*\)\.mo/\1/')
      install -Dm644 "$mo_file" "$pkgdir/usr/share/locale/$lang/LC_MESSAGES/shelly-ui.mo"
    fi
  done

  # Install tray service translations
    for mo_file in shelly-notifications-*.mo; do
      if [ -f "$mo_file" ]; then
        lang=$(echo "$mo_file" | sed 's/shelly-notifications-\(.*\)\.mo/\1/')
        install -Dm644 "$mo_file" "$pkgdir/usr/share/locale/$lang/LC_MESSAGES/shelly-notifications.mo"
      fi
    done

  # Install TUI translations
  for mo_file in shelly-tui-*.mo; do
    if [ -f "$mo_file" ]; then
      lang=$(echo "$mo_file" | sed 's/shelly-tui-\(.*\)\.mo/\1/')
      install -Dm644 "$mo_file" "$pkgdir/usr/share/locale/$lang/LC_MESSAGES/shelly-tui.mo"
    fi
  done

  # Install Flatpak integration script
  install -Dm755 "$srcdir/shelly-flatpak-integrate" \
    "$pkgdir/usr/bin/shelly-flatpak-integrate"
}

package_shelly-flatpak-backend() {
  pkgdesc="Optional native Flatpak backend for Shelly"
  depends=("shelly=${pkgver}" 'flatpak')
  provides=("shelly-flatpak-backend=${pkgver}")
  conflicts=('shelly-flatpak-backend-git' 'shelly-flatpak-backend-bin')

  cd "$srcdir/${_source_dir}"
  install -Dm755 \
    out-flatpak-backend/lib/libshelly-flatpak-backend.so.1.0.0 \
    "$pkgdir/usr/lib/shelly/libshelly-flatpak-backend.so.1.0.0"
  ln -s libshelly-flatpak-backend.so.1.0.0 \
    "$pkgdir/usr/lib/shelly/libshelly-flatpak-backend.so.1"
}
