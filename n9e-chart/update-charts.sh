#!/usr/bin/env bash
# Nightingale (n9e) Chart 打包/版本更新脚本
# 功能：
#   1. 默认（--local/--offline）：helm lint + 重新打包本地 Chart（不联网）
#   2. --from-url <url>：从指定 URL 下载 Chart 包（通用下载代理，失败回退直连）并同步版本
#   3. --version <x.y.z>：指定 Chart 版本并同步 values/_base.yaml.gotmpl
#   4. --dry-run / --keep-old / --no-proxy
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHARTS_DIR="${SCRIPT_DIR}/charts"
VALUES_FILE="${SCRIPT_DIR}/values/_base.yaml.gotmpl"
SRC_CHART="${SCRIPT_DIR}/templates/n9e"
CHART_NAME="n9e"
CHART_VERSION_KEY="chartVersion"

# 通用下载代理（包裹任意 URL，失败自动回退直连）
PROXY_DOWN="https://down.xiaonuo.live?url="
USE_PROXY=1

DRY_RUN=0
KEEP_OLD=0
LOCAL_ONLY=0
TARGET_VERSION=""
FROM_URL=""
TMP_DIR=""

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()    { echo -e "${BLUE}ℹ️  $*${NC}"; }
log_success() { echo -e "${GREEN}✅ $*${NC}"; }
log_warn()    { echo -e "${YELLOW}⚠️  $*${NC}"; }
log_error()   { echo -e "${RED}❌ $*${NC}"; }

cleanup() {
  [ -n "${TMP_DIR}" ] && rm -rf "${TMP_DIR}" || true
}
trap cleanup EXIT

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --keep-old) KEEP_OLD=1 ;;
    --no-proxy) USE_PROXY=0 ;;
    --local|--offline) LOCAL_ONLY=1 ;;
    --version=*) TARGET_VERSION="${1#*=}" ;;
    --version) shift; TARGET_VERSION="${1:-}" ;;
    --from-url=*) FROM_URL="${1#*=}" ;;
    --from-url) shift; FROM_URL="${1:-}" ;;
    -h|--help)
      cat <<USAGE
用法: bash update-charts.sh [选项]
  --dry-run            仅预览，不修改文件/不打包
  --keep-old           保留 charts/ 下旧版本 tgz
  --local, --offline   仅本地重新打包（默认行为，不联网）
  --version <x.y.z>    指定 Chart 版本（同步更新 Chart.yaml 与 values/_base.yaml.gotmpl）
  --from-url <url>     从 URL 下载 Chart 包（默认经代理加速，失败回退直连）
  --no-proxy           禁用下载代理
USAGE
      exit 0 ;;
    *) echo "未知参数: $1（使用 --help 查看帮助）"; exit 1 ;;
  esac
  shift
done

check_dependencies() {
  command -v helm >/dev/null 2>&1 || { log_error "缺少 helm"; exit 1; }
  command -v python3 >/dev/null 2>&1 || { log_error "缺少 python3"; exit 1; }
  python3 -c "import yaml" 2>/dev/null || { log_error "缺少 pyyaml"; exit 1; }
}

download_file() {
  local url="$1" output="$2" desc="${3:-文件}"
  log_info "下载 ${desc}: ${url}"
  if [ "${USE_PROXY}" -eq 1 ]; then
    if curl -fsSL --connect-timeout 20 --max-time 300 "${PROXY_DOWN}${url}" -o "${output}"; then
      log_success "  经代理下载完成: ${output}"
      return 0
    fi
    log_warn "  代理下载失败，回退直连..."
  fi
  if curl -fsSL --connect-timeout 20 --max-time 300 "${url}" -o "${output}"; then
    log_success "  直连下载完成: ${output}"
    return 0
  fi
  log_error "  下载失败: ${url}"
  return 1
}

update_base_env_value() {
  local key="$1" new_value="$2"
  python3 - "${VALUES_FILE}" "${key}" "${new_value}" <<'PY'
import sys, re
path, key, new = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path).readlines()
pat = re.compile(r'^(\s*' + re.escape(key) + r'\s*:\s*[\'"]?\{\{\s*env\s+"[^"]+"\s*\|\s*default\s+")([^"]*)("\s*\}\}[\'"]?\s*)$')
for i, line in enumerate(lines):
    m = pat.match(line)
    if m:
        old = m.group(2)
        if old == new:
            print(f"SKIP|{old}")
        else:
            lines[i] = m.group(1) + new + m.group(3)
            open(path, 'w').writelines(lines)
            print(f"UPDATED|{old}|{new}")
        sys.exit(0)
print(f"NOTFOUND|{key}")
sys.exit(1)
PY
}

update_chart_yaml_version() {
  local ver="$1"
  python3 - "${SRC_CHART}/Chart.yaml" "${ver}" <<'PY'
import sys, re
path, ver = sys.argv[1], sys.argv[2]
lines = open(path).readlines()
pat = re.compile(r'^(\s*version\s*:\s*).*?(\s*)$')
for i, line in enumerate(lines):
    m = pat.match(line.rstrip('\n'))
    if m:
        lines[i] = m.group(1) + ver + '\n'
        open(path, 'w').writelines(lines)
        sys.exit(0)
raise SystemExit(f'未在 {path} 中找到 version 字段')
PY
}

cleanup_old_charts() {
  local latest="$1"
  ( cd "${CHARTS_DIR}" || exit 0
    for f in "${CHART_NAME}-"*.tgz; do
      [ -f "$f" ] || continue
      [ "$f" = "${latest}" ] && continue
      if [ "${KEEP_OLD}" -eq 0 ]; then
        log_warn "删除旧版本: ${f}"
        rm -f "${f}"
      else
        log_info "保留旧版本: ${f}"
      fi
    done
  )
}

main() {
  check_dependencies
  [ -f "${SRC_CHART}/Chart.yaml" ] || { log_error "缺少 ${SRC_CHART}/Chart.yaml"; exit 1; }
  [ -f "${VALUES_FILE}" ] || { log_error "缺少 ${VALUES_FILE}"; exit 1; }
  mkdir -p "${CHARTS_DIR}"
  TMP_DIR="$(mktemp -d /tmp/${CHART_NAME}-XXXXXX)"

  if [ -n "${FROM_URL}" ] && [ "${LOCAL_ONLY}" -eq 1 ]; then
    log_error "--local/--offline 与 --from-url 不能同时使用"
    exit 1
  fi

  if [ -n "${FROM_URL}" ]; then
    if [ "${DRY_RUN}" -eq 1 ]; then
      log_info "[dry-run] 从 URL 下载 Chart 包: ${FROM_URL} -> ${CHARTS_DIR}/${CHART_NAME}-<version>.tgz"
      return 0
    fi
    local archive="${TMP_DIR}/chart.tgz"
    download_file "${FROM_URL}" "${archive}" "Chart 包"
    local pkg_name pkg_version
    pkg_name="$(helm show chart "${archive}" | python3 -c 'import sys,yaml; print(yaml.safe_load(sys.stdin)["name"])')"
    pkg_version="$(helm show chart "${archive}" | python3 -c 'import sys,yaml; print(yaml.safe_load(sys.stdin)["version"])')"
    if [ "${pkg_name}" != "${CHART_NAME}" ]; then
      log_error "下载的 Chart 名称不匹配: ${pkg_name} != ${CHART_NAME}"
      exit 1
    fi
    local target="${CHARTS_DIR}/${CHART_NAME}-${pkg_version}.tgz"
    cp "${archive}" "${target}"
    update_base_env_value "${CHART_VERSION_KEY}" "${pkg_version}" >/dev/null || true
    cleanup_old_charts "$(basename "${target}")"
    log_success "已下载 Chart 包: ${target}"
    return 0
  fi

  local current_version target_version target
  current_version="$(python3 -c "import yaml; print(yaml.safe_load(open('${SRC_CHART}/Chart.yaml'))['version'])")"
  target_version="${TARGET_VERSION:-${current_version}}"
  target="${CHARTS_DIR}/${CHART_NAME}-${target_version}.tgz"

  if [ "${DRY_RUN}" -eq 1 ]; then
    log_info "[dry-run] Chart: ${CHART_NAME} 版本: ${target_version} -> ${target}"
    return 0
  fi

  if [ "${target_version}" != "${current_version}" ]; then
    update_chart_yaml_version "${target_version}"
    update_base_env_value "${CHART_VERSION_KEY}" "${target_version}" >/dev/null || true
    log_success "已更新 Chart 版本: ${current_version} -> ${target_version}"
  fi

  log_info "执行 helm lint..."
  helm lint "${SRC_CHART}" >/dev/null
  helm package "${SRC_CHART}" -d "${CHARTS_DIR}" >/dev/null
  cleanup_old_charts "$(basename "${target}")"
  log_success "已打包: ${target}"
}

main "$@"
