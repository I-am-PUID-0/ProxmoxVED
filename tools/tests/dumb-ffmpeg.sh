#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fixture_dir=$(mktemp -d)
trap 'rm -rf -- "$fixture_dir"' EXIT
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
export STD="" DUMB_TEST_EVENTS="$fixture_dir/events"

for script in ct/dumb.sh install/dumb-install.sh; do
  sed -n '/^setup_dumb_jellyfin_ffmpeg() (/,/^)/p' "$repo_root/$script" >"$fixture_dir/$(basename "$script").func"
  [[ -s "$fixture_dir/$(basename "$script").func" ]] || fail "$script has no Intel FFmpeg bundle wrapper"
done
cmp "$fixture_dir/dumb.sh.func" "$fixture_dir/dumb-install.sh.func" || fail 'FFmpeg install/update wrappers differ'
wrapper=$(cat "$fixture_dir/dumb.sh.func")
wrapper="${wrapper//\/usr\/lib\/jellyfin-ffmpeg/$fixture_dir/bundle}"
eval "$wrapper"
msg_error() { printf 'error\n' >>"$fixture_dir/events"; }
test_architecture=amd64
installed_package=""
repository_status=0
package_status=0
bundle_after_install=healthy
export DUMB_TEST_FFMPEG_STATUS=0 DUMB_TEST_FFPROBE_STATUS=0

dpkg() {
  [[ "$*" == --print-architecture ]] || fail 'unexpected architecture command'
  printf '%s\n' "$test_architecture"
}
dpkg-query() {
  [[ "$1" == -W && "$2" == '-f=${db:Status-Status}' && $# == 3 ]] || fail 'unexpected package identity query'
  printf 'query %s\n' "$3" >>"$fixture_dir/events"
  [[ "$3" == "$installed_package" ]] || return 1
  printf 'installed\n'
}
get_os_info() {
  printf 'os %s\n' "$1" >>"$fixture_dir/events"
  case "$1" in
    id) printf 'debian\n' ;;
    codename) printf 'trixie\n' ;;
    *) fail 'unexpected operating system query' ;;
  esac
}
setup_deb822_repo() {
  [[ $# == 6 && "$1" == jellyfin && "$2" == https://repo.jellyfin.org/jellyfin_team.gpg.key &&
    "$3" == https://repo.jellyfin.org/debian && "$4" == trixie && "$5" == main && "$6" == amd64 ]] || fail 'bundle did not reuse the official signed APT repository helper'
  printf 'repository\n' >>"$fixture_dir/events"
  # This core helper performs apt update; a refresh error must stop provisioning.
  return "$repository_status"
}
install_fixture() {
  mkdir -p "$fixture_dir/bundle/lib/dri"
  cat <<'EOF' >"$fixture_dir/bundle/ffmpeg"
#!/usr/bin/env bash
[[ "$*" == -version ]] || exit 77
printf 'ffmpeg\n' >>"$DUMB_TEST_EVENTS"
printf 'ffmpeg version %s Copyright (c) FFmpeg developers\n' "$DUMB_TEST_FFMPEG_VERSION"
exit "$DUMB_TEST_FFMPEG_STATUS"
EOF
  cat <<'EOF' >"$fixture_dir/bundle/ffprobe"
#!/usr/bin/env bash
[[ "$*" == -version ]] || exit 77
printf 'ffprobe\n' >>"$DUMB_TEST_EVENTS"
printf 'ffprobe version %s Copyright (c) FFmpeg developers\n' "$DUMB_TEST_FFPROBE_VERSION"
exit "$DUMB_TEST_FFPROBE_STATUS"
EOF
  chmod +x "$fixture_dir/bundle/ffmpeg" "$fixture_dir/bundle/ffprobe"
  printf 'fixture-driver\n' >"$fixture_dir/bundle/lib/dri/iHD_drv_video.so"
}
apt() {
  [[ $# == 6 && "$1" == install && "$2" == -y && "$3" == --no-install-recommends &&
    "$4" == --no-remove && "$5" == --reinstall && "$6" == "$expected_package" ]] || fail 'bundle attempted extra services, package removals, or the wrong FFmpeg family'
  printf 'install %s\n' "$6" >>"$fixture_dir/events"
  ((package_status == 0)) || return "$package_status"
  install_fixture
  case "$bundle_after_install" in
    healthy) : ;;
    missing-driver) rm "$fixture_dir/bundle/lib/dri/iHD_drv_video.so" ;;
    empty-driver) : >"$fixture_dir/bundle/lib/dri/iHD_drv_video.so" ;;
    missing-ffprobe) rm "$fixture_dir/bundle/ffprobe" ;;
    *) fail 'unexpected fixture mode' ;;
  esac
}
reset_fixture() {
  rm -rf -- "$fixture_dir/bundle"
  : >"$fixture_dir/events"
  test_architecture=amd64
  installed_package=""
  repository_status=0
  package_status=0
  bundle_after_install=healthy
  expected_package=jellyfin-ffmpeg8
  export DUMB_TEST_FFMPEG_VERSION=8.1.0-Jellyfin DUMB_TEST_FFPROBE_VERSION=8.1.0-Jellyfin
  export DUMB_TEST_FFMPEG_STATUS=0 DUMB_TEST_FFPROBE_STATUS=0
}

reset_fixture
test_architecture=arm64
setup_dumb_jellyfin_ffmpeg || fail 'ARM fallback was rejected'
[[ ! -s "$fixture_dir/events" && ! -e "$fixture_dir/bundle" ]] || fail 'ARM provisioning added a repository, package, or Intel bundle dependency'

reset_fixture
setup_dumb_jellyfin_ffmpeg || fail 'fresh Intel FFmpeg provisioning failed'
[[ "$(tail -n4 "$fixture_dir/events")" == $'repository\ninstall jellyfin-ffmpeg8\nffmpeg\nffprobe' ]] || fail 'fresh bundle was not verified after signed package installation'

for family in 7 8; do
  reset_fixture
  export DUMB_TEST_FFMPEG_VERSION="$family.1.0-Jellyfin" DUMB_TEST_FFPROBE_VERSION="$family.1.0-Jellyfin"
  install_fixture
  setup_dumb_jellyfin_ffmpeg || fail "healthy FFmpeg $family was rejected"
  [[ "$(cat "$fixture_dir/events")" == $'ffmpeg\nffprobe' ]] || fail 'healthy bundle was not reused offline'

  installed_package="jellyfin-ffmpeg$family"
  expected_package="$installed_package"
  rm "$fixture_dir/bundle/ffprobe"
  : >"$fixture_dir/events"
  setup_dumb_jellyfin_ffmpeg || fail "damaged FFmpeg $family was not repaired"
  grep -qxF "install jellyfin-ffmpeg$family" "$fixture_dir/events" || fail 'repair changed the retained FFmpeg package family'
done

reset_fixture
repository_status=37
status=0
setup_dumb_jellyfin_ffmpeg || status=$?
[[ "$status" == 37 ]] || fail 'signed repository/apt refresh failure was ignored'
! grep -q '^install ' "$fixture_dir/events" || fail 'package installation continued after failed repository refresh'
[[ ! -e "$fixture_dir/bundle" ]] || fail 'failed repository setup changed the bundle'

reset_fixture
package_status=42
status=0
setup_dumb_jellyfin_ffmpeg || status=$?
[[ "$status" == 42 ]] || fail 'package failure was ignored'
[[ ! -e "$fixture_dir/bundle" ]] || fail 'native probes ran against an uninstalled bundle'

for problem in missing-driver empty-driver missing-ffprobe failed-ffmpeg failed-ffprobe mismatched-version wrong-build; do
  reset_fixture
  case "$problem" in
    missing-driver | empty-driver | missing-ffprobe) bundle_after_install="$problem" ;;
    failed-ffmpeg) export DUMB_TEST_FFMPEG_STATUS=23 ;;
    failed-ffprobe) export DUMB_TEST_FFPROBE_STATUS=29 ;;
    mismatched-version) export DUMB_TEST_FFPROBE_VERSION=7.1.0-Jellyfin ;;
    wrong-build) export DUMB_TEST_FFMPEG_VERSION=8.1.0 DUMB_TEST_FFPROBE_VERSION=8.1.0 ;;
  esac
  status=0
  setup_dumb_jellyfin_ffmpeg || status=$?
  [[ "$status" == 100 ]] || fail "$problem bundle was accepted based on package status alone"
done

# No global FFmpeg-type override or application selection is needed by this wrapper.
reset_fixture
export FFMPEG_TYPE=github FFMPEG_VERSION=n7.1 FFMPEG_LICENSE=lgpl
setup_dumb_jellyfin_ffmpeg || fail 'generic FFmpeg overrides prevented independent Intel bundle setup'
[[ "$FFMPEG_TYPE|$FFMPEG_VERSION|$FFMPEG_LICENSE" == 'github|n7.1|lgpl' ]] || fail 'bundle provisioning changed generic FFmpeg overrides'
grep -qxF 'setup_dumb_jellyfin_ffmpeg || exit "$?"' "$repo_root/install/dumb-install.sh" || fail 'fresh installation omitted the Intel bundle'
printf 'PASS: DUMB Intel FFmpeg bundle fresh provisioning, retained-family offline reuse/repair, ARM fallback, signed feed/package failures, and native bundle probes\n'
