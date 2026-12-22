#!/usr/bin/env bash
# n9e Chart 打包/版本更新脚本
# 说明：Chart 源码位于 templates/n9e，打包后固定版本 Chart 输出到 charts/。
# 用法：bash update-charts.sh [--version x.y.z] [--dry-run] [--keep-old]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHARTS_DIR="${SCRIPT_DIR}/charts"
VALUES_FILE="${SCRIPT_DIR}/values/_base.yaml.gotmpl"
SRC_CHART="${SCRIPT_DIR}/templates/n9e"
CHART_NAME="n9e"
CHART_VERSION_KEY="chartVersion"

DRY_RUN=0
KEEP_OLD=0
TARGET_VERSION=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --keep-old) KEEP_OLD=1 ;;
    --version=*) TARGET_VERSION="${1#*=}" ;;
    --version) shift; TARGET_VERSION="${1:-}" ;;
    -h|--help)
      cat <<USAGE
用法: bash update-charts.sh [选项]
  --dry-run          仅预览，不修改文件/不打包
  --keep-old         保留 charts/ 下旧版本 tgz
  --version <x.y.z>  指定 Chart 版本（同步更新 Chart.yaml 与 values/_base.yaml.gotmpl）
USAGE
      exit 0 ;;
    *) echo "未知参数: $1"; exit 1 ;;
  esac
  shift
done

command -v helm >/dev/null 2>&1 || { echo "缺少 helm"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "缺少 python3"; exit 1; }
[ -f "${SRC_CHART}/Chart.yaml" ] || { echo "缺少 ${SRC_CHART}/Chart.yaml"; exit 1; }
[ -f "${VALUES_FILE}" ] || { echo "缺少 ${VALUES_FILE}"; exit 1; }
mkdir -p "${CHARTS_DIR}"

ver="${TARGET_VERSION:-$(python3 -c "import yaml; print(yaml.safe_load(open('${SRC_CHART}/Chart.yaml'))['version'])")}"
target="${CHARTS_DIR}/${CHART_NAME}-${ver}.tgz"

if [ "${DRY_RUN}" -eq 1 ]; then
  echo "[dry-run] Chart: ${CHART_NAME} 版本: ${ver} -> ${target}"
  exit 0
fi

if [ -n "${TARGET_VERSION}" ]; then
  python3 - "${SRC_CHART}/Chart.yaml" "${TARGET_VERSION}" <<'PY'
import sys, yaml
path, ver = sys.argv[1], sys.argv[2]
with open(path) as fh:
    d = yaml.safe_load(fh)
d['version'] = ver
with open(path, 'w') as fh:
    yaml.safe_dump(d, fh, allow_unicode=True, sort_keys=False)
PY
  python3 - "${VALUES_FILE}" "${CHART_VERSION_KEY}" "${TARGET_VERSION}" <<'PY'
import re, sys
path, key, new = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path).readlines()
pat = re.compile(r'^(\s*' + re.escape(key) + r'\s*:\s*[\'"]?\{\{\s*env\s+"[^"]+"\s*\|\s*default\s+")([^"]*)("\s*\}\}[\'"]?\s*)$')
for i, line in enumerate(lines):
    m = pat.match(line)
    if m:
        lines[i] = m.group(1) + new + m.group(3)
        open(path, 'w').writelines(lines)
        print(f"已同步 {key}: {m.group(2)} -> {new}")
        sys.exit(0)
raise SystemExit(f"未在 {path} 找到 {key} 环境变量定义")
PY
fi

helm package "${SRC_CHART}" -d "${CHARTS_DIR}" >/dev/null
echo "已打包: ${target}"

if [ "${KEEP_OLD}" -eq 0 ]; then
  ( cd "${CHARTS_DIR}" && for f in "${CHART_NAME}-"*.tgz; do
      [ -f "$f" ] || continue
      [ "$f" = "$(basename "${target}")" ] && continue
      rm -f "$f"
    done )
fi
echo "完成，可执行: helmfile -f helmfile.yaml.gotmpl diff && helmfile -f helmfile.yaml.gotmpl sync"
