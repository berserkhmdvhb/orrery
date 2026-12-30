#!/usr/bin/env bash
# Install the pinned dev toolchain into ./.tools (never system-wide, never via a piped installer).
#
# Every download goes to a temp file, is checked against the sha256 in tools/pins.tsv, and only
# then extracted. A mismatch aborts before anything lands in .tools. Python tools install from
# hash-pinned requirements (tools/requirements/<name>.txt) into their own venv.
# Usage: scripts/check/tools.sh [--dry-run] [-q] install [NAME...]   install all pins, or just the named ones
# Environment: ORRERY_TOOL_PINS_FILE, ORRERY_TOOLS_DIR, ORRERY_TOOLS_PROTO, ORRERY_TOOL_REQUIREMENTS_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

script_opt() {
  case $1 in
    --dry-run) export DRY_RUN=1 ;; # read by is_on
    *) return 1 ;;
  esac
}
usage() {
  cat <<'EOS'
tools.sh: install the pinned dev toolchain into ./.tools (never system-wide, never via a piped installer). CI runs it too.

Usage: scripts/check/tools.sh [--dry-run] [-q] install [NAME...]   install all pins, or just the named ones
       scripts/check/tools.sh list                                 show the pins for this platform
       scripts/check/tools.sh -h

Every download goes to a temp file, is checked against the sha256 in tools/pins.tsv, and only then extracted: a mismatch aborts
before anything lands in .tools. Python tools install from hash-pinned requirements (tools/requirements/NAME.txt) into their own
venv. --dry-run (the same as DRY_RUN=1) prints each step with ▶ and installs nothing.

Environment (the tests set these):
  ORRERY_TOOL_PINS_FILE  the pins file (default tools/pins.tsv)
  ORRERY_TOOLS_DIR       where to install (default ./.tools)
  ORRERY_TOOLS_PROTO     curl --proto for the download (default =https)
  ORRERY_TOOL_REQUIREMENTS_FILE  the directory of the per-tool requirements (default tools/requirements)
Examples:
  make tools
  scripts/check/tools.sh install shfmt
  scripts/check/tools.sh --dry-run install
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"

ORRERY_TOOL_PINS_FILE="${ORRERY_TOOL_PINS_FILE:-${REPO_ROOT}/tools/pins.tsv}"
ORRERY_TOOL_REQUIREMENTS_FILE="${ORRERY_TOOL_REQUIREMENTS_FILE:-${REPO_ROOT}/tools/requirements}"
ORRERY_TOOLS_DIR="${ORRERY_TOOLS_DIR:-${REPO_ROOT}/.tools}"
tmp_dir="" part_dir=""
silent=0 # 1: the call is housekeeping on a tool that is already installed, so no ▶ line

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) PLATFORM=linux-amd64 ;;
  Darwin-arm64) PLATFORM=darwin-arm64 ;;
  *) die "unsupported platform $(uname -s)-$(uname -m)" ;;
esac

# hk CMD...: run, with a ▶ line unless silent.
hk() {
  if [[ "${silent}" == 1 ]]; then "$@"; else run "$@"; fi
}

# Executable path(s) inside the unpacked artifact: "<relpath>:<link name>" (VER is the pinned version).
exes_for() {
  case "$1" in
    helm) echo "linux-amd64/helm:helm" ;;
    bats) echo "bats-core-${VER}/bin/bats:bats" ;;
    shellcheck) echo "shellcheck-v${VER}/shellcheck:shellcheck" ;;
    age) echo "age/age:age age/age-keygen:age-keygen" ;;
    etcdutl) echo "etcd-v${VER}-linux-amd64/etcdutl:etcdutl" ;;
    amtool) echo "alertmanager-${VER}.linux-amd64/amtool:amtool" ;;
    promtool) echo "prometheus-${VER}.linux-amd64/promtool:promtool" ;;
    ruff) echo "ruff-x86_64-unknown-linux-gnu/ruff:ruff" ;;
    kubescape-nsa | kubescape-mitre | kubescape-inputs) echo "" ;; # data files for make gitops-scan: nothing to link into bin
    *) echo "$1:$1" ;;
  esac
}

# Entry points a Python tool's venv exposes in .tools/bin.
uv_exes_for() {
  case "$1" in
    *) echo "$1" ;;
  esac
}

verify() { # file sha256
  local got
  got="$(sha256sum "$1" | cut -d' ' -f1)"
  [[ "${got}" == "$2" ]] || die "checksum mismatch for ${NAME} ${VER}: expected $2, got ${got}; refusing to install"
}

# Interpreter for scripts/safe_extract.py: a system python3 >= 3.12, else the uv-managed one.
safe_python() {
  if python3 -c 'import sys; sys.exit(sys.version_info < (3, 12))' 2>/dev/null; then
    command -v python3
  else
    uv python find --managed-python "$(pin_version python)" 2>/dev/null ||
      die "${NAME}: needs python >= 3.12 (system python3 too old; run 'scripts/tools.sh install python')"
  fi
}

# Extract with tarfile's "data" filter (refuses escaping names, links, devices; strips setuid).
safe_extract() { # archive dest
  local py
  py="$(safe_python)"
  "${py}" -I "${REPO_ROOT}/scripts/safe_extract.py" "$1" "$2" || die "${NAME}: unsafe archive; refusing to install"
}

link_exes() { # dir of the unpacked artifact
  local pair rel name
  for pair in $(exes_for "${NAME}"); do
    rel="${pair%%:*}"
    name="${pair##*:}"
    { dry || [[ -f "$1/${rel}" ]]; } || die "${NAME}: '${rel}' not found in the artifact"
    hk chmod +x "$1/${rel}"
    hk ln -sfn "../opt/${NAME}-${VER}/${rel}" "${ORRERY_TOOLS_DIR}/bin/${name}"
  done
}

pin_version() { # name -> version of that pin (platform "any")
  awk -F'\t' -v n="$1" '!/^#/ && $1==n && $3=="any" {print $2; exit}' "${ORRERY_TOOL_PINS_FILE}"
}

install_uv() { # pkg
  local pkg="$1" req venv py exe pybin
  req="${ORRERY_TOOL_REQUIREMENTS_FILE}/${NAME}.txt"
  [[ -f "${req}" ]] || die "${NAME}: missing hash-pinned requirements ${req}; refusing to install"
  grep -qiE "^${pkg//./\\.}==${VER//./\\.}([[:space:]\\]|\$)" "${req}" || die "${NAME}: ${req} does not pin ${pkg}==${VER}; refusing to install"
  grep -q -- '--hash=sha256:' "${req}" || die "${NAME}: ${req} has no hashes; refusing to install"
  py="$(pin_version python)"
  venv="${ORRERY_TOOLS_DIR}/uv-tools/${NAME}"
  step "${NAME} ${VER} (uv, --require-hashes, python ${py:-default})"
  # The uv-managed interpreter by path, never a system python that happens to match 3.13.
  if dry; then
    pybin="<uv-managed python ${py:-3.13}>"
  else
    pybin="$(uv python find --managed-python "${py:-3.13}" 2>/dev/null || true)"
    if [[ -z "${pybin}" ]]; then
      UV_PYTHON_BIN_DIR="${ORRERY_TOOLS_DIR}/bin" uv python install "${py:-3.13}"
      pybin="$(uv python find --managed-python "${py:-3.13}")" || die "${NAME}: no uv-managed python ${py:-3.13}"
    fi
  fi
  run rm -rf "${venv}"
  run uv venv --quiet --python "${pybin}" "${venv}"
  run uv pip install --quiet --python "${venv}/bin/python" --require-hashes --no-deps -r "${req}"
  run mkdir -p "${ORRERY_TOOLS_DIR}/bin"
  for exe in $(uv_exes_for "${NAME}"); do
    run ln -sfn "../uv-tools/${NAME}/bin/${exe}" "${ORRERY_TOOLS_DIR}/bin/${exe}"
  done
  dry || pass "${NAME} ${VER} installed (uv)"
}

install_pin() { # uses NAME VER URL SHA
  local dest file attempt rc
  case "${URL}" in
    uv:python)
      run env UV_PYTHON_BIN_DIR="${ORRERY_TOOLS_DIR}/bin" uv python install "${VER}"
      dry || pass "${NAME} ${VER} installed (uv)"
      return
      ;;
    uv:*)
      install_uv "${URL#uv:}"
      return
      ;;
  esac
  dest="${ORRERY_TOOLS_DIR}/opt/${NAME}-${VER}"
  if [[ -d "${dest}" ]] && ! dry; then
    pass "${NAME} ${VER} already installed"
    silent=1
  else
    step "${NAME} ${VER} (${URL})"
    if dry; then
      info "DRY_RUN: would download, verify sha256 ${SHA}, extract to ${dest}"
    else
      # standard S52: a tool archive can pass 100 MB, so it stays under TMPDIR, not in the small $XDG_RUNTIME_DIR tmpfs
      tmp_dir="$(make_private_dir "${TMPDIR:-/tmp}")"
      cleanup_add "${tmp_dir}"
      file="${tmp_dir}/${URL##*/}"
      # curl's own --retry skips a reset connection (exit 35, 52, 56); those get 2 more tries here, 5 s apart. Any other exit fails at once.
      # A partial file from a failed try is overwritten by the next one (-o) and removed with tmp_dir; verify never sees it.
      attempt=1
      while :; do
        rc=0
        run_read curl -fsSL --proto "${ORRERY_TOOLS_PROTO:-=https}" --proto-redir =https --connect-timeout 10 --max-time 300 --retry 3 --retry-delay 5 --retry-connrefused -o "${file}" "${URL}" || rc=$?
        [[ "${rc}" -ne 0 ]] || break
        case "${rc}" in
          35 | 52 | 56) ;;
          *) die "download of ${NAME} ${VER} failed (curl exit ${rc})" "${rc}" ;;
        esac
        [[ "${attempt}" -lt 3 ]] || die "download of ${NAME} ${VER} failed (curl exit ${rc}) after ${attempt} attempts" "${rc}"
        attempt=$((attempt + 1))
        alert "download of ${NAME} reset (curl exit ${rc}), attempt ${attempt} of 3"
        sleep 5
      done
      verify "${file}" "${SHA}"
      part_dir="${dest}.part"
      cleanup_add "${part_dir}"
      rm -rf "${part_dir}"
      mkdir -p "${part_dir}"
      if [[ "${URL}" == *.tar.* || "${URL}" == *.tgz || "${URL}" == *.zip ]]; then
        safe_extract "${file}" "${part_dir}"
      else
        cp "${file}" "${part_dir}/${NAME}"
      fi
      mv "${part_dir}" "${dest}"
      part_dir=""
      rm -rf "${tmp_dir}"
      tmp_dir=""
    fi
  fi
  hk mkdir -p "${ORRERY_TOOLS_DIR}/bin"
  link_exes "${dest}"
  [[ "${silent}" == 1 ]] || dry || pass "${NAME} ${VER} installed"
  silent=0
}

# split_row LINE: set NAME VER PLAT URL SHA from exactly five tab-separated, non-empty fields.
split_row() {
  local line="$1" rest tabs
  tabs="${line//[^$'\t']/}"
  [[ ${#tabs} -eq 4 ]] || die "malformed pin (need exactly 5 tab-separated fields): ${line}"
  NAME="${line%%$'\t'*}"
  rest="${line#*$'\t'}"
  VER="${rest%%$'\t'*}"
  rest="${rest#*$'\t'}"
  PLAT="${rest%%$'\t'*}"
  rest="${rest#*$'\t'}"
  URL="${rest%%$'\t'*}"
  SHA="${rest#*$'\t'}"
  [[ -n "${NAME}" && -n "${VER}" && -n "${PLAT}" && -n "${URL}" && -n "${SHA}" ]] || die "malformed pin (empty field): ${line}"
}

cmd_install() {
  local wanted=" $* " found=" " line n NAME VER PLAT URL SHA
  [[ -r "${ORRERY_TOOL_PINS_FILE}" ]] || die "cannot read ${ORRERY_TOOL_PINS_FILE}"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -z "${line}" || "${line}" == \#* ]] && continue
    split_row "${line}"
    [[ "${PLAT}" == any || "${PLAT}" == "${PLATFORM}" ]] || continue
    [[ $# -eq 0 || "${wanted}" == *" ${NAME} "* ]] || continue
    found+="${NAME} "
    [[ "${URL}" == uv:* || "${SHA}" =~ ^[0-9a-f]{64}$ ]] || die "${NAME}: pin has no sha256"
    install_pin
  done <"${ORRERY_TOOL_PINS_FILE}"
  for n in "$@"; do [[ "${found}" == *" ${n} "* ]] || die "no pin named '${n}' for ${PLATFORM}"; done
  if dry; then summary "dry-run: nothing was installed"; else summary; fi
}

cmd_list() {
  awk -F'\t' -v p="${PLATFORM}" '!/^#/ && NF && ($3=="any" || $3==p) {print $1, $2}' "${ORRERY_TOOL_PINS_FILE}"
  summary "listed the pins for ${PLATFORM}"
}

run_banner "tools"
banner "tools" "the pinned toolchain in ${ORRERY_TOOLS_DIR}"
case "${1:-}" in
  install)
    shift
    cmd_install "$@"
    ;;
  list) cmd_list ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: $1" ;;
esac
