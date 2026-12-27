#!/bin/bash
# ============================================================
# PVE Cloud Image 定制脚本
#
# 支持镜像（9 个 amd64 模板）：
# - debian12          Debian 12 (Bookworm) 服务器版
# - debian13          Debian 13 (Trixie) 服务器版
# - debian13desktop   Debian 13 (Trixie) Xfce 轻量桌面版（X11 + xrdp + 中文）
# - ubuntu2404        Ubuntu 24.04 LTS (Noble) 服务器版
# - ubuntu2604        Ubuntu 26.04 LTS (Resolute) 服务器版
# - ubuntu2604desktop Ubuntu 26.04 LTS (Resolute) GNOME 桌面版（Wayland + 原生 RDP + 中文）
# - rocky9            Rocky Linux 9 服务器版
# - rocky10           Rocky Linux 10 服务器版
# - almalinux9        AlmaLinux 9 服务器版
#
# 特性：
# 1. 基于官方最新 Cloud Image，支持 APT（Debian/Ubuntu）与 DNF（Rocky/AlmaLinux）双体系
# 2. 动态解析最新稳定版 Python（默认 latest，不替换系统 python3）与最新 LTS Node.js（默认 lts）
# 3. 预装常用运维、网络排障、性能观察、开发工具及 Docker CE 官方 stable 最新稳定版
# 4. 桌面版安装完整桌面内核与 DRM 驱动，修复 Wayland/X11 启动与中文环境，开机即可图形登录
# 5. 支持 --resolve-only 参数供 CI 统一解析并固化版本号
# ============================================================

set -euo pipefail

# -----------------------------
# 1. 基础变量与默认策略
# -----------------------------

IMAGE_ID="${IMAGE_ID:-debian13}"
WORKDIR="${WORKDIR:-$HOME/pve-cloud-build/${IMAGE_ID}}"
ROOT_PASSWORD="${ROOT_PASSWORD:-password}"
TIMEZONE="${TIMEZONE:-Asia/Shanghai}"
NODE_MAJOR="${NODE_MAJOR:-lts}"
PYTHON_VERSION="${PYTHON_VERSION:-latest}"
INSTALL_DOCKER="${INSTALL_DOCKER:-true}"
INSTALL_NODE="${INSTALL_NODE:-true}"
INSTALL_EXTRA_PYTHON="${INSTALL_EXTRA_PYTHON:-true}"
IMAGE_DISK_SIZE="${IMAGE_DISK_SIZE:-}"
REMOVE_SNAPD="${REMOVE_SNAPD:-}"
KEEP_BUILD_TOOLS="${KEEP_BUILD_TOOLS:-false}"
CLEAN_DOCS="${CLEAN_DOCS:-true}"
APPLY_UPDATES="${APPLY_UPDATES:-true}"
RESOLVE_ONLY="false"

# GitHub Actions 等受限环境下，libguestfs 默认后端可能触发 passt/libvirt 限制。
# 显式使用 direct 后端，让 virt-customize 直接启动 qemu appliance。
export LIBGUESTFS_BACKEND="${LIBGUESTFS_BACKEND:-direct}"

for arg in "$@"; do
  case "${arg}" in
    --resolve-only)
      RESOLVE_ONLY="true"
      ;;
    -h|--help)
      cat <<'EOF'
用法：
  IMAGE_ID=<镜像ID> ./build-pve-cloud-image.sh
  ./build-pve-cloud-image.sh --resolve-only

支持的 IMAGE_ID：
  debian12 debian13 debian13desktop
  ubuntu2404 ubuntu2604 ubuntu2604desktop
  rocky9 rocky10 almalinux9

常用环境变量：
  NODE_MAJOR=lts|26|24             默认 lts（自动解析最新 Node.js LTS 主版本）
  PYTHON_VERSION=latest|3.15.3     默认 latest（自动解析最新 Python 正式稳定版）
  INSTALL_DOCKER=true|false        默认 true
  INSTALL_NODE=true|false          默认 true
  INSTALL_EXTRA_PYTHON=true|false  默认 true
  KEEP_BUILD_TOOLS=false|true      默认 false
  APPLY_UPDATES=true|false         默认 true
  ROOT_PASSWORD=password           默认 password
EOF
      exit 0
      ;;
    *)
      echo "不支持的参数：${arg}" >&2
      exit 1
      ;;
  esac
done

# 兼容 root 与非 root 宿主机环境（无 sudo 的精简 Debian 也能运行）
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  else
    echo "当前非 root 用户且系统未安装 sudo，请以 root 运行或先安装 sudo。" >&2
    exit 1
  fi
fi

run_privileged() {
  if [ -n "${SUDO}" ]; then
    "${SUDO}" "$@"
  else
    "$@"
  fi
}

# -----------------------------
# 2. 最新稳定版动态解析
# -----------------------------

verify_python_tarball() {
  local ver="$1"
  curl -fsI --retry 3 --retry-delay 2 "https://www.python.org/ftp/python/${ver}/Python-${ver}.tgz" >/dev/null 2>&1
}

resolve_latest_python_version() {
  local requested="$1"
  if [ -n "${requested}" ] && [ "${requested}" != "latest" ]; then
    if ! verify_python_tarball "${requested}"; then
      echo "指定的 Python 版本源码包不可用：${requested}" >&2
      exit 1
    fi
    echo "${requested}"
    return
  fi

  local candidates=""
  # 优先从 Python 官方源码下载页提取正式稳定版（天然不含 alpha/beta/rc）
  candidates="$(
    curl -fsSL --retry 3 --retry-delay 2 "https://www.python.org/downloads/source/" 2>/dev/null \
      | grep -oE 'Python 3\.[0-9]+\.[0-9]+' \
      | awk '{print $2}' \
      | sort -Vu \
      | tac || true
  )"

  # 兜底：endoflife.date 维护的 Python 稳定发布线
  if [ -z "${candidates}" ]; then
    candidates="$(
      curl -fsSL --retry 3 --retry-delay 2 "https://endoflife.date/api/python.json" 2>/dev/null \
        | grep -oE '"latest"[[:space:]]*:[[:space:]]*"3\.[0-9]+\.[0-9]+"' \
        | sed -E 's/.*"([0-9]+\.[0-9]+\.[0-9]+)"/\1/' \
        | sort -Vu \
        | tac || true
    )"
  fi

  local ver
  for ver in ${candidates}; do
    if verify_python_tarball "${ver}"; then
      echo "${ver}"
      return
    fi
  done

  echo "无法自动解析可用的最新 Python 稳定版，请检查网络或手动指定 PYTHON_VERSION。" >&2
  exit 1
}

resolve_latest_node_major() {
  local requested="$1"
  if [ -n "${requested}" ] && [ "${requested}" != "lts" ] && [ "${requested}" != "latest" ]; then
    # 兼容用户传入 26 或 26.x
    echo "${requested%%.*}"
    return
  fi

  local major=""
  # 优先从 Node.js 官方发布索引提取最新 LTS 主版本号（兼容 POSIX awk/mawk，不依赖 gawk 扩展）
  major="$(
    curl -fsSL --retry 3 --retry-delay 2 "https://nodejs.org/dist/index.json" 2>/dev/null \
      | tr '{' '\n' \
      | grep -v '"lts"[[:space:]]*:[[:space:]]*false' \
      | grep '"lts"[[:space:]]*:' \
      | sed -nE 's/.*"version"[[:space:]]*:[[:space:]]*"v([0-9]+)\..*/\1/p' \
      | head -n1 || true
  )"

  # 兜底：从 NodeSource 官方 setup_lts.x 脚本读取当前 LTS 主版本
  if [ -z "${major}" ]; then
    major="$(
      curl -fsSL --retry 3 --retry-delay 2 "https://deb.nodesource.com/setup_lts.x" 2>/dev/null \
        | sed -n 's/^NODE_VERSION="\([0-9][0-9]*\)\.x".*/\1/p' \
        | head -n1 || true
    )"
  fi

  if [ -z "${major}" ]; then
    echo "无法自动解析最新 Node.js LTS 版本，请检查网络或手动指定 NODE_MAJOR。" >&2
    exit 1
  fi

  # 确认 NodeSource 已开放对应主版本仓库，否则回退读取 setup_lts.x 实际指向的版本
  if ! curl -fsI --retry 2 "https://deb.nodesource.com/setup_${major}.x" >/dev/null 2>&1; then
    local ns_major
    ns_major="$(
      curl -fsSL --retry 3 --retry-delay 2 "https://deb.nodesource.com/setup_lts.x" 2>/dev/null \
        | sed -n 's/^NODE_VERSION="\([0-9][0-9]*\)\.x".*/\1/p' \
        | head -n1 || true
    )"
    if [ -n "${ns_major}" ]; then
      major="${ns_major}"
    fi
  fi

  echo "${major}"
}

if [ "${INSTALL_EXTRA_PYTHON}" = "true" ] || [ "${RESOLVE_ONLY}" = "true" ]; then
  PYTHON_VERSION="$(resolve_latest_python_version "${PYTHON_VERSION}")"
  PYTHON_SHORT_VERSION="${PYTHON_VERSION%.*}"
else
  PYTHON_SHORT_VERSION=""
fi

if [ "${INSTALL_NODE}" = "true" ] || [ "${RESOLVE_ONLY}" = "true" ]; then
  NODE_MAJOR="$(resolve_latest_node_major "${NODE_MAJOR}")"
fi

if [ "${RESOLVE_ONLY}" = "true" ]; then
  echo "PYTHON_VERSION=${PYTHON_VERSION}"
  echo "PYTHON_SHORT_VERSION=${PYTHON_SHORT_VERSION}"
  echo "NODE_MAJOR=${NODE_MAJOR}"
  exit 0
fi

# -----------------------------
# 3. 镜像规格映射
# -----------------------------

OS_FAMILY=""
PKG_MANAGER=""
DOCKER_OS=""
DESKTOP_FLAVOR="none"
DEFAULT_DESKTOP_USER=""
SELINUX_RELABEL="false"

case "${IMAGE_ID}" in
  debian12)
    IMAGE_NAME="debian-12-genericcloud-amd64-pve-custom"
    IMAGE_URL="https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2"
    OS_FAMILY="debian"
    PKG_MANAGER="apt"
    DOCKER_OS="debian"
    ;;
  debian13)
    IMAGE_NAME="debian-13-genericcloud-amd64-pve-custom"
    IMAGE_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2"
    OS_FAMILY="debian"
    PKG_MANAGER="apt"
    DOCKER_OS="debian"
    ;;
  debian13desktop)
    IMAGE_NAME="debian-13-desktop-xfce-amd64-pve-custom"
    IMAGE_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2"
    OS_FAMILY="debian"
    PKG_MANAGER="apt"
    DOCKER_OS="debian"
    DESKTOP_FLAVOR="debian-xfce"
    DEFAULT_DESKTOP_USER="debian"
    ;;
  ubuntu2404)
    IMAGE_NAME="ubuntu-24.04-server-cloudimg-amd64-pve-custom"
    IMAGE_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
    OS_FAMILY="ubuntu"
    PKG_MANAGER="apt"
    DOCKER_OS="ubuntu"
    ;;
  ubuntu2604)
    IMAGE_NAME="ubuntu-26.04-server-cloudimg-amd64-pve-custom"
    IMAGE_URL="https://cloud-images.ubuntu.com/releases/resolute/release/ubuntu-26.04-server-cloudimg-amd64.img"
    OS_FAMILY="ubuntu"
    PKG_MANAGER="apt"
    DOCKER_OS="ubuntu"
    ;;
  ubuntu2604desktop)
    IMAGE_NAME="ubuntu-26.04-desktop-cloudimg-amd64-pve-custom"
    IMAGE_URL="https://cloud-images.ubuntu.com/releases/resolute/release/ubuntu-26.04-server-cloudimg-amd64.img"
    OS_FAMILY="ubuntu"
    PKG_MANAGER="apt"
    DOCKER_OS="ubuntu"
    DESKTOP_FLAVOR="ubuntu-desktop"
    DEFAULT_DESKTOP_USER="ubuntu"
    ;;
  rocky9)
    IMAGE_NAME="rocky-9-genericcloud-amd64-pve-custom"
    IMAGE_URL="https://dl.rockylinux.org/pub/rocky/9/images/x86_64/Rocky-9-GenericCloud-Base.latest.x86_64.qcow2"
    OS_FAMILY="rhel"
    PKG_MANAGER="dnf"
    DOCKER_OS="centos"
    SELINUX_RELABEL="true"
    ;;
  rocky10)
    IMAGE_NAME="rocky-10-genericcloud-amd64-pve-custom"
    IMAGE_URL="https://dl.rockylinux.org/pub/rocky/10/images/x86_64/Rocky-10-GenericCloud-Base.latest.x86_64.qcow2"
    OS_FAMILY="rhel"
    PKG_MANAGER="dnf"
    DOCKER_OS="centos"
    SELINUX_RELABEL="true"
    ;;
  almalinux9)
    IMAGE_NAME="almalinux-9-genericcloud-amd64-pve-custom"
    IMAGE_URL="https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/AlmaLinux-9-GenericCloud-latest.x86_64.qcow2"
    OS_FAMILY="rhel"
    PKG_MANAGER="dnf"
    DOCKER_OS="centos"
    SELINUX_RELABEL="true"
    ;;
  *)
    echo "不支持的 IMAGE_ID：${IMAGE_ID}" >&2
    echo "可选值：debian12 debian13 debian13desktop ubuntu2404 ubuntu2604 ubuntu2604desktop rocky9 rocky10 almalinux9" >&2
    exit 1
    ;;
esac

if [ -z "${IMAGE_DISK_SIZE}" ]; then
  case "${DESKTOP_FLAVOR}" in
    ubuntu-desktop) IMAGE_DISK_SIZE="20G" ;;
    debian-xfce)    IMAGE_DISK_SIZE="16G" ;;
    none)
      if [ "${OS_FAMILY}" = "rhel" ]; then
        # Rocky/AlmaLinux 官方云镜像默认虚拟盘即 10G，这里扩至 12G 留足编译与更新空间
        IMAGE_DISK_SIZE="12G"
      else
        IMAGE_DISK_SIZE="8G"
      fi
      ;;
  esac
fi

if [ -z "${REMOVE_SNAPD}" ]; then
  if [ "${DESKTOP_FLAVOR}" = "ubuntu-desktop" ]; then
    REMOVE_SNAPD="false"
  else
    REMOVE_SNAPD="true"
  fi
fi

SRC_IMAGE="${WORKDIR}/${IMAGE_NAME}-src.qcow2"
WORK_IMAGE="${WORKDIR}/${IMAGE_NAME}-work.qcow2"
FINAL_IMAGE="${FINAL_IMAGE:-${WORKDIR}/${IMAGE_NAME}.qcow2}"
GUEST_SCRIPT="${WORKDIR}/customize-guest.sh"

PASSWORD_DISPLAY="***(自定义)"
if [ "${ROOT_PASSWORD}" = "password" ]; then
  PASSWORD_DISPLAY="password (默认)"
fi

echo "============================================================"
echo "开始定制 PVE Cloud Image"
echo "镜像 ID：${IMAGE_ID}"
echo "系统家族：${OS_FAMILY} (${PKG_MANAGER})"
echo "镜像地址：${IMAGE_URL}"
echo "工作目录：${WORKDIR}"
echo "最终镜像：${FINAL_IMAGE}"
echo "root 密码：${PASSWORD_DISPLAY}"
echo "安装 Docker：${INSTALL_DOCKER}"
echo "安装 Node.js：${INSTALL_NODE} (${NODE_MAJOR}.x LTS)"
echo "安装额外 Python：${INSTALL_EXTRA_PYTHON} (${PYTHON_VERSION})"
echo "桌面环境：${DESKTOP_FLAVOR}"
echo "镜像虚拟磁盘：${IMAGE_DISK_SIZE}"
echo "移除 snapd：${REMOVE_SNAPD}"
echo "保留编译工具：${KEEP_BUILD_TOOLS}"
echo "清理文档缓存：${CLEAN_DOCS}"
echo "应用系统更新：${APPLY_UPDATES}"
echo "SELinux 重打标：${SELINUX_RELABEL}"
echo "libguestfs 后端：${LIBGUESTFS_BACKEND}"
echo "============================================================"

# -----------------------------
# 4. 检查并按需安装宿主机构建工具
# -----------------------------
echo "[1/8] 检查宿主机构建工具..."

missing_host_pkgs=()
command -v virt-customize >/dev/null 2>&1 || missing_host_pkgs+=(libguestfs-tools)
command -v virt-sparsify >/dev/null 2>&1 || missing_host_pkgs+=(libguestfs-tools)
command -v qemu-img >/dev/null 2>&1 || missing_host_pkgs+=(qemu-utils)
command -v wget >/dev/null 2>&1 || missing_host_pkgs+=(wget)
command -v curl >/dev/null 2>&1 || missing_host_pkgs+=(curl)

if [ "${#missing_host_pkgs[@]}" -gt 0 ]; then
  echo "安装缺失的宿主机工具：${missing_host_pkgs[*]}"
  run_privileged apt-get update
  run_privileged env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    libguestfs-tools \
    qemu-utils \
    wget \
    curl \
    ca-certificates
else
  echo "宿主机构建工具已就绪，跳过安装。"
fi

# -----------------------------
# 5. 创建工作目录并下载源镜像
# -----------------------------
echo "[2/8] 创建工作目录..."
mkdir -p "${WORKDIR}"
cd "${WORKDIR}"

echo "[3/8] 下载官方 Cloud Image..."
if [ ! -f "${SRC_IMAGE}" ]; then
  wget --tries=3 --timeout=30 -O "${SRC_IMAGE}.tmp" "${IMAGE_URL}"
  mv -f "${SRC_IMAGE}.tmp" "${SRC_IMAGE}"
else
  echo "原始镜像已存在，跳过下载：${SRC_IMAGE}"
fi

echo "复制并扩大工作镜像虚拟磁盘至 ${IMAGE_DISK_SIZE}..."
rm -f "${WORK_IMAGE}"
cp -f "${SRC_IMAGE}" "${WORK_IMAGE}"
qemu-img resize "${WORK_IMAGE}" "${IMAGE_DISK_SIZE}"

echo "源镜像分区信息："
run_privileged env LIBGUESTFS_BACKEND="${LIBGUESTFS_BACKEND}" virt-filesystems \
  --long \
  --parts \
  --blkdevs \
  -a "${WORK_IMAGE}"

# -----------------------------
# 6. 生成 Guest 内部定制脚本
# -----------------------------
echo "[4/8] 生成并执行镜像内部定制脚本..."

{
  echo "#!/bin/bash"
  echo "set -euo pipefail"
  printf 'PKG_MANAGER=%q\n' "${PKG_MANAGER}"
  printf 'DOCKER_OS=%q\n' "${DOCKER_OS}"
  printf 'DESKTOP_FLAVOR=%q\n' "${DESKTOP_FLAVOR}"
  printf 'DEFAULT_DESKTOP_USER=%q\n' "${DEFAULT_DESKTOP_USER}"
  printf 'ROOT_PASSWORD=%q\n' "${ROOT_PASSWORD}"
  printf 'TIMEZONE=%q\n' "${TIMEZONE}"
  printf 'NODE_MAJOR=%q\n' "${NODE_MAJOR}"
  printf 'PYTHON_VERSION=%q\n' "${PYTHON_VERSION}"
  printf 'PYTHON_SHORT_VERSION=%q\n' "${PYTHON_SHORT_VERSION}"
  printf 'INSTALL_DOCKER=%q\n' "${INSTALL_DOCKER}"
  printf 'INSTALL_NODE=%q\n' "${INSTALL_NODE}"
  printf 'INSTALL_EXTRA_PYTHON=%q\n' "${INSTALL_EXTRA_PYTHON}"
  printf 'REMOVE_SNAPD=%q\n' "${REMOVE_SNAPD}"
  printf 'KEEP_BUILD_TOOLS=%q\n' "${KEEP_BUILD_TOOLS}"
  printf 'CLEAN_DOCS=%q\n' "${CLEAN_DOCS}"
  printf 'APPLY_UPDATES=%q\n' "${APPLY_UPDATES}"
} > "${GUEST_SCRIPT}"

cat >> "${GUEST_SCRIPT}" <<'GUEST_EOF'

log() {
  echo "[guest] $*"
}

# 动态探测并扩容根分区，兼容任意 GPT/MBR 分区号与 ext4/xfs 文件系统
expand_root_filesystem() {
  local root_src=""
  local root_fstype=""

  root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
  if [ -z "${root_src}" ] || [[ "${root_src}" != /dev/* ]]; then
    root_src="$(awk '$2 == "/" && $1 ~ /^\/dev\// {print $1; exit}' /proc/mounts || true)"
  fi
  root_fstype="$(findmnt -n -o FSTYPE / 2>/dev/null || true)"
  if [ -z "${root_fstype}" ]; then
    root_fstype="$(awk '$2 == "/" {print $3; exit}' /proc/mounts || true)"
  fi

  log "探测到根分区：${root_src:-unknown} (${root_fstype:-unknown})"
  if [ -z "${root_src}" ] || [ ! -b "${root_src}" ]; then
    log "警告：未能识别根分区块设备，跳过扩容。"
    return 0
  fi

  # 解析父磁盘与分区号（兼容 /dev/sda1、/dev/vda4、/dev/nvme0n1p2 等）
  local parent_name=""
  local parent_disk=""
  local part_num=""
  parent_name="$(lsblk -no PKNAME "${root_src}" 2>/dev/null | head -n1 || true)"
  if [ -n "${parent_name}" ]; then
    parent_disk="/dev/${parent_name}"
  fi
  part_num="$(echo "${root_src}" | sed -nE 's/.*[^0-9]([0-9]+)$/\1/p')"

  if [ -n "${parent_disk}" ] && [ -b "${parent_disk}" ] && [ -n "${part_num}" ] && command -v growpart >/dev/null 2>&1; then
    local rc=0
    growpart "${parent_disk}" "${part_num}" || rc=$?
    # growpart 返回 1 常见于分区已经占满空间（NOCHANGE），非致命错误
    if [ "${rc}" -ne 0 ] && [ "${rc}" -ne 1 ]; then
      log "警告：growpart ${parent_disk} ${part_num} 返回 ${rc}，继续检查文件系统扩容。"
    fi
  fi

  case "${root_fstype}" in
    ext2|ext3|ext4)
      resize2fs "${root_src}"
      ;;
    xfs)
      xfs_growfs /
      ;;
    *)
      log "警告：未针对文件系统 ${root_fstype} 执行扩容。"
      ;;
  esac

  df -h /
}

configure_common_identity_and_ssh() {
  log "配置时区、root 密码、SSH 与 Cloud-init..."
  if [ -f "/usr/share/zoneinfo/${TIMEZONE}" ]; then
    ln -snf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
    echo "${TIMEZONE}" > /etc/timezone 2>/dev/null || true
  fi

  echo "root:${ROOT_PASSWORD}" | chpasswd

  mkdir -p /etc/ssh/sshd_config.d
  # OpenSSH sshd_config.d 按字典序 first-match wins，01 前缀确保覆盖云镜像默认的 50/60 禁密配置
  cat > /etc/ssh/sshd_config.d/01-pve-enable-root-login.conf <<'EOF'
Port 22
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
UsePAM yes
EOF
  rm -f /etc/ssh/sshd_config.d/60-cloudimg-settings.conf

  mkdir -p /etc/cloud/cloud.cfg.d
  cat > /etc/cloud/cloud.cfg.d/99-enable-root-login.cfg <<'EOF'
disable_root: false
ssh_pwauth: true
chpasswd:
  expire: false
EOF

  cat > /etc/cloud/cloud.cfg.d/99-pve-template-no-package-upgrade.cfg <<'EOF'
# 镜像构建阶段已经完成系统更新，克隆机首次启动不再自动执行 package upgrade，避免首次开机耗时或 snap 干扰。
package_update: false
package_upgrade: false
package_reboot_if_required: false
EOF

  # 仅通过 systemd-resolved 配置兜底 DNS，绝不破坏 /etc/resolv.conf 符号链接
  if [ -d /etc/systemd ]; then
    mkdir -p /etc/systemd/resolved.conf.d
    cat > /etc/systemd/resolved.conf.d/99-pve-fallback-dns.conf <<'EOF'
[Resolve]
FallbackDNS=223.5.5.5 1.1.1.1 8.8.8.8
EOF
    # 让 systemd-networkd 基于 PVE 网卡唯一 MAC 地址生成 DHCPv4/DHCPv6 DUID（DUID-LL），
    # 即使未来从已开机 VM 直接克隆也彻底杜绝相同 DUID 导致的 IPv6 地址冲突刷屏。
    mkdir -p /etc/systemd/networkd.conf.d
    cat > /etc/systemd/networkd.conf.d/99-pve-duid-ll.conf <<'EOF'
[DHCPv4]
DUIDType=link-layer

[DHCPv6]
DUIDType=link-layer
EOF
  fi

  mkdir -p /root/.ssh
  chmod 700 /root/.ssh
}

configure_apt_grub() {
  log "配置 APT 系统 GRUB（网卡命名与控制台）..."
  if [ -f /etc/default/grub ] && ! grep -q '^GRUB_DISABLE_OS_PROBER=' /etc/default/grub; then
    echo 'GRUB_DISABLE_OS_PROBER=true' >> /etc/default/grub
  fi

  mkdir -p /etc/default/grub.d
  cat > /etc/default/grub.d/99-pve-cloud-init.cfg <<'EOF'
# PVE NoCloud v1 会生成 eth0 网络配置；禁用 predictable names，避免 ens18 改名 eth0 冲突。
GRUB_CMDLINE_LINUX="${GRUB_CMDLINE_LINUX} net.ifnames=0 biosdevname=0"
EOF

  # 桌面版需要图形控制台为主终端，移除云镜像默认强制串口主输出的参数，避免无串口硬件时启动卡顿或黑屏
  if [ "${DESKTOP_FLAVOR}" != "none" ]; then
    cat > /etc/default/grub.d/99-pve-desktop-console.cfg <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"
GRUB_TERMINAL="gfxterm"
EOF
    if [ -f /etc/default/grub ]; then
      sed -i -E 's/console=ttyS[0-9][^" ]*//g' /etc/default/grub || true
    fi
    local cfg
    for cfg in /etc/default/grub.d/*.cfg; do
      [ -f "${cfg}" ] || continue
      case "$(basename "${cfg}")" in
        99-*) continue ;;
      esac
      sed -i -E 's/console=ttyS[0-9][^" ]*//g' "${cfg}" || true
    done
  fi
}

configure_desktop_common() {
  log "配置桌面版简体中文、输入法与默认普通用户组..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    locales \
    fonts-noto-cjk \
    fonts-noto-color-emoji \
    ibus \
    ibus-libpinyin \
    im-config

  sed -i 's/^# *zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' /etc/locale.gen
  locale-gen zh_CN.UTF-8
  update-locale LANG=zh_CN.UTF-8 LANGUAGE=zh_CN:zh
  localectl set-locale LANG=zh_CN.UTF-8 LANGUAGE=zh_CN:zh || true

  cat > /etc/profile.d/00-zh-cn-locale.sh <<'EOF'
export LANG=zh_CN.UTF-8
export LANGUAGE=zh_CN:zh
export GTK_IM_MODULE=ibus
export QT_IM_MODULE=ibus
export XMODIFIERS=@im=ibus
EOF
  chmod 0644 /etc/profile.d/00-zh-cn-locale.sh

  # 确保 Cloud-init 为桌面版创建的普通用户具备完整的桌面与 sudo 权限
  if [ -n "${DEFAULT_DESKTOP_USER}" ]; then
    cat > /etc/cloud/cloud.cfg.d/99-pve-desktop-user.cfg <<EOF
system_info:
  default_user:
    name: ${DEFAULT_DESKTOP_USER}
    lock_passwd: false
    gecos: Desktop User
    groups: [adm, audio, cdrom, dip, floppy, netdev, plugdev, render, sudo, video]
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
    shell: /bin/bash
EOF
  fi

  # 禁止 NetworkManager 自动新建默认 DHCP 连接，避免抢占 Cloud-init 静态 IP 配置
  mkdir -p /etc/NetworkManager/conf.d
  cat > /etc/NetworkManager/conf.d/99-pve-cloud-init.conf <<'EOF'
[main]
no-auto-default=*
EOF
  rm -f /etc/NetworkManager/system-connections/* 2>/dev/null || true

  systemctl set-default graphical.target
  systemctl enable NetworkManager || true
}

install_desktop_ubuntu_gnome() {
  log "安装 Ubuntu GNOME 桌面环境（完整内核 + 原生 Wayland + GNOME Remote Desktop）..."
  # Cloud Image 默认使用精简 linux-virtual 内核，可能缺少完整 DRM/KMS/virtio-gpu 桌面驱动；补装 linux-generic
  DEBIAN_FRONTEND=noninteractive apt-get install -y -o APT::Install-Recommends=true \
    linux-generic \
    ubuntu-desktop \
    gnome-remote-desktop \
    language-pack-zh-hans \
    language-pack-gnome-zh-hans

  # 确认完整 generic 内核已安装到位后，移除精简云内核（kvm/virtual），防止 GRUB 默认引导缺 DRM 驱动的云内核
  if compgen -G "/boot/vmlinuz-*-generic" >/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get -y purge 'linux-image-*-kvm' 'linux-headers-*-kvm' linux-kvm linux-virtual linux-image-virtual || true
  fi

  # 修复 Ubuntu 26.04 桌面版静态 IP 被 DHCP 抢占问题：
  # 1) ubuntu-desktop 将 Netplan renderer 设为 NetworkManager，停用服务器版残留的 systemd-networkd 避免双管理器抢网卡；
  # 2) Ubuntu 26.04 的 dracut initramfs 默认会在 initrd 阶段通过 zzzz-dracut-default.network 提前给 eth0 拿 DHCP，
  #    导致正式系统 NetworkManager 误判为 external (connection-assumed) 而跳过 Cloud-init 静态 IP；
  #    这里从 dracut initramfs 剔除网络模块并重建 initrd，让 eth0 干净交给 Cloud-init + NetworkManager。
  systemctl disable systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service networkd-dispatcher.service || true
  systemctl mask systemd-networkd-wait-online.service || true
  if [ -d /etc/dracut.conf.d ] || command -v dracut >/dev/null 2>&1; then
    mkdir -p /etc/dracut.conf.d
    cat > /etc/dracut.conf.d/99-pve-no-initrd-network.conf <<'EOF'
# 避免 initrd 阶段提前通过 DHCP 配置网卡，防止桌面版 NetworkManager 将 eth0 误判为 external 连接而忽略 Cloud-init 静态 IP。
omit_dracutmodules+=" systemd-networkd dyn-netconf network network-legacy "
EOF
    if command -v dracut >/dev/null 2>&1; then
      dracut --regenerate-all --force
    elif command -v update-initramfs >/dev/null 2>&1; then
      update-initramfs -u -k all
    fi
  fi

  # 安装 Mozilla 官方原生 Firefox .deb 浏览器与简体中文包（绕过 Ubuntu 官方源的 snap 过渡壳，离线构建可靠且开机即用）
  log "配置 Mozilla 官方 APT 源并安装原生 Firefox 中文浏览器..."
  curl -fsSL --retry 3 "https://packages.mozilla.org/apt/repo-signing-key.gpg" -o /etc/apt/keyrings/packages.mozilla.org.asc
  chmod a+r /etc/apt/keyrings/packages.mozilla.org.asc
  cat > /etc/apt/sources.list.d/mozilla.list <<'EOF'
deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main
EOF
  cat > /etc/apt/preferences.d/mozilla <<'EOF'
Package: *
Pin: origin packages.mozilla.org
Pin-Priority: 1000
EOF
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades firefox firefox-l10n-zh-cn || \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades firefox || true

  # 默认开启 Ubuntu 26.04 原生系统级 RDP（gnome-remote-desktop，监听 3389，支持 Windows mstsc 直连 GDM 登录桌面）。
  # 通过首次启动一次性服务生成每台克隆机唯一的 TLS 证书并调用 grdctl --system 启用，完成后销毁临时凭据文件。
  printf 'RDP_USER=%q\nRDP_PASS=%q\n' "${DEFAULT_DESKTOP_USER}" "${ROOT_PASSWORD}" > /etc/pve-grd-init.env
  chmod 0600 /etc/pve-grd-init.env

  cat > /usr/local/sbin/pve-init-gnome-rdp.sh <<'EOF'
#!/bin/bash
set -euo pipefail

MARKER="/var/lib/gnome-remote-desktop/.pve-grd-initialized"
ENV_FILE="/etc/pve-grd-init.env"
[ ! -f "${MARKER}" ] || exit 0
command -v grdctl >/dev/null 2>&1 || exit 0

RDP_USER="ubuntu"
RDP_PASS="password"
if [ -f "${ENV_FILE}" ]; then
  # shellcheck disable=SC1090
  . "${ENV_FILE}"
fi

CERT_DIR="/var/lib/gnome-remote-desktop/.local/share/gnome-remote-desktop"
TLS_KEY="${CERT_DIR}/rdp-tls.key"
TLS_CRT="${CERT_DIR}/rdp-tls.crt"

mkdir -p "${CERT_DIR}"
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "${TLS_KEY}" \
  -out "${TLS_CRT}" \
  -days 3650 \
  -subj "/CN=$(hostname -s 2>/dev/null || echo ubuntu-desktop)" >/dev/null 2>&1

if id gnome-remote-desktop >/dev/null 2>&1; then
  chown -R gnome-remote-desktop:gnome-remote-desktop /var/lib/gnome-remote-desktop
fi
chmod 0700 "${CERT_DIR}"
chmod 0600 "${TLS_KEY}"
chmod 0644 "${TLS_CRT}"

grdctl --system rdp set-tls-key "${TLS_KEY}"
grdctl --system rdp set-tls-cert "${TLS_CRT}"
grdctl --system rdp set-credentials "${RDP_USER}" "${RDP_PASS}"
grdctl --system rdp disable-view-only || true
grdctl --system rdp enable

touch "${MARKER}"
rm -f "${ENV_FILE}"
EOF
  chmod 0700 /usr/local/sbin/pve-init-gnome-rdp.sh

  cat > /etc/systemd/system/pve-grd-init.service <<'EOF'
[Unit]
Description=Initialize GNOME Remote Desktop (System RDP 3389) on first boot
After=local-fs.target dbus.service
Before=gnome-remote-desktop.service gdm3.service
ConditionPathExists=!/var/lib/gnome-remote-desktop/.pve-grd-initialized

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/pve-init-gnome-rdp.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target graphical.target
EOF

  systemctl enable pve-grd-init.service || true
  systemctl enable gnome-remote-desktop.service || true

  # 确保不残留破坏 GNOME 50 Wayland 的 Xorg 强制配置
  rm -f /etc/gdm3/daemon.conf
  if [ -f /etc/gdm3/custom.conf ]; then
    sed -i -E 's/^[[:space:]]*WaylandEnable=false/#WaylandEnable=false/' /etc/gdm3/custom.conf || true
    sed -i -E '/^[[:space:]]*DefaultSession=gnome-xorg\.desktop/d' /etc/gdm3/custom.conf || true
  fi

  systemctl enable gdm3 || true
  configure_desktop_common
}

install_desktop_debian_xfce() {
  log "安装 Debian 13 Xfce 轻量桌面环境（完整内核 + LightDM + X11 + xrdp）..."
  # Debian genericcloud 默认使用 linux-image-cloud-amd64，补装完整桌面内核以提供完整图形与外设模块
  DEBIAN_FRONTEND=noninteractive apt-get install -y -o APT::Install-Recommends=true \
    linux-image-amd64 \
    xfce4 \
    xfce4-goodies \
    lightdm \
    lightdm-gtk-greeter \
    xorg \
    dbus-x11 \
    network-manager \
    network-manager-gnome \
    xrdp \
    xorgxrdp \
    mate-polkit \
    desktop-base

  # 确认完整桌面内核已安装到位后，移除精简 cloud 内核，防止 GRUB 默认引导缺少 /dev/dri DRM 驱动的云内核
  local has_full_kernel="false"
  local k
  for k in /boot/vmlinuz-*; do
    [ -e "${k}" ] || continue
    case "${k}" in
      *cloud*) ;;
      *) has_full_kernel="true"; break ;;
    esac
  done
  if [ "${has_full_kernel}" = "true" ]; then
    DEBIAN_FRONTEND=noninteractive apt-get -y purge 'linux-image-*-cloud-amd64' linux-image-cloud-amd64 || true
  fi

  # 附带浏览器便于开箱上网；若仓库临时缺失不阻断构建
  DEBIAN_FRONTEND=noninteractive apt-get install -y firefox-esr firefox-esr-l10n-zh-cn || \
    DEBIAN_FRONTEND=noninteractive apt-get install -y firefox-esr || true

  # 配置 xrdp 直接启动 Xfce 中文会话
  if getent group ssl-cert >/dev/null 2>&1 && id xrdp >/dev/null 2>&1; then
    usermod -aG ssl-cert xrdp || true
  fi

  cat > /etc/skel/.xsession <<'EOF'
export LANG=zh_CN.UTF-8
export LANGUAGE=zh_CN:zh
export GTK_IM_MODULE=ibus
export QT_IM_MODULE=ibus
export XMODIFIERS=@im=ibus
exec startxfce4
EOF
  chmod 0644 /etc/skel/.xsession

  # 兼容新老版本 Debian xrdp 默认会话入口
  if [ -f /etc/xrdp/startwm.sh ] && ! grep -q 'startxfce4' /etc/xrdp/startwm.sh; then
    sed -i 's|^test -x /etc/X11/Xsession.*|export LANG=zh_CN.UTF-8\nexport LANGUAGE=zh_CN:zh\nexec startxfce4|' /etc/xrdp/startwm.sh || true
  fi

  systemctl enable lightdm || true
  systemctl enable xrdp || true
  configure_desktop_common
}

install_extra_python_from_source() {
  if [ "${INSTALL_EXTRA_PYTHON}" != "true" ]; then
    return 0
  fi

  log "源码编译安装最新稳定版 Python ${PYTHON_VERSION}（独立安装至 /opt/python-${PYTHON_VERSION}，不替换系统 python3）..."
  cd /usr/local/src
  curl -fsSLO --retry 3 --retry-delay 2 "https://www.python.org/ftp/python/${PYTHON_VERSION}/Python-${PYTHON_VERSION}.tgz"
  tar -xzf "Python-${PYTHON_VERSION}.tgz"
  cd "/usr/local/src/Python-${PYTHON_VERSION}"
  ./configure --prefix="/opt/python-${PYTHON_VERSION}" --enable-shared --with-ensurepip=install
  make -j"$(nproc)"
  make altinstall

  echo "/opt/python-${PYTHON_VERSION}/lib" > "/etc/ld.so.conf.d/python-${PYTHON_SHORT_VERSION}.conf"
  ldconfig
  ln -sf "/opt/python-${PYTHON_VERSION}/bin/python${PYTHON_SHORT_VERSION}" "/usr/local/bin/python${PYTHON_SHORT_VERSION}"
  ln -sf "/opt/python-${PYTHON_VERSION}/bin/pip${PYTHON_SHORT_VERSION}" "/usr/local/bin/pip${PYTHON_SHORT_VERSION}"
  "/usr/local/bin/python${PYTHON_SHORT_VERSION}" -m pip install --no-cache-dir --upgrade pip setuptools wheel
  cd /
  rm -rf "/usr/local/src/Python-${PYTHON_VERSION}" "/usr/local/src/Python-${PYTHON_VERSION}.tgz"
}

record_peak_disk_usage() {
  printf '\n===== 软件安装完成后的磁盘峰值用量 =====\n'
  df -hT /
  printf '\n===== inode 用量 =====\n'
  df -ih /
  printf '\n===== 关键目录占用 =====\n'
  du -xh -d1 /usr /var /opt /root 2>/dev/null | sort -h || true
  printf '========================================\n\n'
}

customize_apt_system() {
  configure_apt_grub

  apt-get update
  cat > /etc/apt/apt.conf.d/99-template-no-recommends <<'EOF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
EOF

  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    cloud-guest-utils \
    e2fsprogs \
    ca-certificates \
    curl \
    gnupg

  expand_root_filesystem

  if [ "${APPLY_UPDATES}" = "true" ]; then
    log "执行系统安全更新..."
    DEBIAN_FRONTEND=noninteractive apt-get -y full-upgrade
  fi

  sed -i 's|Types: deb deb-src|Types: deb|g' /etc/apt/sources.list.d/*.sources 2>/dev/null || true
  sed -i 's|generate_mirrorlists: true|generate_mirrorlists: false|g' /etc/cloud/cloud.cfg.d/01_debian_cloud.cfg 2>/dev/null || true

  if [ "${REMOVE_SNAPD}" = "true" ]; then
    DEBIAN_FRONTEND=noninteractive apt-get -y purge snapd packagekit packagekit-tools || true
    rm -rf /snap /var/snap /var/lib/snapd /var/cache/snapd
  fi
  apt-get -y clean || true

  install -m 0755 -d /etc/apt/keyrings
  if [ "${INSTALL_DOCKER}" = "true" ]; then
    log "配置 Docker CE 官方 stable APT 源..."
    curl -fsSL --retry 3 "https://download.docker.com/linux/${DOCKER_OS}/gpg" -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    local codename
    # shellcheck disable=SC1091
    codename="$(. /etc/os-release && echo "${VERSION_CODENAME}")"
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${DOCKER_OS} ${codename} stable" \
      > /etc/apt/sources.list.d/docker.list
  fi

  if [ "${INSTALL_NODE}" = "true" ]; then
    log "配置 NodeSource ${NODE_MAJOR}.x LTS APT 源..."
    curl -fsSL --retry 3 "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash -
  fi

  echo 'iperf3 iperf3/start_daemon boolean false' | debconf-set-selections || true
  apt-get update

  log "安装基础运维、网络排障与性能观察工具..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    sudo openssh-server qemu-guest-agent spice-vdagent cloud-init \
    wget curl git vim nano unzip zip rsync pv dos2unix \
    net-tools iproute2 iputils-ping iputils-arping iputils-tracepath \
    traceroute mtr-tiny dnsutils telnet nmap iperf3 tcpdump lsof socat whois \
    htop atop iotop iftop nload sysstat \
    tmux screen bash-completion less most tree jq \
    sshpass ca-certificates gnupg lsb-release \
    python3 python3-pip python3-venv pipx \
    zstd bzip2 xz-utils

  if [ "${INSTALL_NODE}" = "true" ]; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs
  fi

  if [ "${INSTALL_DOCKER}" = "true" ]; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
      docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi

  case "${DESKTOP_FLAVOR}" in
    ubuntu-desktop) install_desktop_ubuntu_gnome ;;
    debian-xfce)    install_desktop_debian_xfce ;;
  esac

  if [ "${INSTALL_EXTRA_PYTHON}" = "true" ]; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
      gcc g++ make cmake pkg-config build-essential \
      libssl-dev zlib1g-dev libbz2-dev libreadline-dev \
      libsqlite3-dev libffi-dev liblzma-dev uuid-dev
    install_extra_python_from_source
  fi

  record_peak_disk_usage

  if [ "${INSTALL_EXTRA_PYTHON}" = "true" ] && [ "${KEEP_BUILD_TOOLS}" != "true" ]; then
    log "清理临时编译工具以缩减模板体积..."
    DEBIAN_FRONTEND=noninteractive apt-get -y purge \
      gcc g++ make cmake pkg-config build-essential \
      libssl-dev zlib1g-dev libbz2-dev libreadline-dev \
      libsqlite3-dev libffi-dev liblzma-dev uuid-dev || true
    apt-get -y autoremove --purge || true
  fi

  update-grub || true

  systemctl enable ssh || true
  systemctl enable qemu-guest-agent || true
  if [ "${INSTALL_DOCKER}" = "true" ]; then
    systemctl enable docker || true
  fi
  if [ "${DESKTOP_FLAVOR}" = "none" ]; then
    systemctl enable serial-getty@ttyS0.service || true
    systemctl enable serial-getty@ttyS1.service || true
  fi

  apt-get -y autoremove --purge || true
  apt-get -y clean || true
  rm -rf /var/lib/apt/lists/* /var/cache/apt/*
}

customize_dnf_system() {
  log "初始化 RHEL 系（DNF）环境与根分区扩容..."
  # 固化原镜像真实内核启动参数到 /etc/kernel/cmdline：
  # 在 libguestfs 环境下 dnf upgrade 升级内核时，若无 /etc/kernel/cmdline，
  # kernel-install 会从 /proc/cmdline 复制 libguestfs 救援盘的 root=UUID 导致真机无法启动。
  local orig_cmdline=""
  orig_cmdline="$(awk '/^options / {sub(/^options /, ""); if ($0 !~ /guestfs_network=/) {print; exit}}' /boot/loader/entries/*.conf 2>/dev/null || true)"
  if [ -z "${orig_cmdline}" ]; then
    local root_uuid=""
    root_uuid="$(findmnt -n -o UUID / 2>/dev/null || true)"
    if [ -n "${root_uuid}" ]; then
      orig_cmdline="console=ttyS0,115200n8 no_timer_check root=UUID=${root_uuid} ro"
    fi
  fi
  if [ -n "${orig_cmdline}" ]; then
    mkdir -p /etc/kernel
    case "${orig_cmdline}" in
      *net.ifnames=0*) echo "${orig_cmdline}" > /etc/kernel/cmdline ;;
      *) echo "${orig_cmdline} net.ifnames=0 biosdevname=0" > /etc/kernel/cmdline ;;
    esac
    log "已固化 /etc/kernel/cmdline：$(cat /etc/kernel/cmdline)"
  fi

  # Rocky/AlmaLinux 云镜像默认自带 curl-minimal，不重复安装 curl 避免包冲突
  dnf install -y cloud-utils-growpart xfsprogs e2fsprogs ca-certificates || true
  command -v curl >/dev/null 2>&1 || dnf install -y --allowerasing curl
  expand_root_filesystem

  if [ "${APPLY_UPDATES}" = "true" ]; then
    log "执行系统安全更新..."
    dnf upgrade -y
  fi

  # 启用 EPEL 仓库以提供 htop/iperf3/iotop/nload/sshpass 等运维工具
  dnf install -y epel-release || true

  # 配置 PVE NoCloud 网卡命名兼容性（使用 grubby 同时兼容 BIOS 与 UEFI BLS）
  if command -v grubby >/dev/null 2>&1; then
    grubby --update-kernel=ALL --args="net.ifnames=0 biosdevname=0" || true
  fi

  if [ "${INSTALL_DOCKER}" = "true" ]; then
    log "配置 Docker CE 官方 stable RPM 源..."
    curl -fsSL --retry 3 "https://download.docker.com/linux/${DOCKER_OS}/docker-ce.repo" \
      -o /etc/yum.repos.d/docker-ce.repo
  fi

  if [ "${INSTALL_NODE}" = "true" ]; then
    log "配置 NodeSource ${NODE_MAJOR}.x LTS RPM 源..."
    curl -fsSL --retry 3 "https://rpm.nodesource.com/setup_${NODE_MAJOR}.x" | bash -
  fi

  log "安装基础运维、网络排障与性能观察工具..."
  dnf install -y \
    sudo openssh-server qemu-guest-agent cloud-init \
    wget git vim-enhanced nano unzip zip rsync \
    net-tools iproute iputils traceroute mtr bind-utils nmap tcpdump lsof socat whois \
    sysstat tmux bash-completion less tree jq \
    ca-certificates python3 python3-pip \
    zstd bzip2 xz

  # EPEL / 可选运维工具逐项容错安装，避免个别小工具在 EL10 EPEL 尚未上架而阻断整包构建
  local optional_pkg
  for optional_pkg in htop atop iotop iftop nload iperf3 sshpass screen pv dos2unix telnet spice-vdagent; do
    dnf install -y "${optional_pkg}" || log "提示：可选包 ${optional_pkg} 当前仓库不可用，已跳过。"
  done

  if [ "${INSTALL_NODE}" = "true" ]; then
    dnf install -y nodejs
  fi

  if [ "${INSTALL_DOCKER}" = "true" ]; then
    dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi

  if [ "${INSTALL_EXTRA_PYTHON}" = "true" ]; then
    local build_pkgs=(
      gcc gcc-c++ make cmake pkgconfig
      openssl-devel zlib-devel bzip2-devel readline-devel
      sqlite-devel libffi-devel xz-devel libuuid-devel
    )
    dnf install -y "${build_pkgs[@]}"
    install_extra_python_from_source
  fi

  record_peak_disk_usage

  if [ "${INSTALL_EXTRA_PYTHON}" = "true" ] && [ "${KEEP_BUILD_TOOLS}" != "true" ]; then
    log "清理临时编译工具以缩减模板体积..."
    dnf remove -y gcc gcc-c++ make cmake openssl-devel bzip2-devel readline-devel sqlite-devel libffi-devel xz-devel libuuid-devel || true
    dnf autoremove -y || true
  fi

  systemctl enable sshd || true
  systemctl enable qemu-guest-agent || true
  if [ "${INSTALL_DOCKER}" = "true" ]; then
    systemctl enable docker || true
  fi
  systemctl enable serial-getty@ttyS0.service || true

  dnf autoremove -y || true
  dnf clean all || true
  rm -rf /var/cache/dnf/* /var/cache/yum/*
}

verify_installed_versions() {
  log "校验已安装组件版本："
  python3 --version || true
  if [ "${INSTALL_EXTRA_PYTHON}" = "true" ]; then
    "/usr/local/bin/python${PYTHON_SHORT_VERSION}" --version
  fi
  if [ "${INSTALL_NODE}" = "true" ]; then
    node --version
  fi
  if [ "${INSTALL_DOCKER}" = "true" ]; then
    docker --version
  fi
}

cleanup_template_state() {
  log "清理模板临时状态、SSH 主机密钥与 machine-id..."
  # 凡安装了 NetworkManager 的系统（桌面版与 RHEL 系）均统一使用基于 MAC 的 DHCPv4/DHCPv6 标识
  if [ -d /etc/NetworkManager ]; then
    mkdir -p /etc/NetworkManager/conf.d
    cat > /etc/NetworkManager/conf.d/99-pve-duid-ll.conf <<'EOF'
[connection]
ipv4.dhcp-client-id=mac
ipv6.dhcp-duid=ll
EOF
  fi

  if [ "${CLEAN_DOCS}" = "true" ]; then
    rm -rf /usr/share/doc/* /usr/share/man/* /usr/share/info/* /tmp/* /var/tmp/*
  fi

  cloud-init clean --logs || true
  rm -rf /var/lib/cloud/instances/* /var/lib/cloud/instance
  rm -f /etc/netplan/50-cloud-init.yaml
  # 清理 SSH 主机密钥与 machine-id，防止克隆出的多台 VM 冲突
  # 注意：此步骤之后严禁再次调用 virt-customize，否则其默认会重新回写固定 /etc/machine-id
  rm -f /etc/ssh/ssh_host_*
  rm -f /var/log/*.log /var/log/cloud-init*.log
  : > /etc/machine-id
  chmod 0644 /etc/machine-id
  rm -f /var/lib/dbus/machine-id

  # RHEL 系在镜像内部使用自身 policycoreutils 的 setfiles 离线全盘打标，
  # 避免 Debian/Ubuntu 宿主机的 libguestfs --selinux-relabel 不兼容 RHEL 策略导致 Enforcing 下 SSH 失败。
  if [ "${PKG_MANAGER}" = "dnf" ] && [ -x /sbin/setfiles ] && [ -f /etc/selinux/targeted/contexts/files/file_contexts ]; then
    log "执行离线 SELinux 全盘安全上下文打标（保持 Enforcing 模式）..."
    /sbin/setfiles -F -e /proc -e /sys -e /dev -e /run /etc/selinux/targeted/contexts/files/file_contexts / || true
    rm -f /.autorelabel
  fi
}

configure_common_identity_and_ssh
case "${PKG_MANAGER}" in
  apt) customize_apt_system ;;
  dnf) customize_dnf_system ;;
  *)
    echo "不支持的包管理器：${PKG_MANAGER}" >&2
    exit 1
    ;;
esac
verify_installed_versions
cleanup_template_state
GUEST_EOF

chmod +x "${GUEST_SCRIPT}"

# 按宿主机总内存自适应 libguestfs appliance 内存，避免 4G 内存开发机 OOM
if [ -z "${GUEST_MEMSIZE:-}" ]; then
  host_mem_mb="$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 4096)"
  if [ "${host_mem_mb}" -ge 6144 ]; then
    GUEST_MEMSIZE=4096
  else
    GUEST_MEMSIZE=2048
  fi
fi

CUSTOMIZE_ARGS=(
  -a "${WORK_IMAGE}"
  --memsize "${GUEST_MEMSIZE}"
  --smp 2
  --upload "${GUEST_SCRIPT}:/tmp/pve-customize-guest.sh"
  --run-command "bash /tmp/pve-customize-guest.sh"
  --run-command "rm -f /tmp/pve-customize-guest.sh"
)

run_privileged env LIBGUESTFS_BACKEND="${LIBGUESTFS_BACKEND}" virt-customize "${CUSTOMIZE_ARGS[@]}"
rm -f "${GUEST_SCRIPT}"

# -----------------------------
# 7. 检查并压缩镜像
# -----------------------------
echo "[5/8] 检查工作镜像信息..."
qemu-img info "${WORK_IMAGE}"

echo "[6/8] 压缩镜像..."
rm -f "${FINAL_IMAGE}"
# 桌面版虚拟磁盘较大，优先使用 GitHub runner 上通常更宽裕的 /mnt 作为临时目录。
if [ -z "${SPARSIFY_TMPDIR:-}" ]; then
  if [ -d /mnt ] && [ -w /mnt ]; then
    SPARSIFY_TMPDIR="/mnt/pve-cloud-sparsify/${IMAGE_ID}"
  else
    SPARSIFY_TMPDIR="${WORKDIR}/sparsify-tmp"
  fi
fi
mkdir -p "${SPARSIFY_TMPDIR}"
echo "virt-sparsify TMPDIR：${SPARSIFY_TMPDIR}"
df -h /tmp "${SPARSIFY_TMPDIR}" || true
# virt-sparsify 对 /tmp 空间的估算会偏保守；忽略预检查，真实空间不足时复制阶段仍会失败。
run_privileged env TMPDIR="${SPARSIFY_TMPDIR}" LIBGUESTFS_BACKEND="${LIBGUESTFS_BACKEND}" \
  virt-sparsify --check-tmpdir=ignore --compress "${WORK_IMAGE}" "${FINAL_IMAGE}"

run_privileged chown "$(id -u):$(id -g)" "${FINAL_IMAGE}"
run_privileged rm -rf "${SPARSIFY_TMPDIR}"

# -----------------------------
# 8. 生成校验文件与结果摘要
# -----------------------------
echo "[7/8] 最终镜像信息与 SHA256 校验..."
qemu-img info "${FINAL_IMAGE}"
(
  cd "$(dirname "${FINAL_IMAGE}")"
  sha256sum "$(basename "${FINAL_IMAGE}")" | tee "$(basename "${FINAL_IMAGE}").sha256"
)

echo "[8/8] 构建完成"
echo "============================================================"
echo "PVE Cloud Image 定制完成"
echo "镜像 ID：${IMAGE_ID}"
echo "最终镜像路径：${FINAL_IMAGE}"
echo "默认 root 密码：${PASSWORD_DISPLAY}"
echo "SSH：22"
if [ "${INSTALL_DOCKER}" = "true" ]; then
  echo "Docker：已安装（官方 stable 最新版）"
else
  echo "Docker：未安装"
fi
if [ "${INSTALL_NODE}" = "true" ]; then
  echo "Node.js：${NODE_MAJOR}.x LTS"
else
  echo "Node.js：未安装"
fi
if [ "${DESKTOP_FLAVOR}" != "none" ]; then
  echo "桌面环境：${DESKTOP_FLAVOR}（推荐桌面默认用户：${DEFAULT_DESKTOP_USER}）"
else
  echo "桌面环境：未安装"
fi
if [ "${INSTALL_EXTRA_PYTHON}" = "true" ]; then
  echo "额外 Python：/usr/local/bin/python${PYTHON_SHORT_VERSION} (${PYTHON_VERSION})"
else
  echo "额外 Python：未安装"
fi
echo "SHA256：${FINAL_IMAGE}.sha256"
echo "============================================================"
