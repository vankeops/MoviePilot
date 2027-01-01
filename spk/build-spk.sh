#!/usr/bin/env bash
# MoviePilot 群晖套件（SPK）构建脚本 —— 原生打包，不使用 Docker
#
# 用法（在 Linux 构建机上，需要 root 或免密 sudo）：
#   ARCH=x86_64 ./spk/build-spk.sh
#
# 必须在最终安装路径下构建：venv 的 shebang、pyvenv.cfg 里写的是绝对路径，
# 换路径后会整体失效。DSM 上的安装路径固定为 /var/packages/moviepilot/target。
set -euo pipefail

ARCH="${ARCH:-x86_64}"
PBS_PYTHON="${PBS_PYTHON:-3.14}"
NODE_VERSION="${NODE_VERSION:-20.12.1}"
ROOT="${BUILD_ROOT:-/var/packages/moviepilot/target}"
OUT_DIR="${OUT_DIR:-$(pwd)/out}"
SRC_DIR="$(cd "$(dirname "$0")/.." && pwd)"

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---------- 0. 前置校验 ----------
step "校验构建参数"
case "${ARCH}" in
  x86_64)  PBS_ARCH="x86_64"  NODE_ARCH="x64"   ;;
  armv8)   PBS_ARCH="aarch64" NODE_ARCH="arm64" ;;
  *) die "不支持的 ARCH=${ARCH}（可选 x86_64 / armv8）" ;;
esac
if [ "${ARCH}" = "armv8" ]; then
  die "armv8 需要 aarch64 原生或 qemu 交叉环境，当前版本仅支持 x86_64（后续版本补齐）"
fi

VERSION="$(sed -ne "s/APP_VERSION[[:space:]]*=[[:space:]]*'v\(.*\)'/\1/gp" "${SRC_DIR}/version.py" | head -1)"
# 前端发行 tag 带 v 前缀（releases/tags/v3.4.2），剥掉 v 会 404
FRONTEND_VERSION="$(sed -ne "s/FRONTEND_VERSION[[:space:]]*=[[:space:]]*'\(v[^']*\)'/\1/gp" "${SRC_DIR}/version.py" | head -1)"
[ -n "${VERSION}" ] || die "无法从 version.py 解析 APP_VERSION"
[ -n "${FRONTEND_VERSION}" ] || die "无法从 version.py 解析 FRONTEND_VERSION"
step "版本：后端 ${VERSION} / 前端 ${FRONTEND_VERSION} / 架构 ${ARCH}"

command -v uv >/dev/null 2>&1 || die "缺少 uv，请先安装：https://docs.astral.sh/uv/"
command -v rsync >/dev/null 2>&1 || die "缺少 rsync"

# ---------- 1. 在最终路径准备目录 ----------
step "准备安装路径 ${ROOT}"
SUDO=""
if [ "$(id -u)" != "0" ]; then
  sudo -n true 2>/dev/null || die "需要 root 或免密 sudo 以写入 ${ROOT}"
  SUDO="sudo"
fi
${SUDO} mkdir -p "${ROOT}"
${SUDO} chown -R "$(id -u):$(id -g)" "${ROOT}"

# ---------- 2. 同步源码（排除与运行无关的内容） ----------
step "同步源码到 ${ROOT}"
rsync -a --delete \
  --exclude '.git' --exclude 'spk' --exclude 'out' --exclude 'spkbuild' \
  --exclude 'tests' --exclude 'docs' --exclude '.github' \
  --exclude '__pycache__' --exclude '*.pyc' --exclude '.venv' --exclude 'venv' \
  --exclude '.runtime' --exclude 'public' --exclude 'frontend-dist' \
  "${SRC_DIR}/" "${ROOT}/"

# ---------- 3. 内置 Python 3.14 运行时（python-build-standalone，glibc 2.17 基线） ----------
step "安装 Python ${PBS_PYTHON} 运行时"
export UV_PYTHON_INSTALL_DIR="${ROOT}/.runtime/python"
mkdir -p "${UV_PYTHON_INSTALL_DIR}"
# 避免污染构建机全局 python 缓存
uv python install "${PBS_PYTHON}" 
PBS_BIN="$(uv python find "${PBS_PYTHON}")"
[ -x "${PBS_BIN}" ] || die "未找到已安装的 Python ${PBS_PYTHON}"
"${PBS_BIN}" -c 'import sys; print(sys.version)' 
# 记录真实解释器路径，运行期排障用
printf '%s\n' "${PBS_BIN}" > "${ROOT}/.runtime/python-path.txt"

# ---------- 4. venv + 依赖 ----------
step "创建 venv 并安装依赖（路径 ${ROOT}/venv）"
cd "${ROOT}"
# 目录名用 venv：scripts/local_setup.py 的子命令默认就是 ROOT/"venv"，
# 换成 .venv 会让后面的 install-cjk 在另一个目录里找解释器。
uv venv --python "${PBS_BIN}" --seed venv
VIRTUAL_ENV="${ROOT}/venv" uv sync --locked --no-dev --active
"${ROOT}/venv/bin/python" -c 'import sys; print("venv python:", sys.version)'

# ---------- 5. CJK 全文检索扩展 ----------
step "编译并验收 FTS5 CJK 扩展"
"${ROOT}/venv/bin/python" "${ROOT}/scripts/local_setup.py" install-cjk \
  --venv "${ROOT}/venv" \
  || printf 'WARN: CJK 扩展编译失败，中文搜索将回退到默认分词\n'

# ---------- 6. 前端发布包 + 本地 Node 运行时 ----------
step "安装前端 ${FRONTEND_VERSION}（Node ${NODE_VERSION}）"
export npm_config_registry="${npm_config_registry:-https://registry.npmmirror.com}"
"${ROOT}/venv/bin/python" "${ROOT}/scripts/local_setup.py" install-frontend \
  --version "${FRONTEND_VERSION}" --node-version "${NODE_VERSION}" \
  --config-dir "${ROOT}/config"

# 前端安装结果：public/ 下应有 version.txt、service.js 和已安装的 express（运行期不能再联网装）
[ -f "${ROOT}/public/version.txt" ] || die "前端安装失败：public/version.txt 不存在"
[ -f "${ROOT}/public/service.js" ] || die "前端安装失败：public/service.js 不存在"
[ -d "${ROOT}/public/node_modules/express" ] || die "前端运行依赖缺失：public/node_modules/express"
[ -d "${ROOT}/.runtime/node/bin" ] || die "Node 运行时缺失"
NODE_BIN="$(find "${ROOT}/.runtime/node" -maxdepth 3 -name node -type f | head -1)"
[ -n "${NODE_BIN}" ] || die "未找到 node 可执行文件"
step "Node 运行时：${NODE_BIN}"

# ---------- 7. 站点资源（resources.v3，cp314） ----------
if [ -n "${RESOURCES_DIR:-}" ] && [ -d "${RESOURCES_DIR}/resources.v3" ]; then
  step "安装站点资源：${RESOURCES_DIR}/resources.v3"
  "${ROOT}/venv/bin/python" "${ROOT}/scripts/local_setup.py" install-resources \
    --resource-dir "${RESOURCES_DIR}/resources.v3" \
    || printf 'WARN: 站点资源安装失败，站点功能将不可用\n'
else
  printf '\nWARN: 未提供 RESOURCES_DIR，跳过站点资源安装（站点功能不可用）\n'
fi

# ---------- 8. 清理构建残留 ----------
step "清理缓存与构建残留"
find "${ROOT}" -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true
find "${ROOT}" -name '*.pyc' -delete 2>/dev/null || true
rm -rf "${ROOT}/config/logs" "${ROOT}/config/temp" "${ROOT}/config/cache" 2>/dev/null || true
rm -rf "${ROOT}/.git" "${ROOT}/spk" 2>/dev/null || true
# 前端安装用的临时目录（.frontend-install-xxxx）不应随包分发
rm -rf "${ROOT}"/.frontend-install-* 2>/dev/null || true
# python-build-standalone 的测试套件、头文件与 man 页运行期无用，剔除可省数十 MB
PBS_PREFIX="$(cd "$(dirname "${PBS_BIN}")/.." && pwd)"rm -rf "${PBS_PREFIX}/lib/python3.14/test" \
       "${PBS_PREFIX}/lib/python3.14/idlelib" \
       "${PBS_PREFIX}/include" \
       "${PBS_PREFIX}/share/man" \
       "${PBS_PREFIX}/lib/pkgconfig" 2>/dev/null || true

# uv / npm 的下载缓存留在构建机即可，别占着盘去打包
uv cache clean >/dev/null 2>&1 || true
"${ROOT}/.runtime/node/bin/npm" cache clean --force >/dev/null 2>&1 || true

# 关键自检：venv 解释器必须可在安装路径下解析
"${ROOT}/venv/bin/python" -c 'import sys, app; print("venv ok:", sys.prefix)' \
  || die "venv 在 ${ROOT} 下不可用，检查是否在最终路径构建"

# ---------- 9. 组装 SPK ----------
step "组装 SPK"
mkdir -p "${OUT_DIR}"
# 工作目录放在输出目录所在分区：CI 上 /tmp 与工作区常常不是同一块盘，空间不足会写失败
WORK="${OUT_DIR}/spk-work"
rm -rf "${WORK}"
mkdir -p "${WORK}/scripts" "${WORK}/conf"
du -sh "${ROOT}/venv" "${ROOT}/.runtime" "${ROOT}/public" "${ROOT}/app" 2>/dev/null || true
df -h "${ROOT}" "${OUT_DIR}" 2>/dev/null || true

cp "${SRC_DIR}/spk/scripts/"* "${WORK}/scripts/"
chmod +x "${WORK}/scripts/"*
cp "${SRC_DIR}/spk/conf/privilege" "${WORK}/conf/privilege"

# 图标：由仓库 app.ico 生成 72/256 两档（Pillow 只在构建期用，不进运行时）
uv run --quiet --with pillow python - "${SRC_DIR}/app.ico" "${WORK}" <<'PY'
import sys
from PIL import Image
src, out = sys.argv[1], sys.argv[2]
im = Image.open(src).convert("RGBA")
im.resize((72, 72)).save(f"{out}/PACKAGE_ICON.PNG")
im.resize((256, 256)).save(f"{out}/PACKAGE_ICON_256.PNG")
PY

sed "s/@VERSION@/${VERSION}/; s/@ARCH@/${ARCH}/" "${SRC_DIR}/spk/INFO" > "${WORK}/INFO"

# package.tgz：实际安装到 target 的内容（gzip -1 换速度，套件体积以百 MB 计）
if ! tar -C "${ROOT}" -cf - . | gzip -1 > "${WORK}/package.tgz"; then
  df -h || true
  du -sh "${ROOT}" || true
  die "生成 package.tgz 失败，常见原因是磁盘空间不足"
fi

# 外层必须是未压缩 tar，且 INFO 必须为首条目
SPK="${OUT_DIR}/moviepilot_${ARCH}_v${VERSION}.spk"
( cd "${WORK}" && tar -cf "${SPK}" INFO package.tgz scripts conf PACKAGE_ICON.PNG PACKAGE_ICON_256.PNG )

MAGIC="$(head -c 2 "${SPK}" | od -An -tx1 | tr -d ' \n')"
[ "${MAGIC}" != "1f8b" ] || die "${SPK} 被 gzip 压缩了，SPK 外层必须用 tar -cf"
FIRST="$(tar -tf "${SPK}" | head -1)"
[ "${FIRST}" = "INFO" ] || die "INFO 不是首条目（实际：${FIRST}）"

step "完成：${SPK}（$(du -h "${SPK}" | cut -f1)）"

# 中间产物很占空间，成功出包后清掉
rm -rf "${WORK}" 2>/dev/null || true
