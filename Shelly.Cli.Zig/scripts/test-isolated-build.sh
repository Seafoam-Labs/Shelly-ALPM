#!/usr/bin/env bash
set -euo pipefail

# Set to pacman (or the distribution's libalpm development package) to exercise
# declared guest dependencies while checking that Shelly remains RLPM-only.
libalpm_package=${SHELLY_TEST_LIBALPM_PACKAGE:-}

if [[ $(id -u) -eq 0 ]]; then
  printf 'skipping isolated smoke test: run from an authenticated normal-user session\n' >&2
  exit 77
fi
for command in sudo systemd-nspawn unshare jq pgrep readelf; do
  if ! command -v "$command" >/dev/null; then
    printf 'skipping isolated smoke test: %s is unavailable\n' "$command" >&2
    exit 77
  fi
done
# Authenticate before any supervised build runs in the background.
if [[ -t 0 ]]; then
  sudo -v
elif ! sudo -n true; then
  printf 'skipping isolated smoke test: sudo authentication is required\n' >&2
  exit 77
fi

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
project_dir=$(cd -- "$script_dir/.." && pwd)
fixture_dir=$(mktemp -d /tmp/shelly-isolated-build.XXXXXX)
cleanup() {
  rm -rf -- "$fixture_dir"
}
trap cleanup EXIT

printf 'reviewed group-writable input\n' >"$fixture_dir/reviewed.txt"
chmod 0660 "$fixture_dir/reviewed.txt"
source_digest=$(sha256sum "$fixture_dir/reviewed.txt")
source_digest=${source_digest%% *}

cat >"$fixture_dir/PKGBUILD" <<'PKGBUILD'
pkgname=shelly-isolated-smoke
pkgver=1
pkgrel=1
arch=('any')
license=('MIT')
depends=('bash')
makedepends=('cmake')
options=('!strip')
source=('reviewed.txt')
build() {
  test "$(id -u)" = 1000
  test "$(id -g)" = 1000
  test "$PWD" = "$srcdir"
  test -x /build/source
  test -r /etc/shellybuild.conf
  # systemd's tmpfiles.d/root.conf sets / to 555.
  [[ $(stat -c '%u:%g:%a' /) == 0:0:[57]55 ]]
  for path in /build /usr/local/libexec /usr/local/libexec/shelly /usr/local/libexec/shelly/shelly; do
    test "$(stat -c '%u:%g:%a' "$path")" = 0:0:755
  done
  test "$(stat -c '%u:%g:%a' /etc/shellybuild.conf)" = 0:0:644
  for setting in 'build = "/build/work"' 'packages = "/build/artifacts"' 'sources = "/build/sources"' 'logs = "/build/logs"'; do
    grep -Fxq "$setting" /etc/shellybuild.conf
  done
  for path in /build/source /build/artifacts /build/work /build/sources /build/logs /home/shelly-build; do
    test "$(stat -c '%u:%g' "$path")" = 1000:1000
    test -w "$path"
  done
  test "$(stat -c %a /build/source/reviewed.txt)" = 660
  grep -qx 'reviewed group-writable input' /build/source/reviewed.txt
  test -s /etc/ld.so.cache
  grep -q '^systemd-network:' /etc/passwd
  test -d /var/lib/private
  test -s /etc/ssl/certs/ca-certificates.crt
  cmake --version
  test "$(stat -c '%u:%g:%a' /usr/local/libexec/shelly/shelly)" = 0:0:755
  test ! -e /usr/local/libexec/shelly/shelly-rlpm-action-worker
  test ! -e /usr/local/libexec/shelly/shelly-download-worker
  if [[ $shelly_rlpm_only == true ]]; then
    local linked
    linked=$(LC_ALL=C ldd /usr/local/libexec/shelly/shelly)
    [[ $linked != *libalpm* && $linked != *'not found'* ]]
    if [[ -z $shelly_libalpm_package ]]; then
      if command -v pacman; then return 1; fi
      if compgen -G '/usr/lib/libalpm.so*'; then return 1; fi
    fi
  fi
  if [[ -n $shelly_libalpm_package ]]; then
    pkg-config --exists libalpm
    printf '#include <alpm.h>\nint main(void) { return alpm_version() == 0; }\n' >alpm-smoke.c
    local -a alpm_flags
    read -r -a alpm_flags <<<"$(pkg-config --cflags --libs libalpm)"
    cc alpm-smoke.c -o alpm-smoke "${alpm_flags[@]}"
    ./alpm-smoke
    local application_linked
    application_linked=$(LC_ALL=C ldd ./alpm-smoke)
    [[ $application_linked == *libalpm.so* && $application_linked != *'not found'* ]]
  fi
  # Keep the guest alive until the host supervisor checks its private boundary.
  for ((attempt = 0; attempt < 300; attempt++)); do
    if test -r /build/source/.host-boundary-checked; then
      return 0
    fi
    sleep 0.1
  done
  printf 'host operation-boundary check timed out\n' >&2
  return 1
}
package() {
  # Output-only requirements must not be installed while provisioning.
  depends=('shelly-isolated-runtime-only')
  # CUPS uses clustered flags while assigning virtual group ownership.
  install -dm700 -g 209 "$pkgdir/etc/cups/ssl"
  test "$(stat -c '%u:%g:%a' "$pkgdir/etc/cups/ssl")" = 1000:1000:700
  # Meson launches FUSE's install helper in a separate /bin/sh process.
  /bin/sh -ec '
    install -Dm755 /usr/bin/true "$1/usr/bin/fusermount3"
    chown root:root "$1/usr/bin/fusermount3"
    chmod u+s "$1/usr/bin/fusermount3"
    mkdir -p "$1/dev"
    mknod "$1/dev/fuse" -m 0666 c 10 229
    test -e "$1/dev/fuse"
    test ! -c "$1/dev/fuse"
  ' sh "$pkgdir"
  test "$(stat -c '%u:%g:%a' "$pkgdir/usr/bin/fusermount3")" = 1000:1000:4755
  rm -r "$pkgdir/dev"
  install -Dm644 /dev/null "$pkgdir/usr/share/shelly-isolated-smoke/marker"
  chown root:root "$pkgdir/usr/share/shelly-isolated-smoke/marker"
  mkdir -p "$pkgdir/usr/info" "$pkgdir/usr/share/info"
  for target in usr/info/dir usr/share/info/dir .packlist smoke.pod; do
    printf 'purge me\n' >"$pkgdir/$target"
  done
}
PKGBUILD
printf "sha256sums=('%s')\n" "$source_digest" >>"$fixture_dir/PKGBUILD"
printf 'shelly_libalpm_package=%q\n' "$libalpm_package" >>"$fixture_dir/PKGBUILD"
printf '%s\n' 'if [[ -n $shelly_libalpm_package ]]; then makedepends+=("$shelly_libalpm_package"); fi' >>"$fixture_dir/PKGBUILD"

# This test-only wrapper runs after sudo, so sudo's umask policy cannot mask
# the regression. SUDO_USER/UID/GID continue to identify the normal caller.
cat >"$fixture_dir/root-wrapper" <<'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
mask=$1
shift
umask "$mask"
# Inner review subprocesses use sudo's ordinary -u invocation, not this wrapper.
export SHELLY_ELEVATOR=/usr/bin/sudo
coordinator=""
cleanup() {
  if [[ -n $coordinator ]]; then
    kill -INT "$coordinator" 2>/dev/null || true
    wait "$coordinator" 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

find_nspawn_root() {
  local parent=$1 pid index
  local -a arguments
  while read -r pid; do
    [[ -n $pid ]] || continue
    if [[ $(cat "/proc/$pid/comm" 2>/dev/null) == systemd-nspawn ]]; then
      if mapfile -d '' -t arguments <"/proc/$pid/cmdline"; then
        for ((index = 0; index + 1 < ${#arguments[@]}; index++)); do
          if [[ ${arguments[index]} == --directory ]]; then
            printf '%s\n' "${arguments[index + 1]}"
            return 0
          fi
        done
      fi
    fi
    if find_nspawn_root "$pid"; then return 0; fi
  done < <(pgrep -P "$parent" || true)
  return 1
}

"$@" &
coordinator=$!
root_path=""
deadline=$((SECONDS + 300))
while ((SECONDS < deadline)); do
  if root_path=$(find_nspawn_root "$coordinator"); then break; fi
  kill -0 "$coordinator" 2>/dev/null || break
  sleep 0.1
done
[[ $root_path =~ ^/var/lib/shelly/build-roots/v1/operations/[a-f0-9]{32}/root$ ]]
operation_path=${root_path%/root}
test "$(stat -c '%u:%g:%a' "$operation_path")" = 0:0:700
test "$(stat -c '%u:%g:%a' "${operation_path%/*}")" = 0:0:700
actual_mask=$(awk '/^Umask:/ {print $2}' "/proc/$coordinator/status")
test "$actual_mask" = "$mask"
printf '%s\n' "$mask" >"$root_path/build/source/.host-boundary-checked"
chmod 0644 "$root_path/build/source/.host-boundary-checked"
status=0
wait "$coordinator" || status=$?
coordinator=""
test "$status" = 0
test ! -e "$operation_path"
WRAPPER

if [[ -z ${SHELLY_BIN:-} ]]; then
  env ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-/tmp/shelly-zig-global-cache}" \
    zig build --build-file "$project_dir/build.zig" -Dlibalpm="${SHELLY_LIBALPM:-true}"
  shelly_bin="$project_dir/zig-out/bin/shelly"
else
  shelly_bin=$SHELLY_BIN
fi

shelly_bin=$(realpath -- "$shelly_bin")
shelly_dynamic=$(LC_ALL=C readelf -d "$shelly_bin")
shelly_rlpm_only=true
if [[ $shelly_dynamic == *libalpm.so* ]]; then shelly_rlpm_only=false; fi
printf 'shelly_rlpm_only=%s\n' "$shelly_rlpm_only" >>"$fixture_dir/PKGBUILD"

review_json=$("$shelly_bin" build --review-only --json "$fixture_dir/PKGBUILD")
review_digest=$(jq -er '.reviewDigest | select(test("^[0-9a-f]{64}$"))' <<<"$review_json")
jq -e '.relatedFiles[] | select(.name == "reviewed.txt" and .permissions == 432)' \
  <<<"$review_json" >/dev/null

for mask in 0022 0007 0027 0077; do
  case_dir="$fixture_dir/$mask"
  mkdir "$case_dir"
  # %q preserves literal paths and arguments in the generated shell wrapper.
  printf '#!/usr/bin/env bash\nexec /usr/bin/sudo -n /bin/bash %q %q "$@"\n' \
    "$fixture_dir/root-wrapper" "$mask" >"$case_dir/elevator"
  chmod 0755 "$case_dir/elevator"
  SHELLY_ELEVATOR="$case_dir/elevator" "$shelly_bin" build \
    --isolated \
    --sync-deps \
    --review-digest "$review_digest" \
    --no-confirm \
    --no-check \
    --nosign \
    --package-destination "$case_dir" \
    "$fixture_dir/PKGBUILD"

  artifact="$case_dir/shelly-isolated-smoke-1-1-any.pkg.tar.zst"
  test -f "$artifact"
  test "$(stat -c %u "$artifact")" = "$(id -u)"
  test "$(stat -c %g "$artifact")" = "$(id -g)"
  tar -xOf "$artifact" .PKGINFO >"$case_dir/pkginfo"
  tar -xOf "$artifact" .BUILDINFO >"$case_dir/buildinfo"
  grep -q '^installed = cmake-' "$case_dir/buildinfo"
  if [[ $shelly_rlpm_only == true && -z $libalpm_package ]] && grep -Eq '^installed = (pacman|libalpm)-' "$case_dir/buildinfo"; then
    printf 'RLPM-only guest installed pacman or libalpm\n' >&2
    exit 1
  fi
  if [[ -n $libalpm_package ]]; then
    grep -Fq "installed = $libalpm_package-" "$case_dir/buildinfo"
  fi
  grep -Fxq 'depend = shelly-isolated-runtime-only' "$case_dir/pkginfo"
  tar -tf "$artifact" >"$case_dir/archive-entries"
  grep -Fxq 'usr/share/shelly-isolated-smoke/marker' "$case_dir/archive-entries"
  tar --numeric-owner -tvf "$artifact" etc/cups/ssl/ >"$case_dir/ssl-metadata"
  awk '$1 == "drwx------" && $2 == "0/209" {found=1} END {exit !found}' "$case_dir/ssl-metadata"
  tar -xOf "$artifact" .MTREE | gzip -dc >"$case_dir/mtree"
  awk '$1 == "./etc/cups/ssl" && /uid=0 / && /gid=209 / && /mode=700( |$)/ {found=1} END {exit !found}' "$case_dir/mtree"
  tar --numeric-owner -tvf "$artifact" usr/bin/fusermount3 >"$case_dir/fuse-metadata"
  awk '$1 == "-rwsr-xr-x" && $2 == "0/0" {found=1} END {exit !found}' "$case_dir/fuse-metadata"
  awk '$1 == "./usr/bin/fusermount3" && /uid=0 / && /gid=0 / && /mode=4755( |$)/ {found=1} END {exit !found}' "$case_dir/mtree"
  if grep -Eq '^(\./)?dev(/|$)' "$case_dir/archive-entries"; then
    printf 'isolated package retained a temporary device node\n' >&2
    exit 1
  fi
  if grep -Exq '(\./)?(usr/info/dir|usr/share/info/dir|\.packlist|smoke\.pod)' "$case_dir/archive-entries"; then
    printf 'isolated package retained a purge target\n' >&2
    exit 1
  fi
  printf 'isolated build smoke test passed with coordinator umask %s\n' "$mask"
done
