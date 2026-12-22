# Maintainer: Zoey Bauer <zoey.erin.bauer@gmail.com>
# Maintainer: Caroline Snyder <hirpeng@gmail.com>
pkgbase=shelly-bin
pkgname=('shelly-bin' 'shelly-flatpak-backend-bin')
pkgver=3.4.4
pkgrel=2
arch=('x86_64')
url="https://github.com/Seafoam-Labs/Shelly-ALPM"
license=('GPL-3.0-only')
makedepends=('go-md2man' 'binutils' 'patchelf')

# libpearl is built by the release pipeline and bundled in the release
# tarball as the dynamic pearl-1 core the prebuilt UI links against.
_libpearl_ver=0.1.4
# Declare the expected release variant and verify it against the shipped CLI.
_shelly_libalpm=${SHELLY_LIBALPM:-true}
case $_shelly_libalpm in
  true) _shelly_native_depends=('pacman'); _shelly_native_optdepends=() ;;
  false) _shelly_native_depends=(); _shelly_native_optdepends=('pacman: package-owner lookup for pacfile merging') ;;
  *) printf 'SHELLY_LIBALPM must be true or false\n' >&2; return 1 ;;
esac

# The release tarball bundles only PNG icons; fetch the symbolic tray icons
# used by shelly-notifications (UseSymbolicTray) from the release tag.
source=(
    "Shelly-ALPM-linux-x64-${pkgver}.tar.gz::https://github.com/Seafoam-Labs/Shelly-ALPM/releases/download/v${pkgver}/Shelly-ALPM-linux-x64.tar.gz"
    "Shelly-Flatpak-Backend-linux-x64-${pkgver}.tar.gz::https://github.com/Seafoam-Labs/Shelly-ALPM/releases/download/v${pkgver}/Shelly-Flatpak-Backend-linux-x64.tar.gz"
    "shelly-updates-symbolic-${pkgver}.svg::https://raw.githubusercontent.com/Seafoam-Labs/Shelly-ALPM/v${pkgver}/assets/shelly-updates-symbolic.svg"
    "shelly-shell-symbolic-${pkgver}.svg::https://raw.githubusercontent.com/Seafoam-Labs/Shelly-ALPM/v${pkgver}/assets/shelly-shell-symbolic.svg"
    'shellybuild.conf'
    'com.shellyorg.shelly.desktop'
    'com.shellyorg.shelly-notifications.desktop'
    'shelly-flatpak-integrate'
    'com.shellyorg.shelly.policy'
)

sha256sums=('01ca6ca5f57f77c1db8d313399d99a69289e4883f2f4394b2e5029be7a83d64b'
            'a2b85e85a609a7e54308d5cc4b1e1142c72d73679bd7ac7c2be6d7f58e29134b'
            'cfec9274ece30407404b3c41187c465c68f1a6017394ac31c0be937d06f8a850'
            '27eb0cf269296254f45c68c88a27b0e43817bb6107db8e7edb87ea030730bf25'
            '14822fabf00c21937d4df2e634d95e1c2d1666ec211ab9d0531f688909208f56'
            '8bad08acc2a96864610fca6154fece5ebb0020d46f983384927cc33a6064c58b'
            'b4b14fd51f4bcaf0c21fcec7a1afbf08ebd36fbc309d13d02853456a39f04f0b'
            '8152640d49126120d93f2ad63c36df485a7edeb9d2c9b665cec7a7c98a157406'
            '17ce8b6518c7141c0ff4089756bffe72ba51071bcac8addcb56170c206dc570d')

_install_libpearl() {
  local libpearl_so
  libpearl_so=$(basename "$(readlink -f "${srcdir}/lib/libpearl-1.so.0")") || return 1
  if [[ ! -f "${srcdir}/lib/${libpearl_so}" ]]; then
    printf 'Release tarball did not include libpearl-1.so.0\n' >&2
    return 1
  fi
  install -d "${pkgdir}/usr/lib/shelly"
  install -Dm755 "${srcdir}/lib/${libpearl_so}" \
    "${pkgdir}/usr/lib/shelly/${libpearl_so}"
  ln -s "${libpearl_so}" "${pkgdir}/usr/lib/shelly/libpearl-1.so.0"
  if ! cmp -s "${srcdir}/lib/${libpearl_so}" \
      "${pkgdir}/usr/lib/shelly/${libpearl_so}"; then
    printf 'Staged libpearl differs from the release bundle\n' >&2
    return 1
  fi
}

_patch_libpearl_ui() {
  local binary="$1"
  patchelf --set-rpath '$ORIGIN/../lib/shelly' "${binary}" || return 1
  if [[ "$(patchelf --print-rpath "${binary}")" != '$ORIGIN/../lib/shelly' ]]; then
    printf 'Installed Shelly UI has an unexpected private-library search path\n' >&2
    return 1
  fi
}

package_shelly-bin() {
  pkgdesc="Shelly: A Modern Arch Package Manager (prebuilt binary)"
  provides=("shelly=${pkgver}" "shelly-tui=${pkgver}")
  conflicts=('shelly' 'shelly-git' 'shelly-tui' 'shelly-tui-git')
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
      'shelly-flatpak-backend-bin: Flatpak package management support'
      'fwupd: Firmware page for device firmware updates'
      'util-linux: isolate fresh-root provisioning for --isolated builds'
      'fuse2: run AppImages that require FUSE 2'
  )

  local shelly_dynamic
  shelly_dynamic=$(LC_ALL=C readelf -d "$srcdir/shelly") || return 1
  if [[ $shelly_dynamic != *'Shared library: [libsqlite3.so.0]'* ]]; then
    printf 'Shelly CLI must directly depend on libsqlite3.so.0 (#2059)\n' >&2
    return 1
  fi
  if [[ $_shelly_libalpm == true && $shelly_dynamic != *libalpm.so* ]] ||
     [[ $_shelly_libalpm == false && $shelly_dynamic == *libalpm.so* ]]; then
    printf 'Shelly binary does not match SHELLY_LIBALPM package metadata\n' >&2
    return 1
  fi

  # Install Shelly.Gtk binary
  install -Dm755 "$srcdir/shelly-ui" "$pkgdir/usr/bin/shelly-ui"

  # The dynamic pearl-1 core bundled in the release tarball, which the
  # prebuilt UI links against.
  _install_libpearl
  _patch_libpearl_ui "$pkgdir/usr/bin/shelly-ui"
  local ui_dynamic
  ui_dynamic=$(LC_ALL=C readelf -d "$pkgdir/usr/bin/shelly-ui") || return 1
  if [[ $ui_dynamic != *'Shared library: [libpearl-1.so.0]'* ]]; then
    printf 'Shelly UI must link the dynamic libpearl-1 core\n' >&2
    return 1
  fi

  # Install Shelly-Notifications binary
  install -Dm755 "$srcdir/shelly-notifications" "$pkgdir/usr/bin/shelly-notifications"

  # Install Shelly.Cli binary
  install -Dm755 "$srcdir/shelly" "$pkgdir/usr/bin/shelly"

  install -Dm755 "$srcdir/shelly-tui" "$pkgdir/usr/bin/shelly-tui"

  # Install Shelly.Key binary
  install -Dm755 "$srcdir/shelly-key" "$pkgdir/usr/bin/shelly-key"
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
  install -Dm644 "$srcdir/shellylogo.png" "$pkgdir/usr/share/icons/hicolor/256x256/apps/shelly.png"
  install -Dm644 "$srcdir/shelly-updates-symbolic-${pkgver}.svg" "$pkgdir/usr/share/icons/hicolor/symbolic/apps/shelly-updates-symbolic.svg"
  install -Dm644 "$srcdir/shelly-shell-symbolic-${pkgver}.svg" "$pkgdir/usr/share/icons/hicolor/symbolic/apps/shelly-shell-symbolic.svg"

  install -Dm644 "$srcdir/shellylogo-tray.png" "$pkgdir/usr/share/icons/hicolor/256x256/apps/shelly-tray.png"
  install -Dm644 "$srcdir/shellylogo-update.png" "$pkgdir/usr/share/icons/hicolor/256x256/apps/shelly-update.png"

  install -Dm644 "$srcdir/shelly.bash" "$pkgdir/usr/share/bash-completion/completions/shelly"

  # Install fish shell completions
  install -Dm644 "$srcdir/shelly.fish" "$pkgdir/usr/share/fish/vendor_completions.d/shelly.fish"

  # Install zsh shell completions
  install -Dm644 "$srcdir/_shelly" "$pkgdir/usr/share/zsh/site-functions/_shelly"

  # Install man page
  "$srcdir/shelly" utility --docs | go-md2man > "$srcdir/shelly.1"
  sed -i "s|^\\.TH .*|.TH \"SHELLY\" \"1\" \"\" \"Shelly ${pkgver}\" \"Shelly CLI Manual\"|" "$srcdir/shelly.1"
  printf '\n.SH AUTHORS\nSeafoam Labs.\n' >> "$srcdir/shelly.1"
  install -Dm644 "$srcdir/shelly.1" "$pkgdir/usr/share/man/man1/shelly.1"

  # Install translations
  if [ -d "$srcdir/locale" ]; then
    install -d "$pkgdir/usr/share/locale"
    cp -r -- "$srcdir/locale/." "$pkgdir/usr/share/locale/"
  fi

  # Install Flatpak integration script
  install -Dm755 "$srcdir/shelly-flatpak-integrate" \
    "$pkgdir/usr/bin/shelly-flatpak-integrate"
}

package_shelly-flatpak-backend-bin() {
  pkgdesc="Optional native Flatpak backend for Shelly (prebuilt binary)"
  depends=("shelly-bin=${pkgver}-${pkgrel}" 'flatpak')
  provides=("shelly-flatpak-backend=${pkgver}")
  conflicts=('shelly-flatpak-backend' 'shelly-flatpak-backend-git')

  install -Dm755 \
    "$srcdir/libshelly-flatpak-backend.so.1.0.0" \
    "$pkgdir/usr/lib/shelly/libshelly-flatpak-backend.so.1.0.0"
  ln -s libshelly-flatpak-backend.so.1.0.0 \
    "$pkgdir/usr/lib/shelly/libshelly-flatpak-backend.so.1"
}
