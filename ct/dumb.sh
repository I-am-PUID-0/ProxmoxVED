#!/usr/bin/env bash
# Shared runtime code must be readable by service UIDs; private state uses explicit modes.
umask 0022
# Engine comes from community-scripts/core; this repo only ships the scripts.
# A local core checkout wins (COMMUNITY_SCRIPTS_CORE_DIR, else a sibling ../core),
# so a fork or branch of core can be tested without editing this file.
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")

# Copyright (c) 2021-2026 community-scripts ORG
# Author: I-am-PUID-0
# License: MIT | https://github.com/community-scripts/ProxmoxVED/raw/main/LICENSE
# Source: https://github.com/I-am-PUID-0/DUMB

APP="DUMB"
var_tags="${var_tags:-media;arr;debrid;usenet}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"
var_fuse="${var_fuse:-yes}"
var_gpu="${var_gpu:-yes}"
export var_dumb_branch="${var_dumb_branch:-latest}"

header_info "$APP"
variables
color
catch_errors

# Keep this wrapper identical in ct/dumb.sh and install/dumb-install.sh.
# The subshell limits the probe override to DUMB's .NET setup only.
setup_dumb_dotnet() (
  local -A dumb_verified_repos=()
  local distro_id distro_version distro_codename repo_url

  verify_repo_available() {
    local repo_url="$1" suite="$2" cache_key="$1|$2"
    [[ "${dumb_verified_repos[$cache_key]:-}" == "yes" ]] && return 0
    if curl -fsSL --retry 2 --retry-connrefused --max-time 15 --connect-timeout 5 \
      "${repo_url}/dists/${suite}/Release" >/dev/null; then
      dumb_verified_repos[$cache_key]="yes"
      return 0
    fi
    return 1
  }

  distro_id=$(get_os_info id)
  distro_version=$(get_os_info version_id)
  distro_codename=$(get_os_info codename)
  if [[ "$distro_id" == "debian" ]]; then
    repo_url="https://packages.microsoft.com/${distro_id}/${distro_version}/prod"
    # Core removes existing sources before its probe. Check first and reuse
    # this success within this invocation, preserving sources on probe failure.
    if ! verify_repo_available "$repo_url" "$distro_codename"; then
      msg_error "Unable to reach the Microsoft .NET feed for ${distro_id} ${distro_version} (${distro_codename}); existing repository configuration was preserved"
      return 100
    fi
  fi

  DOTNET_VERSION="10" DOTNET_TYPE="sdk" setup_dotnet
)

# Keep this wrapper identical in ct/dumb.sh and install/dumb-install.sh.
# Core's Gen9+ group also contains newer UHD/Iris GPUs. Install both supported
# OpenCL families for that selected Intel stack instead of guessing its generation.
setup_dumb_hwaccel() (
  local dumb_opencl_probe=no dumb_legacy_preflight=no dumb_opencl_metadata_dir=""

  _dumb_preflight_legacy_opencl_release() {
    local repository="$1" tag="$2" metadata
    shift 2
    if [[ -z "$dumb_opencl_metadata_dir" ]]; then
      dumb_opencl_metadata_dir=$(mktemp -d) || return 100
      trap 'rm -rf -- "$dumb_opencl_metadata_dir"' EXIT
    fi
    metadata="$dumb_opencl_metadata_dir/${repository##*/}.json"
    if ! _forge_release_json github "$repository" "$tag" "" "$metadata" ||
      ! jq -e --arg tag "$tag" --arg repository "$repository" --args \
        '. as $release | .tag_name == $tag and
         all($ARGS.positional[]; . as $name |
           any($release.assets[]?; .name == $name and
             .browser_download_url == ("https://github.com/" + $repository +
               "/releases/download/" + $tag + "/" + $name)))' "$@" <"$metadata" >/dev/null; then
      msg_error "Required Intel legacy release assets are unavailable; Intel driver update stopped"
      return 100
    fi
  }

  _dumb_install_legacy_opencl_package() {
    local package="$1" version="$2" repository="$3" tag="$4" asset="$5"
    local installed
    installed=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$package" 2>/dev/null) || installed=""
    [[ "$installed" == "installed $version" ]] && return 0

    # Core's binary helper can fall back to another .deb. Check every required
    # exact asset before installing the first missing compatibility package.
    if [[ "$dumb_legacy_preflight" != yes ]]; then
      _dumb_preflight_legacy_opencl_release "intel/intel-graphics-compiler" "igc-1.0.17537.24" \
        "intel-igc-core_1.0.17537.24_amd64.deb" \
        "intel-igc-opencl_1.0.17537.24_amd64.deb" || return "$?"
      _dumb_preflight_legacy_opencl_release "intel/compute-runtime" "24.35.30872.36" \
        "intel-opencl-icd-legacy1_24.35.30872.36_amd64.deb" || return "$?"
      dumb_legacy_preflight=yes
    fi

    # Separate markers from core's IGC2 packages. A DUMB version override must
    # never replace the explicitly compatible Intel legacy release.
    FORCE_UPDATE=1 var_appversion="" fetch_and_deploy_gh_release "${package}-dumb-legacy" \
      "$repository" "binary" "$tag" "" "$asset" || {
      msg_error "Could not install $package $version; Intel driver update stopped before the current runtime was changed"
      return 100
    }
    installed=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$package" 2>/dev/null) || installed=""
    if [[ "$installed" != "installed $version" ]]; then
      msg_error "$package $version was not installed; Intel driver update stopped before the current runtime was changed"
      return 100
    fi
  }

  _dumb_prepare_legacy_opencl() {
    [[ "$1" == "debian" && ("$2" == "trixie" || "$2" == "sid") ]] || return 0
    if [[ "$(dpkg --print-architecture)" != "amd64" ]]; then
      msg_warn "Intel legacy OpenCL packages are only available for amd64; OpenCL tone mapping was not verified"
      return 0
    fi

    $STD apt install -y ocl-icd-libopencl1 clinfo || {
      msg_error "Could not prepare Intel OpenCL dependencies; Intel driver update stopped"
      return 100
    }
    # Intel maintains Gen8/9/11 support in the 24.35 legacy family. These
    # compatible releases also ship together in Jellyfin's official image.
    # https://github.com/intel/compute-runtime/blob/master/documentation/LEGACY_PLATFORMS.md
    _dumb_install_legacy_opencl_package "intel-igc-core" "1.0.17537.24" \
      "intel/intel-graphics-compiler" "igc-1.0.17537.24" \
      "intel-igc-core_1.0.17537.24_amd64.deb" || return "$?"
    _dumb_install_legacy_opencl_package "intel-igc-opencl" "1.0.17537.24" \
      "intel/intel-graphics-compiler" "igc-1.0.17537.24" \
      "intel-igc-opencl_1.0.17537.24_amd64.deb" || return "$?"
    _dumb_install_legacy_opencl_package "intel-opencl-icd-legacy1" "24.35.30872.36" \
      "intel/compute-runtime" "24.35.30872.36" \
      "intel-opencl-icd-legacy1_24.35.30872.36_amd64.deb" || return "$?"
    dumb_opencl_probe=yes
  }

  _dumb_probe_intel_opencl() {
    local platforms
    if platforms=$(timeout 20 clinfo -l 2>&1) &&
      awk '/^Platform #[0-9]+:/ { intel = tolower($0) ~ /intel.*graphics/ }
           intel && /Device #[0-9]+:/ { found = 1 }
           END { exit !found }' <<<"$platforms"; then
      msg_ok "Intel OpenCL GPU detected; HDR tone mapping still needs a Jellyfin playback test"
    else
      msg_warn "Intel OpenCL did not enumerate a GPU. QSV/VAAPI may still work; leave OpenCL tone mapping disabled until clinfo -l detects the passed-through Intel GPU"
    fi
  }

  # Scope the override to the selected core handler and this invocation. Disabled
  # passthrough, other vendors and the separate Gen6-8 handler keep core behavior.
  if ! declare -F _setup_intel_modern >/dev/null || ! declare -F _forge_release_json >/dev/null; then
    msg_error "The shared GPU helper has changed; Intel compatibility setup could not be verified"
    return 100
  fi
  eval "$(declare -f _setup_intel_modern | sed '1s/_setup_intel_modern/_dumb_core_setup_intel_modern/')"
  _setup_intel_modern() {
    _dumb_prepare_legacy_opencl "$@" || exit "$?"
    _dumb_core_setup_intel_modern "$@" || return "$?"
    if [[ "$dumb_opencl_probe" == yes ]]; then
      _dumb_probe_intel_opencl
    fi
  }

  setup_hwaccel "$@"
)

# Keep this wrapper identical in ct/dumb.sh and install/dumb-install.sh.
# Silo needs Intel media drivers independently of selecting the Jellyfin server.
setup_dumb_jellyfin_ffmpeg() (
  local bundle=/usr/lib/jellyfin-ffmpeg package=jellyfin-ffmpeg8 candidate
  local architecture distro_id distro_codename
  architecture=$(dpkg --print-architecture) || return "$?"
  [[ "$architecture" == amd64 ]] || return 0

  _dumb_jellyfin_ffmpeg_ready() {
    local ffmpeg_version ffprobe_version
    [[ -x "$bundle/ffmpeg" && -x "$bundle/ffprobe" && -s "$bundle/lib/dri/iHD_drv_video.so" ]] || return 1
    ffmpeg_version=$("$bundle/ffmpeg" -version 2>/dev/null) || return 1
    ffprobe_version=$("$bundle/ffprobe" -version 2>/dev/null) || return 1
    [[ "$ffmpeg_version" == ffmpeg\ version\ * && "$ffprobe_version" == ffprobe\ version\ * ]] || return 1
    ffmpeg_version=${ffmpeg_version#ffmpeg version }
    ffmpeg_version=${ffmpeg_version%%[[:space:]]*}
    ffprobe_version=${ffprobe_version#ffprobe version }
    ffprobe_version=${ffprobe_version%%[[:space:]]*}
    [[ "$ffmpeg_version" == [78].*-Jellyfin* && "$ffprobe_version" == "$ffmpeg_version" ]]
  }

  # Preserve an already working family (including retained Jellyfin 7.x) offline.
  _dumb_jellyfin_ffmpeg_ready && return 0
  for candidate in jellyfin-ffmpeg8 jellyfin-ffmpeg7; do
    if [[ "$(dpkg-query -W -f='${db:Status-Status}' "$candidate" 2>/dev/null)" == installed ]]; then
      package="$candidate"
      break
    fi
  done
  distro_id=$(get_os_info id) || return "$?"
  distro_codename=$(get_os_info codename) || return "$?"
  setup_deb822_repo \
    "jellyfin" \
    "https://repo.jellyfin.org/jellyfin_team.gpg.key" \
    "https://repo.jellyfin.org/$distro_id" \
    "$distro_codename" "main" "amd64" || return "$?"
  # Never remove a retained media server/package to replace its FFmpeg family.
  $STD apt install -y --no-install-recommends --no-remove --reinstall "$package" || return "$?"
  if ! _dumb_jellyfin_ffmpeg_ready; then
    msg_error "Jellyfin FFmpeg, ffprobe or the bundled Intel iHD driver is unavailable; native runtime reconciliation stopped"
    return 100
  fi
)

# Keep these wrappers identical in ct/dumb.sh and install/dumb-install.sh.
setup_dumb_nodejs() (
  NODE_VERSION="24" NODE_MODULE="corepack,pnpm@^10" setup_nodejs || return "$?"
  if ! node -e 'const match = /^24\.(\d+)\.\d+$/.exec(process.versions.node); if (!match || Number(match[1]) < 15) process.exit(1);'; then
    msg_error "DUMB requires Node.js >=24.15.0 <25; native runtime reconciliation stopped"
    return 100
  fi
  if ! command -v corepack >/dev/null || ! command -v pnpm >/dev/null; then
    msg_error "DUMB requires Corepack and pnpm; native runtime reconciliation stopped"
    return 100
  fi
)

configure_dumb_runtime_profile() (
  cat <<'EOF' >/etc/profile.d/dumb.sh
export PATH="/opt/dumb/venv/bin:/usr/lib/postgresql/16/bin:/usr/local/go/bin:$PATH"
EOF
  chmod 0644 /etc/profile.d/dumb.sh
)

prepare_dumb_pgadmin_assets() (
  local controller_root="$1"
  # Older controller releases predate signed asset preparation.
  [[ -f "$controller_root/scripts/prepare_pgadmin_assets.py" ]] || return 0
  [[ -x /pgadmin/venv/bin/python ]] || return 0
  $STD env COREPACK_ENABLE_DOWNLOAD_PROMPT=0 PYTHONPATH="$controller_root" \
    /pgadmin/venv/bin/python "$controller_root/scripts/prepare_pgadmin_assets.py"
)

# Keep this wrapper identical in ct/dumb.sh and install/dumb-install.sh.
prepare_dumb_chaptarr_tools() (
  local controller_root="$1"
  # Older controllers do not include the optional conversion tool contract.
  [[ -f "$controller_root/scripts/install_chaptarr_tools.py" ]] || return 0
  if $STD python3 "$controller_root/scripts/install_chaptarr_tools.py" --prefix /opt/chaptarr-tools --check; then
    return 0
  fi
  # CLI-only PHP: never install or enable an HTTP server for audiobook tools.
  $STD apt install -y \
    php-cli \
    php-mbstring \
    php-xml \
    php-curl \
    php-zip \
    ffmpeg \
    build-essential \
    cmake \
    ninja-build || return "$?"
  $STD python3 "$controller_root/scripts/install_chaptarr_tools.py" --prefix /opt/chaptarr-tools
)

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local backup_dir="/opt/dumb-update-backup"
  local candidate_dir="/opt/dumb.candidate"
  local controller_source_file="/etc/dumb/controller-source"
  local controller_source="release"
  local controller_branch=""
  local source_changed=0
  local update_available=0
  local update_check_status=0
  local marker_created=0
  local activated=0
  local ready=0
  BACKUP_DIR="$backup_dir"
  export BACKUP_DIR

  configure_native_supervision() {
    install -d -m 0755 /etc/systemd/logind.conf.d
    cat <<'EOF' >/etc/systemd/logind.conf.d/dumb.conf
[Login]
# DUMB-managed services run as the configured PUID, which is normally a
# regular login UID. Keep systemd-logind from deleting PostgreSQL POSIX shared
# memory when a transient setup session for that UID ends.
RemoveIPC=no
EOF
    systemctl reload systemd-logind
    local unit unit_path dropin_dir
    for unit in plexmediaserver.service jellyfin.service; do
      unit_path="/etc/systemd/system/${unit}"
      if [[ -L "$unit_path" && "$(readlink "$unit_path")" == "/dev/null" ]]; then
        rm -f "$unit_path"
      fi
      dropin_dir="/etc/systemd/system/${unit}.d"
      install -d -m 0755 "$dropin_dir"
      cat <<'EOF' >"${dropin_dir}/dumb-native-supervision.conf"
[Unit]
# Package maintainer scripts may enable or start this unit. Keep the
# package-owned supervisor inactive because DUMB launches the binary directly.
ConditionPathExists=/run/dumb-allow-package-services
EOF
    done
    systemctl daemon-reload
    systemctl disable --now -q \
      plexmediaserver.service \
      jellyfin.service \
      postgresql.service 2>/dev/null || true
    for unit in postgresql.service 'postgresql@.service'; do
      ln -sfn /dev/null "/etc/systemd/system/${unit}"
    done
    systemctl daemon-reload
  }

  reconcile_pgadmin_runtime() {
    local passlib_pwd
    if [[ ! -x /pgadmin/venv/bin/python ]]; then
      return
    fi
    passlib_pwd=$(find /pgadmin/venv/lib -path '*/site-packages/passlib/pwd.py' -type f -print -quit)
    if [[ -z "$passlib_pwd" ]]; then
      msg_error "The pgAdmin Passlib runtime was not found"
      exit 1
    fi
    if grep -qxF 'import pkg_resources' "$passlib_pwd"; then
      sed -i \
        -e 's/^import pkg_resources$/from importlib import resources/' \
        -e 's/return pkg_resources\.resource_stream(package, subpath)/return resources.files(package).joinpath(subpath).open("rb")/' \
        "$passlib_pwd"
    fi
    if grep -qF 'pkg_resources' "$passlib_pwd"; then
      msg_error "Failed to apply the pgAdmin Passlib compatibility fix"
      exit 1
    fi
    $STD /pgadmin/venv/bin/python -c 'from passlib.pwd import genword; assert genword(entropy=12)'
  }

  reconcile_zurg_support_files() {
    local source_dir="/tmp/dumb-zurg-support"
    if [[ -s /zurg/config.yml && -s /zurg/plex_update.sh ]]; then
      return
    fi

    CLEAN_INSTALL=1 fetch_and_deploy_gh_branch "dumb-zurg-support" "debridmediamanager/zurg-public" "main" "$source_dir"
    if [[ ! -s "$source_dir/config.yml" || ! -s "$source_dir/scripts/plex_update.sh" ]]; then
      msg_error "The Zurg support files were not found in the downloaded source"
      exit 1
    fi

    install -d -m 0755 /zurg
    if [[ ! -s /zurg/config.yml ]]; then
      install -m 0644 "$source_dir/config.yml" /zurg/config.yml
      sed -i 's/^on_library_update: sh plex_update.sh.*$/# &/' /zurg/config.yml
    fi
    if [[ ! -s /zurg/plex_update.sh ]]; then
      install -m 0755 "$source_dir/scripts/plex_update.sh" /zurg/plex_update.sh
    fi
    rm -rf "$source_dir"
  }

  resolve_controller_source() {
    local requested="${1:-latest}"
    case "${requested,,}" in
      "" | latest | release | stable)
        controller_source="release"
        controller_branch=""
        ;;
      *)
        controller_branch="${requested#branch:}"
        ensure_dependencies git
        if ! git check-ref-format --branch "$controller_branch" >/dev/null 2>&1; then
          msg_error "Invalid DUMB controller branch: ${controller_branch}"
          return 1
        fi
        controller_source="branch:${controller_branch}"
        ;;
    esac
  }

  persist_controller_source() {
    install -d -m 0755 /etc/dumb
    cat <<EOF >"$controller_source_file"
${controller_source}
EOF
    chmod 0644 "$controller_source_file"
  }

  rollback_dumb_update() {
    local reason="$1"
    msg_warn "$reason"
    rm -rf "$candidate_dir"

    if ((activated)); then
      systemctl stop dumb 2>/dev/null || true
    fi
    restore_backup
    ((marker_created)) && rm -f /root/.dumb

    if ((activated)); then
      msg_info "Starting previous DUMB controller"
      if ! systemctl start dumb; then
        msg_error "Rollback restored the previous files but DUMB did not start"
        exit 1
      fi
      ready=0
      for _ in {1..90}; do
        if ! systemctl is-active --quiet dumb; then
          break
        fi
        if curl -fsS http://127.0.0.1:8000/health 2>/dev/null | jq -e '.status == "healthy"' >/dev/null; then
          ready=1
          break
        fi
        sleep 2
      done
      if ((ready)); then
        msg_ok "Rolled back to the previous DUMB controller"
      else
        msg_error "Rollback restored the previous files but health verification failed"
      fi
    else
      msg_ok "Kept the running DUMB controller unchanged"
    fi
    exit 1
  }

  if [[ ! -d /opt/dumb ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Reconciling DUMB Native Runtime Profile"
  configure_dumb_runtime_profile
  msg_ok "Reconciled DUMB Native Runtime Profile"

  msg_info "Reconciling DUMB Native Service Supervision"
  configure_native_supervision
  msg_ok "Reconciled DUMB Native Service Supervision"

  msg_info "Reconciling pgAdmin Runtime"
  reconcile_pgadmin_runtime
  msg_ok "Reconciled pgAdmin Runtime"

  msg_info "Reconciling Zurg Support Files"
  reconcile_zurg_support_files
  msg_ok "Reconciled Zurg Support Files"

  if [[ -f "$backup_dir/.manifest" ]]; then
    msg_warn "Recovering an interrupted DUMB controller update"
    if grep -qxF /opt/dumb "$backup_dir/.manifest"; then
      systemctl stop dumb 2>/dev/null || true
      restore_backup
      systemctl start dumb
    else
      restore_backup
    fi
    rm -rf "$candidate_dir"
    msg_ok "Recovered the previous DUMB controller state"
  fi

  local configured_source="release"
  if [[ -f "$controller_source_file" ]]; then
    IFS= read -r configured_source <"$controller_source_file" || configured_source="release"
  fi
  if ! resolve_controller_source "$configured_source"; then
    exit 1
  fi
  configured_source="$controller_source"

  if [[ -v DUMB_CONTROLLER_BRANCH ]]; then
    if ! resolve_controller_source "$DUMB_CONTROLLER_BRANCH"; then
      exit 1
    fi
  fi
  [[ "$controller_source" != "$configured_source" ]] && source_changed=1

  if [[ -n "$controller_branch" ]]; then
    if check_for_gh_branch "dumb" "I-am-PUID-0/DUMB" "$controller_branch"; then
      update_available=1
    else
      update_check_status=$?
    fi
  elif check_for_gh_release "dumb" "I-am-PUID-0/DUMB"; then
    update_available=1
  else
    update_check_status=$?
  fi

  if ((update_check_status != 0 && update_check_status != 1)); then
    exit 1
  fi
  ((source_changed)) && update_available=1

  # Helper fixes must also repair an installation already on its selected head.
  msg_info "Reconciling DUMB System Dependencies"
  # SABnzbd needs official UnRAR even when GPU/non-free driver setup is disabled.
  _add_debian_nonfree "$(get_os_info codename)" || exit "$?"
  $STD apt install -y \
    build-essential \
    pkg-config \
    libxml2-utils \
    libffi-dev \
    libpq-dev \
    libfuse-dev \
    libfuse3-dev \
    fuse3 \
    mesa-va-drivers \
    mesa-vulkan-drivers \
    vainfo \
    libcairo2-dev \
    libpango1.0-dev \
    libjpeg-dev \
    libgif-dev \
    libpixman-1-dev \
    librsvg2-dev \
    libvips-dev \
    gpgv \
    par2 \
    unrar \
    7zip \
    python3-dev \
    python3-venv \
    postgresql-server-dev-16 \
    postgresql-contrib-16 \
    postgresql-16-pgvector \
    pgagent
  msg_ok "Reconciled DUMB System Dependencies"
  setup_dumb_nodejs
  setup_dumb_jellyfin_ffmpeg || exit "$?"
  if ((!update_available)); then
    prepare_dumb_pgadmin_assets /opt/dumb
    prepare_dumb_chaptarr_tools /opt/dumb || exit "$?"
  fi

  if ((update_available)); then
    # Reuse core GPU selection and preserve Intel legacy OpenCL during updates.
    ENABLE_GPU="${ENABLE_GPU:-yes}" setup_dumb_hwaccel
    setup_ffmpeg
    setup_go
    setup_dumb_dotnet
    UV_PYTHON_INSTALL_DIR="/opt/dumb-python" PYTHON_VERSION="3.11" setup_uv

    UV_PYTHON_INSTALL_DIR="/opt/dumb-python" PYTHON_VERSION="3.12" setup_uv
    msg_info "Reconciling DUMB Python Runtime Links"
    local python_311 python_312
    python_311=$(find /opt/dumb-python -path '*/bin/python3.11' -type f -print -quit)
    python_312=$(find /opt/dumb-python -path '*/bin/python3.12' -type f -print -quit)
    if [[ -z "$python_311" || -z "$python_312" ]]; then
      msg_error "Required DUMB Python runtimes were not found"
      exit 1
    fi
    ln -sfn "$python_311" /usr/local/bin/python3.11
    ln -sfn "$python_312" /usr/local/bin/python3.12
    msg_ok "Reconciled DUMB Python Runtime Links"

    if [[ ! -e /root/.dumb ]]; then
      touch /root/.dumb
      marker_created=1
    fi
    create_backup /root/.dumb

    rm -rf "$candidate_dir"
    if ! (
      set -e
      if [[ -n "$controller_branch" ]]; then
        CLEAN_INSTALL=1 fetch_and_deploy_gh_branch "dumb" "I-am-PUID-0/DUMB" "$controller_branch" "$candidate_dir" || exit "$?"
      else
        CLEAN_INSTALL=1 fetch_and_deploy_gh_release "dumb" "I-am-PUID-0/DUMB" "tarball" "latest" "$candidate_dir" || exit "$?"
      fi

      $STD uv venv --seed --python 3.11 "$candidate_dir/venv" || exit "$?"
      if [[ ! -x /opt/poetry/bin/poetry ]]; then
        $STD uv venv --seed --python 3.11 /opt/poetry || exit "$?"
      fi
      $STD uv pip install --python /opt/poetry/bin/python --upgrade poetry || exit "$?"
      cd "$candidate_dir" || exit "$?"
      $STD env \
        VIRTUAL_ENV="$candidate_dir/venv" \
        POETRY_VIRTUALENVS_CREATE=false \
        POETRY_INSTALLER_PARALLEL=false \
        /opt/poetry/bin/poetry install --only main --no-root --sync --no-interaction || exit "$?"
      $STD "$candidate_dir/venv/bin/python" -m pip check || exit "$?"
      if grep -qF '"backports.zstd"' "$candidate_dir/pyproject.toml"; then
        $STD "$candidate_dir/venv/bin/python" -c 'from backports import zstd; assert zstd.decompress(zstd.compress(b"installation-codec-check")) == b"installation-codec-check"' || exit "$?"
      fi
      $STD /opt/poetry/bin/poetry check || exit "$?"
      $STD "$candidate_dir/venv/bin/python" -m compileall -q -x '/tests/' "$candidate_dir" || exit "$?"
      $STD "$candidate_dir/venv/bin/python" -c 'import fastapi, jsonschema, psutil, uvicorn' || exit "$?"
      [[ -s "$candidate_dir/main.py" ]] || exit 1
      [[ -s "$candidate_dir/healthcheck.py" ]] || exit 1
      [[ -s "$candidate_dir/utils/dumb_config.json" ]] || exit 1
      [[ -s "$candidate_dir/utils/dumb_config_schema.json" ]] || exit 1
      prepare_dumb_pgadmin_assets "$candidate_dir" || exit "$?"
      prepare_dumb_chaptarr_tools "$candidate_dir" || exit "$?"
    ); then
      rollback_dumb_update "The DUMB controller candidate failed validation"
    fi

    create_backup /opt/dumb

    trap 'rollback_dumb_update "The DUMB controller update was interrupted"' INT TERM
    msg_info "Activating DUMB controller update"
    systemctl stop dumb
    if ! rm -rf /opt/dumb || ! mv "$candidate_dir" /opt/dumb; then
      activated=1
      rollback_dumb_update "Failed to activate the DUMB controller candidate"
    fi
    activated=1
    msg_ok "Activated DUMB controller update"

    msg_info "Starting updated DUMB controller"
    if ! systemctl start dumb; then
      rollback_dumb_update "The updated DUMB controller did not start"
    fi
    for _ in {1..90}; do
      if ! systemctl is-active --quiet dumb; then
        break
      fi
      if curl -fsS http://127.0.0.1:8000/health 2>/dev/null | jq -e '.status == "healthy"' >/dev/null; then
        ready=1
        break
      fi
      sleep 2
    done
    if ((!ready)); then
      rollback_dumb_update "The updated DUMB controller failed health verification"
    fi
    if ! persist_controller_source; then
      rollback_dumb_update "The updated DUMB controller source selection could not be saved"
    fi
    trap - INT TERM
    rm -rf "$backup_dir"
    msg_ok "Started and verified updated DUMB controller"
    msg_ok "Updated Successfully!"
  elif ! persist_controller_source; then
    msg_error "The DUMB controller source selection could not be saved"
    exit 1
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} DUMB may need several minutes to install and start its frontend on first boot.${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3005${CL}"
