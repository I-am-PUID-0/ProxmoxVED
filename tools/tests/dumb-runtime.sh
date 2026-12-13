#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fixture_dir=$(mktemp -d)
trap 'rm -rf "$fixture_dir"' EXIT
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
real_node=$(command -v node) || fail 'Node.js is required to execute the runtime guard'
export STD=""

for wrapper in setup_dumb_nodejs configure_dumb_runtime_profile prepare_dumb_pgadmin_assets prepare_dumb_chaptarr_tools; do
  for script in ct/dumb.sh install/dumb-install.sh; do
    sed -n "/^${wrapper}() (/,/^)/p" "$repo_root/$script" >"$fixture_dir/$(basename "$script").${wrapper}"
    [[ -s "$fixture_dir/$(basename "$script").${wrapper}" ]] || fail "$script has no $wrapper wrapper"
  done
  cmp "$fixture_dir/dumb.sh.${wrapper}" "$fixture_dir/dumb-install.sh.${wrapper}" || fail "$wrapper install/update wrappers differ"
done

# Reproduce a restrictive caller umask before any core/runtime installer runs.
for script in ct/dumb.sh install/dumb-install.sh; do
  awk '/^(_cs_boot=|source )/ { exit } { print }' "$repo_root/$script" >"$fixture_dir/entrypoint"
  (
    umask 0077
    # shellcheck source=/dev/null
    source "$fixture_dir/entrypoint"
    mkdir "$fixture_dir/public-runtime"
    : >"$fixture_dir/public-runtime/main.py"
    [[ "$(stat -c %a "$fixture_dir/public-runtime")" == 755 ]] || fail "$script runtime directories are not service-readable"
    [[ "$(stat -c %a "$fixture_dir/public-runtime/main.py")" == 644 ]] || fail "$script runtime files are not service-readable"
    rm -r "$fixture_dir/public-runtime"
  )
done

# Redirect only profile.d; retain the actual generated runtime PATH and chmod.
profile_wrapper=$(cat "$fixture_dir/dumb.sh.configure_dumb_runtime_profile")
profile_wrapper="${profile_wrapper//\/etc\/profile.d/$fixture_dir/profile.d}"
eval "$profile_wrapper"
mkdir "$fixture_dir/profile.d"
(
  umask 0077
  : >"$fixture_dir/profile.d/dumb.sh"
  [[ "$(stat -c %a "$fixture_dir/profile.d/dumb.sh")" == 600 ]] || fail 'restrictive profile fixture was not reproduced'
  configure_dumb_runtime_profile
  [[ "$(stat -c %a "$fixture_dir/profile.d/dumb.sh")" == 644 ]] || fail 'native runtime profile remains unreadable by service UIDs'
  PATH=/usr/bin:/bin
  # shellcheck source=/dev/null
  source "$fixture_dir/profile.d/dumb.sh"
  [[ "$PATH" == /opt/dumb/venv/bin:/usr/lib/postgresql/16/bin:/usr/local/go/bin:/usr/bin:/bin ]] || fail 'native login profile omitted managed runtime paths'
)
# shellcheck source=/dev/null
source "$fixture_dir/dumb.sh.setup_dumb_nodejs"
msg_error() { printf 'error %s\n' "$*" >>"$fixture_dir/events"; }
msg_warn() { printf 'warn %s\n' "$*" >>"$fixture_dir/events"; }
setup_status=0
setup_nodejs() {
  [[ "${NODE_VERSION:-}" == 24 && "${NODE_MODULE:-}" == corepack,pnpm@^10 ]] || fail 'wrong Node.js or package-manager setup'
  printf 'setup\n' >>"$fixture_dir/events"
  return "$setup_status"
}
corepack() { :; }
pnpm() { :; }
node() {
  [[ "$1" == -e && $# == 2 ]] || fail 'unexpected Node.js guard invocation'
  printf 'node\n' >>"$fixture_dir/events"
  DUMB_TEST_NODE_VERSION="$test_node_version" "$real_node" -e \
    'Object.defineProperty(process.versions, "node", {value: process.env.DUMB_TEST_NODE_VERSION}); eval(process.argv[1]);' "$2"
}
for test_node_version in 24.14.9 24.15.0 24.999.0 25.0.0; do
  : >"$fixture_dir/events"
  status=0
  setup_dumb_nodejs || status=$?
  case "$test_node_version" in
    24.14.9 | 25.0.0) [[ "$status" == 100 ]] || fail "unsupported Node.js $test_node_version accepted" ;;
    *) [[ "$status" == 0 ]] || fail "supported Node.js $test_node_version rejected" ;;
  esac
  grep -qx node "$fixture_dir/events" || fail 'Node.js compatibility guard did not execute'
done
: >"$fixture_dir/events"
setup_status=23
status=0
setup_dumb_nodejs || status=$?
[[ "$status" == 23 ]] || fail 'core Node.js setup failure was not propagated'
! grep -qx node "$fixture_dir/events" || fail 'Node.js guard ran after failed core setup'
setup_status=0
test_node_version=24.15.0
command() {
  if [[ "$1" == -v && "$2" == "$missing_tool" ]]; then return 1; fi
  builtin command "$@"
}
for missing_tool in corepack pnpm; do
  status=0
  setup_dumb_nodejs || status=$?
  [[ "$status" == 100 ]] || fail "missing $missing_tool was accepted"
done
unset -f command

# Redirect only the fixed interpreter boundary; the extracted wrapper itself
# still selects the helper and constructs the real environment and arguments.
pgadmin_wrapper=$(cat "$fixture_dir/dumb.sh.prepare_dumb_pgadmin_assets")
pgadmin_wrapper="${pgadmin_wrapper//\/pgadmin\/venv\/bin\/python/$fixture_dir/pgadmin/venv/bin/python}"
eval "$pgadmin_wrapper"
controller_root="$fixture_dir/controller with spaces"
mkdir -p "$controller_root/scripts" "$fixture_dir/pgadmin/venv/bin"
export DUMB_TEST_EVENTS="$fixture_dir/events" DUMB_TEST_PYTHON_STATUS=0
# A symlink to the existing executable also works when /tmp is noexec.
ln -s "$(command -v bash)" "$fixture_dir/pgadmin/venv/bin/python"
: >"$fixture_dir/events"
prepare_dumb_pgadmin_assets "$controller_root" || fail 'old controller without asset helper was rejected'
! grep -qx python "$fixture_dir/events" || fail 'missing helper invoked pgAdmin interpreter'
cat <<'EOF' >"$controller_root/scripts/prepare_pgadmin_assets.py"
# Fixture interpreted by Bash through the fake Python symlink.
printf 'python\n%s\n%s\n%s\n' "$PYTHONPATH" "$COREPACK_ENABLE_DOWNLOAD_PROMPT" "$0" >>"$DUMB_TEST_EVENTS"
[[ $# == 0 ]] || exit 77
exit "$DUMB_TEST_PYTHON_STATUS"
EOF
: >"$fixture_dir/events"
prepare_dumb_pgadmin_assets "$controller_root" || fail 'asset helper invocation failed'
grep -qxF "$controller_root" "$fixture_dir/events" || fail 'asset helper PYTHONPATH is incorrect'
grep -qx 0 "$fixture_dir/events" || fail 'Corepack download prompt was not disabled'
grep -qxF "$controller_root/scripts/prepare_pgadmin_assets.py" "$fixture_dir/events" || fail 'wrong asset helper script or unquoted path'
export DUMB_TEST_PYTHON_STATUS=29
status=0
prepare_dumb_pgadmin_assets "$controller_root" || status=$?
[[ "$status" == 29 ]] || fail 'asset helper failure was not propagated'
rm "$fixture_dir/pgadmin/venv/bin/python"
: >"$fixture_dir/events"
prepare_dumb_pgadmin_assets "$controller_root" || fail 'absent pgAdmin runtime was rejected'
! grep -qx python "$fixture_dir/events" || fail 'nonexecutable pgAdmin runtime was invoked'

# Exercise the selected controller's standalone tool helper with no live Python,
# packages, services or application directories. The helper path may contain spaces.
# shellcheck source=/dev/null
source "$fixture_dir/dumb.sh.prepare_dumb_chaptarr_tools"
chaptarr_check_status=1
chaptarr_install_status=0
chaptarr_package_status=0
chaptarr_simulate_activated=0
python3() {
  [[ "$1" == "$controller_root/scripts/install_chaptarr_tools.py" ]] || fail 'conversion tools used the wrong selected source or lost path quoting'
  [[ "$2" == --prefix && "$3" == /opt/chaptarr-tools ]] || fail 'conversion tools selected an unexpected shared prefix'
  if [[ $# == 4 && "$4" == --check ]]; then
    printf 'check\n' >>"$fixture_dir/events"
    return "$chaptarr_check_status"
  fi
  [[ $# == 3 ]] || fail 'conversion helper received unexpected arguments'
  printf 'install\n' >>"$fixture_dir/events"
  if [[ "$chaptarr_simulate_activated" == 1 ]]; then
    : >"$fixture_dir/activated-tools"
    : >"$fixture_dir/retained-tool-backup"
  fi
  return "$chaptarr_install_status"
}
apt() {
  [[ "$1" == install && "$2" == -y ]] || fail 'unexpected conversion prerequisite command'
  shift 2
  printf 'apt\n' >>"$fixture_dir/events"
  printf '%s\n' "$@" >>"$fixture_dir/packages"
  return "$chaptarr_package_status"
}
: >"$fixture_dir/events"
prepare_dumb_chaptarr_tools "$controller_root" || fail 'legacy controller without tool helper was rejected'
[[ ! -s "$fixture_dir/events" ]] || fail 'legacy controller installed optional conversion prerequisites'
: >"$controller_root/scripts/install_chaptarr_tools.py"
: >"$fixture_dir/events"
: >"$fixture_dir/packages"
prepare_dumb_chaptarr_tools "$controller_root" || fail 'selected conversion tool helper failed'
[[ "$(cat "$fixture_dir/events")" == $'check\napt\ninstall' ]] || fail 'conversion repair did not check before provisioning and install'
for package in php-cli php-mbstring php-xml php-curl php-zip ffmpeg build-essential cmake ninja-build; do
  grep -qxF "$package" "$fixture_dir/packages" || fail "conversion tools omitted prerequisite $package"
done
! grep -Eq '^(apache2|nginx|php-fpm)$' "$fixture_dir/packages" || fail 'conversion tools installed an HTTP server'
chaptarr_check_status=0
: >"$fixture_dir/events"
: >"$fixture_dir/packages"
prepare_dumb_chaptarr_tools "$controller_root" || fail 'healthy conversion tools were rejected'
[[ "$(cat "$fixture_dir/events")" == check && ! -s "$fixture_dir/packages" ]] || fail 'healthy conversion tools caused package or binary changes'
chaptarr_check_status=1
chaptarr_package_status=33
: >"$fixture_dir/events"
status=0
prepare_dumb_chaptarr_tools "$controller_root" || status=$?
[[ "$status" == 33 ]] || fail 'conversion prerequisite failure was ignored'
! grep -qx install "$fixture_dir/events" || fail 'conversion tool build continued after prerequisite failure'
chaptarr_package_status=0
chaptarr_install_status=29
chaptarr_simulate_activated=1
status=0
prepare_dumb_chaptarr_tools "$controller_root" || status=$?
[[ "$status" == 29 ]] || fail 'conversion helper failure was ignored'
[[ -e "$fixture_dir/activated-tools" && -e "$fixture_dir/retained-tool-backup" ]] || fail 'conversion error handling removed an activated bundle or its recovery material'
unset -f python3 apt
# Fresh installs must prepare the tools from their selected controller checkout.
grep -qxF 'prepare_dumb_chaptarr_tools /opt/dumb || exit "$?"' "$repo_root/install/dumb-install.sh" || fail 'fresh install omitted selected-controller conversion tooling'

nonfree_status=0
get_os_info() {
  [[ "$1" == codename ]] || fail 'unexpected native repository OS query'
  printf 'trixie\n'
}
_add_debian_nonfree() {
  [[ "$1" == trixie ]] || fail 'non-free repository uses the wrong Debian release'
  printf 'nonfree %s\n' "$1" >>"$fixture_dir/events"
  return "$nonfree_status"
}
apt() {
  [[ "$1" == install && "$2" == -y ]] || fail 'unexpected apt command'
  shift 2
  if [[ " $* " == *' unrar '* ]]; then
    grep -qxF 'nonfree trixie' "$fixture_dir/events" || fail 'UnRAR installation preceded non-free repository setup'
  fi
  printf '%s\n' "$@" >>"$fixture_dir/packages"
}
for script in ct/dumb.sh install/dumb-install.sh; do
  : >"$fixture_dir/events"
  : >"$fixture_dir/packages"
  # Execute the actual multiline package commands, plus the installer's
  # PostgreSQL package command. Skip the independent GPU failure handler.
  awk '
    /^prepare_dumb_chaptarr_tools\(\) \(/ { conversion_wrapper=1 }
    conversion_wrapper && /^\)/ { conversion_wrapper=0; next }
    conversion_wrapper { next }
    /^[[:space:]]*_add_debian_nonfree / { print }
    /^[[:space:]]*\$STD apt install -y/ && !/\|\|/ { capture=1 }
    capture { print; if ($0 !~ /\\[[:space:]]*$/) capture=0 }
  ' "$repo_root/$script" >"$fixture_dir/apt-commands"
  [[ -s "$fixture_dir/apt-commands" ]] || fail "$script has no dependency installation"
  # shellcheck source=/dev/null
  source "$fixture_dir/apt-commands"
  for package in gpgv libvips-dev postgresql-16-pgvector par2 unrar 7zip; do
    grep -qxF "$package" "$fixture_dir/packages" || fail "$script does not install $package"
  done
  # Enabling a repository must fail before any packages or controller state
  # change, including when Bash evaluates the extracted source conditionally.
  : >"$fixture_dir/packages"
  nonfree_status=37
  status=0
  (
    # shellcheck source=/dev/null
    source "$fixture_dir/apt-commands"
  ) || status=$?
  [[ "$status" == 37 ]] || fail "$script ignored a non-free repository failure"
  [[ ! -s "$fixture_dir/packages" ]] || fail "$script installed packages after repository failure"
  nonfree_status=0
done

# Evaluate the reconciliation segment on the no-controller-update path. Stop
# extraction at the update gate even when the package block moves behind it.
awk '
  /^[[:space:]]*if \(\(update_available\)\); then/ { exit }
  /^[[:space:]]*msg_info "Reconciling DUMB System Dependencies"/ { capture=1 }
  capture { print }
' "$repo_root/ct/dumb.sh" >"$fixture_dir/same-head"
[[ -s "$fixture_dir/same-head" ]] || fail 'native dependencies are gated on a controller update'
msg_info() { :; }
msg_ok() { :; }
prepare_dumb_pgadmin_assets() { printf 'assets %s\n' "$1" >>"$fixture_dir/events"; }
ffmpeg_bundle_status=0
setup_dumb_jellyfin_ffmpeg() {
  printf 'intel-ffmpeg\n' >>"$fixture_dir/events"
  return "$ffmpeg_bundle_status"
}
chaptarr_same_head_status=0
prepare_dumb_chaptarr_tools() {
  printf 'chaptarr-tools %s\n' "$1" >>"$fixture_dir/events"
  return "$chaptarr_same_head_status"
}
export update_available=0
test_node_version=24.15.0
: >"$fixture_dir/events"
: >"$fixture_dir/packages"
# shellcheck source=/dev/null
source "$fixture_dir/same-head"
grep -qx node "$fixture_dir/events" || fail 'same-head update did not reconcile Node.js'
grep -qx intel-ffmpeg "$fixture_dir/events" || fail 'same-head update did not reconcile the Intel FFmpeg bundle'
grep -qxF 'assets /opt/dumb' "$fixture_dir/events" || fail 'same-head update did not reconcile pgAdmin assets'
grep -qxF 'chaptarr-tools /opt/dumb' "$fixture_dir/events" || fail 'same-head update did not reconcile conversion tools'
grep -qxF 'nonfree trixie' "$fixture_dir/events" || fail 'same-head update did not prepare non-free download tools'
for package in gpgv libvips-dev postgresql-16-pgvector par2 unrar 7zip; do
  grep -qxF "$package" "$fixture_dir/packages" || fail "same-head update did not repair $package"
done

# Bundle provisioning errors must stop before assets, controller activation or
# application runtime work, including Bash's caller-tested subshell context.
ffmpeg_bundle_status=43
: >"$fixture_dir/events"
status=0
(
  # shellcheck source=/dev/null
  source "$fixture_dir/same-head"
  printf 'complete\n' >>"$fixture_dir/events"
) || status=$?
[[ "$status" == 43 ]] || fail 'same-head Intel bundle failure was ignored'
! grep -Eq '^(assets |chaptarr-tools |complete$)' "$fixture_dir/events" || fail 'native update continued after Intel bundle failure'
ffmpeg_bundle_status=0

# Conversion prerequisite failure must stop even in a caller-tested subshell.
chaptarr_same_head_status=41
: >"$fixture_dir/events"
status=0
(
  # shellcheck source=/dev/null
  source "$fixture_dir/same-head"
  printf 'complete\n' >>"$fixture_dir/events"
) || status=$?
[[ "$status" == 41 ]] || fail 'same-head conversion failure was ignored'
! grep -qx complete "$fixture_dir/events" || fail 'same-head update continued after conversion failure'
chaptarr_same_head_status=0

# Keep Bash's original conditional-subshell context: set -e alone is disabled
# there. A failed candidate operation must explicitly stop before activation.
awk '
  /^    if ! \(/ { capture=1; next }
  capture && /^    \); then/ { exit }
  capture { print }
' "$repo_root/ct/dumb.sh" >"$fixture_dir/candidate"
[[ -s "$fixture_dir/candidate" ]] || fail 'controller candidate validation was not found'
export STD=candidate_command
export candidate_dir="$fixture_dir/candidate-source" controller_branch=""
candidate_failure=""
fetch_and_deploy_gh_release() {
  [[ "$candidate_failure" != fetch ]] || return 31
  mkdir -p "$candidate_dir/utils"
  for file in main.py healthcheck.py utils/dumb_config.json utils/dumb_config_schema.json; do
    [[ "$candidate_failure" != "missing:$file" ]] || continue
    printf 'fixture\n' >"$candidate_dir/$file"
  done
  if [[ "$candidate_failure" == legacy ]]; then
    printf '[tool.poetry.dependencies]\n' >"$candidate_dir/pyproject.toml"
  else
    printf '"backports.zstd" = "*"\n' >"$candidate_dir/pyproject.toml"
  fi
}
candidate_command() {
  local operation=""
  case "$1" in
    uv)
      if [[ "$2" == venv ]]; then operation=venv; else operation=poetry-bootstrap; fi
      ;;
    env)
      [[ " $* " == *' POETRY_INSTALLER_PARALLEL=false '* ]] || fail 'candidate Poetry installation is not serial'
      operation=poetry-install
      ;;
    */python)
      case "$3" in
        pip) operation=pip-check ;;
        compileall) operation=compile ;;
        *backports*) operation=codec ;;
        *fastapi*) operation=imports ;;
        *) fail 'unexpected candidate Python command' ;;
      esac
      ;;
    /opt/poetry/bin/poetry) operation=poetry-check ;;
    *) fail 'unexpected candidate executable' ;;
  esac
  printf '%s\n' "$operation" >>"$fixture_dir/events"
  [[ "$candidate_failure" != "$operation" ]] || return 31
}
prepare_dumb_pgadmin_assets() {
  printf 'assets\n' >>"$fixture_dir/events"
  [[ "$1" == "$candidate_dir" ]] || fail 'candidate assets used deployed controller source'
  [[ "$candidate_failure" != assets ]] || return 31
}
prepare_dumb_chaptarr_tools() {
  printf 'chaptarr-tools\n' >>"$fixture_dir/events"
  [[ "$1" == "$candidate_dir" ]] || fail 'candidate conversion tools used deployed controller source'
  [[ "$candidate_failure" != chaptarr-tools ]] || return 31
}
for candidate_failure in success legacy fetch venv poetry-bootstrap poetry-install pip-check codec poetry-check compile imports assets chaptarr-tools missing:main.py missing:healthcheck.py missing:utils/dumb_config.json missing:utils/dumb_config_schema.json; do
  rm -rf "$candidate_dir"
  : >"$fixture_dir/events"
  status=0
  (
    # shellcheck source=/dev/null
    source "$fixture_dir/candidate"
    printf 'complete\n' >>"$fixture_dir/events"
  ) || status=$?
  if [[ "$candidate_failure" == success || "$candidate_failure" == legacy ]]; then
    [[ "$status" == 0 ]] || fail 'valid controller candidate failed'
    if [[ "$candidate_failure" == legacy ]]; then
      ! grep -qx codec "$fixture_dir/events" || fail 'old controller was required to import a new codec dependency'
    else
      grep -qx codec "$fixture_dir/events" || fail 'candidate codec smoke was not executed'
    fi
    grep -qx assets "$fixture_dir/events" || fail 'candidate assets were not prepared'
    grep -qx chaptarr-tools "$fixture_dir/events" || fail 'candidate conversion tools were not prepared'
    grep -qx complete "$fixture_dir/events" || fail 'valid candidate did not finish'
  else
    [[ "$status" != 0 ]] || fail "failed $candidate_failure candidate was accepted"
    ! grep -qx complete "$fixture_dir/events" || fail "candidate continued after $candidate_failure failure"
  fi
done
# A conversion helper may have activated its bundle before reporting backup
# cleanup failure. Native controller rollback must not stop the old controller
# or delete that independent bundle/recovery material before activation.
sed -n '/^  rollback_dumb_update() {/,/^  }/p' "$repo_root/ct/dumb.sh" >"$fixture_dir/rollback-controller"
# shellcheck source=/dev/null
source "$fixture_dir/rollback-controller"
activated=0
marker_created=0
candidate_dir="$fixture_dir/failed-controller-candidate"
mkdir "$candidate_dir"
restore_backup() { printf 'restore-controller-marker\n' >>"$fixture_dir/events"; }
systemctl() { fail 'pre-activation controller rollback attempted a service operation'; }
: >"$fixture_dir/events"
status=0
(rollback_dumb_update 'injected conversion backup-cleanup failure') || status=$?
[[ "$status" == 1 ]] || fail 'failed conversion candidate incorrectly reported native update success'
[[ ! -e "$candidate_dir" ]] || fail 'failed controller candidate was not removed'
[[ -e "$fixture_dir/activated-tools" && -e "$fixture_dir/retained-tool-backup" ]] || fail 'controller rollback changed independent conversion tools or their recovery material'
grep -qx restore-controller-marker "$fixture_dir/events" || fail 'controller update marker was not restored'
printf 'PASS: DUMB service-readable runtime/profile permissions, Node.js bounds, pgAdmin assets, install/same-head dependencies, non-free download tools, selected-controller conversion tooling, and candidate failure preservation\n'
