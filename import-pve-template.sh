#!/bin/bash
# ============================================================
# PVE 模板一键导入脚本
#
# 在 PVE 主机上运行，自动完成：
# 1. 获取最新 GitHub Release（优先免 API 限流重定向，API 兜底）
# 2. 自动校验本地镜像缓存，支持单文件与分卷合并，合并后自动清理分卷
# 3. 自动识别 PVE 存储（兼容 LVM-thin / ZFS / Ceph / Dir / NFS / CIFS）
# 4. 自动创建 VM、按真实 unused0 卷路径导入磁盘、配置 Cloud-init 并转为模板
#
# 最短交互用法：
#   bash <(wget -qO- https://raw.githubusercontent.com/vbskycn/proxmox-templates/main/import-pve-template.sh)
#
# 非交互示例：
#   ASSUME_YES=true IMAGE_ID=debian13desktop VMID=9113 bash import-pve-template.sh
# ============================================================

set -euo pipefail

REPO="${REPO:-vbskycn/proxmox-templates}"
RELEASE_TAG="${RELEASE_TAG:-}"
IMAGE_DIR="${IMAGE_DIR:-/root/cloud-image}"
ROOT_PASSWORD="${ROOT_PASSWORD:-password}"
BRIDGE="${BRIDGE:-vmbr0}"
MEMORY="${MEMORY:-}"
CORES="${CORES:-2}"
CIUSER="${CIUSER:-}"
IPCONFIG0="${IPCONFIG0:-ip=dhcp}"
NAMESERVER="${NAMESERVER:-}"
SSHKEYS="${SSHKEYS:-}"
STORAGE="${STORAGE:-}"
VMID="${VMID:-}"
NAME="${NAME:-}"
VGA="${VGA:-}"
SERIAL="${SERIAL:-}"
TABLET="${TABLET:-}"
IMAGE_ID="${IMAGE_ID:-}"
ASSUME_YES="${ASSUME_YES:-false}"
KEEP_PARTS="${KEEP_PARTS:-false}"

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "缺少命令：$1" >&2
    exit 1
  fi
}

need_cmd qm
need_cmd pvesm
need_cmd awk
need_cmd sha256sum

if command -v wget >/dev/null 2>&1; then
  DOWNLOAD_CMD="wget"
elif command -v curl >/dev/null 2>&1; then
  DOWNLOAD_CMD="curl"
else
  echo "缺少 wget 或 curl，无法下载镜像。" >&2
  exit 1
fi

download_to() {
  local url="$1"
  local output="$2"
  if [ "${DOWNLOAD_CMD}" = "wget" ]; then
    wget --tries=3 --timeout=30 -O "${output}" "${url}"
  else
    curl -fL --retry 3 --retry-delay 2 "${url}" -o "${output}"
  fi
}

fetch_text() {
  local url="$1"
  if [ "${DOWNLOAD_CMD}" = "wget" ]; then
    wget -qO- --timeout=20 "${url}"
  else
    curl -fsL --max-time 20 "${url}"
  fi
}

# 优先通过 releases/latest 的 302 跳转地址解析标签，绕过 GitHub 匿名 API 60次/小时限流
get_latest_release() {
  if [ -n "${RELEASE_TAG}" ]; then
    return
  fi

  local latest_url="https://github.com/${REPO}/releases/latest"
  local effective_url=""

  if command -v curl >/dev/null 2>&1; then
    effective_url="$(curl -fsIL -o /dev/null -w '%{url_effective}' "${latest_url}" 2>/dev/null || true)"
  elif command -v wget >/dev/null 2>&1; then
    effective_url="$(wget --spider --max-redirect=5 -S "${latest_url}" 2>&1 | awk '/^[[:space:]]*Location:/ {url=$2} END {print url}' | tr -d '\r' || true)"
  fi

  if [[ "${effective_url}" == */releases/tag/* ]]; then
    RELEASE_TAG="${effective_url##*/releases/tag/}"
    RELEASE_TAG="${RELEASE_TAG%%[?#]*}"
  fi

  # 兜底走 GitHub REST API
  if [ -z "${RELEASE_TAG}" ]; then
    RELEASE_TAG="$(fetch_text "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n1 || true)"
  fi

  if [ -z "${RELEASE_TAG}" ]; then
    echo "无法获取最新 Release 标签，请检查网络，或手动指定 RELEASE_TAG 后重试。" >&2
    exit 1
  fi
}

select_storage() {
  if [ -n "${STORAGE}" ]; then
    return
  fi

  if pvesm status | awk 'NR>1 {print $1}' | grep -qx "local-lvm"; then
    STORAGE="local-lvm"
  else
    STORAGE="$(pvesm status --content images 2>/dev/null | awk 'NR==2 {print $1}')"
    if [ -z "${STORAGE}" ]; then
      STORAGE="$(pvesm status --content rootdir 2>/dev/null | awk 'NR==2 {print $1}')"
    fi
  fi

  if [ -z "${STORAGE}" ]; then
    echo "无法自动识别 PVE 存储名，请设置 STORAGE 后重试。" >&2
    pvesm status || true
    exit 1
  fi
}

set_image_profile() {
  case "${IMAGE_ID}" in
    debian12)
      IMAGE="debian-12-genericcloud-amd64-pve-custom.qcow2"
      NAME="${NAME:-debian-12-dev-template}"
      VMID="${VMID:-9012}"
      MEMORY="${MEMORY:-2048}"
      CIUSER="${CIUSER:-root}"
      VGA="${VGA:-serial0}"
      SERIAL="${SERIAL:-true}"
      TABLET="${TABLET:-false}"
      ;;
    debian13)
      IMAGE="debian-13-genericcloud-amd64-pve-custom.qcow2"
      NAME="${NAME:-debian-13-dev-template}"
      VMID="${VMID:-9013}"
      MEMORY="${MEMORY:-2048}"
      CIUSER="${CIUSER:-root}"
      VGA="${VGA:-serial0}"
      SERIAL="${SERIAL:-true}"
      TABLET="${TABLET:-false}"
      ;;
    debian13desktop)
      IMAGE="debian-13-desktop-xfce-amd64-pve-custom.qcow2"
      NAME="${NAME:-debian-13-desktop-template}"
      VMID="${VMID:-9113}"
      MEMORY="${MEMORY:-2048}"
      CIUSER="${CIUSER:-debian}"
      VGA="${VGA:-virtio,memory=64}"
      SERIAL="${SERIAL:-false}"
      TABLET="${TABLET:-true}"
      ;;
    ubuntu2404)
      IMAGE="ubuntu-24.04-server-cloudimg-amd64-pve-custom.qcow2"
      NAME="${NAME:-ubuntu-24.04-dev-template}"
      VMID="${VMID:-9024}"
      MEMORY="${MEMORY:-2048}"
      CIUSER="${CIUSER:-root}"
      VGA="${VGA:-serial0}"
      SERIAL="${SERIAL:-true}"
      TABLET="${TABLET:-false}"
      ;;
    ubuntu2604)
      IMAGE="ubuntu-26.04-server-cloudimg-amd64-pve-custom.qcow2"
      NAME="${NAME:-ubuntu-26.04-dev-template}"
      VMID="${VMID:-9026}"
      MEMORY="${MEMORY:-2048}"
      CIUSER="${CIUSER:-root}"
      VGA="${VGA:-serial0}"
      SERIAL="${SERIAL:-true}"
      TABLET="${TABLET:-false}"
      ;;
    ubuntu2604desktop)
      IMAGE="ubuntu-26.04-desktop-cloudimg-amd64-pve-custom.qcow2"
      NAME="${NAME:-ubuntu-26.04-desktop-template}"
      VMID="${VMID:-9126}"
      MEMORY="${MEMORY:-4096}"
      CIUSER="${CIUSER:-ubuntu}"
      VGA="${VGA:-virtio,memory=64}"
      SERIAL="${SERIAL:-false}"
      TABLET="${TABLET:-true}"
      ;;
    rocky9)
      IMAGE="rocky-9-genericcloud-amd64-pve-custom.qcow2"
      NAME="${NAME:-rocky-9-dev-template}"
      VMID="${VMID:-9039}"
      MEMORY="${MEMORY:-2048}"
      CIUSER="${CIUSER:-root}"
      VGA="${VGA:-serial0}"
      SERIAL="${SERIAL:-true}"
      TABLET="${TABLET:-false}"
      ;;
    rocky10)
      IMAGE="rocky-10-genericcloud-amd64-pve-custom.qcow2"
      NAME="${NAME:-rocky-10-dev-template}"
      VMID="${VMID:-9040}"
      MEMORY="${MEMORY:-2048}"
      CIUSER="${CIUSER:-root}"
      VGA="${VGA:-serial0}"
      SERIAL="${SERIAL:-true}"
      TABLET="${TABLET:-false}"
      ;;
    almalinux9)
      IMAGE="almalinux-9-genericcloud-amd64-pve-custom.qcow2"
      NAME="${NAME:-almalinux-9-dev-template}"
      VMID="${VMID:-9049}"
      MEMORY="${MEMORY:-2048}"
      CIUSER="${CIUSER:-root}"
      VGA="${VGA:-serial0}"
      SERIAL="${SERIAL:-true}"
      TABLET="${TABLET:-false}"
      ;;
    *)
      echo "不支持的 IMAGE_ID：${IMAGE_ID}" >&2
      echo "可选值：debian12 debian13 debian13desktop ubuntu2404 ubuntu2604 ubuntu2604desktop rocky9 rocky10 almalinux9" >&2
      exit 1
      ;;
  esac
}

choose_image_interactive() {
  if [ -n "${IMAGE_ID}" ]; then
    return
  fi

  cat <<'EOF'
请选择要创建的 PVE 模板：
  1) Debian 12 服务器版
  2) Debian 13 服务器版（默认）
  3) Debian 13 Xfce 轻量桌面版（X11 + xrdp + 中文，2G 内存流畅）
  4) Ubuntu 24.04 LTS 服务器版
  5) Ubuntu 26.04 LTS 服务器版
  6) Ubuntu 26.04 LTS GNOME 桌面版（Wayland + 原生 RDP + 中文）
  7) Rocky Linux 9 服务器版
  8) Rocky Linux 10 服务器版（需宿主机 CPU 支持 x86-64-v3）
  9) AlmaLinux 9 服务器版
EOF
  read -r -p "请输入序号 [2]: " choice
  choice="${choice:-2}"
  case "${choice}" in
    1) IMAGE_ID="debian12" ;;
    2) IMAGE_ID="debian13" ;;
    3) IMAGE_ID="debian13desktop" ;;
    4) IMAGE_ID="ubuntu2404" ;;
    5) IMAGE_ID="ubuntu2604" ;;
    6) IMAGE_ID="ubuntu2604desktop" ;;
    7) IMAGE_ID="rocky9" ;;
    8) IMAGE_ID="rocky10" ;;
    9) IMAGE_ID="almalinux9" ;;
    *) echo "无效选择：${choice}" >&2; exit 1 ;;
  esac
}

prompt_defaults() {
  if [ "${ASSUME_YES}" = "true" ] || [ ! -t 0 ]; then
    return
  fi

  read -r -p "VMID [${VMID}]: " input
  VMID="${input:-${VMID}}"

  read -r -p "模板名称 [${NAME}]: " input
  NAME="${input:-${NAME}}"

  read -r -p "PVE 存储名，留空自动识别 [${STORAGE:-auto}]: " input
  STORAGE="${input:-${STORAGE}}"

  read -r -p "Cloud-init 默认用户 [${CIUSER}]: " input
  CIUSER="${input:-${CIUSER}}"

  read -r -p "网络桥接 [${BRIDGE}]: " input
  BRIDGE="${input:-${BRIDGE}}"

  read -r -p "Cloud-init IP 配置 [${IPCONFIG0}]: " input
  IPCONFIG0="${input:-${IPCONFIG0}}"

  read -r -p "DNS 服务器，留空不单独设置 [${NAMESERVER:-empty}]: " input
  NAMESERVER="${input:-${NAMESERVER}}"
}

verify_image_sha256() {
  awk -v image="${IMAGE}" '{print $1 "  " image}' "${IMAGE}.sha256" | sha256sum -c -
}

download_image() {
  local base_url="https://github.com/${REPO}/releases/download/${RELEASE_TAG}"

  mkdir -p "${IMAGE_DIR}"
  cd "${IMAGE_DIR}"

  echo "下载 SHA256：${IMAGE}.sha256"
  download_to "${base_url}/${IMAGE}.sha256" "${IMAGE}.sha256"

  # 若本地已有同名镜像且哈希一致，直接复用，避免重复下载数 GB 文件
  if [ -f "${IMAGE}" ] && verify_image_sha256 >/dev/null 2>&1; then
    echo "本地镜像已存在且 SHA256 校验通过，跳过下载：${IMAGE_DIR}/${IMAGE}"
    return
  fi

  echo "下载镜像：${IMAGE}"
  if download_to "${base_url}/${IMAGE}" "${IMAGE}.tmp"; then
    mv -f "${IMAGE}.tmp" "${IMAGE}"
  else
    rm -f "${IMAGE}.tmp"
    echo "完整镜像不存在或下载失败，尝试下载分卷..."
    rm -f "${IMAGE}" "${IMAGE}.part-"*
    local part=0
    while true; do
      local part_name
      part_name="$(printf '%s.part-%03d' "${IMAGE}" "${part}")"
      if ! download_to "${base_url}/${part_name}" "${part_name}"; then
        rm -f "${part_name}"
        break
      fi
      part=$((part + 1))
    done
    if [ "${part}" -eq 0 ]; then
      echo "无法下载镜像或分卷：${IMAGE}" >&2
      exit 1
    fi
    echo "合并 ${part} 个分卷至 ${IMAGE}..."
    cat "${IMAGE}.part-"* > "${IMAGE}"
  fi

  verify_image_sha256

  # 校验通过后默认清理分卷文件，避免占满 PVE 宿主机根分区
  if [ "${KEEP_PARTS}" != "true" ]; then
    rm -f "${IMAGE}.part-"*
  fi
}

create_template() {
  if qm status "${VMID}" >/dev/null 2>&1; then
    echo "VMID ${VMID} 已存在，请换一个 VMID 或先删除旧 VM。" >&2
    exit 1
  fi

  local created_vm="false"
  cleanup_on_error() {
    if [ "${created_vm}" = "true" ]; then
      echo "模板创建中途失败，正在清理未完成的 VM ${VMID}..." >&2
      qm destroy "${VMID}" --purge 1 >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_on_error ERR

  local qm_args=(
    create "${VMID}"
    --machine q35
    --cpu cputype=host
    --name "${NAME}"
    --scsi2 "${STORAGE}:cloudinit"
    --scsihw virtio-scsi-single
    --net0 "virtio,bridge=${BRIDGE}"
    --agent "1,fstrim_cloned_disks=1"
    --ostype l26
    --memory "${MEMORY}"
    --cores "${CORES}"
  )

  if [ "${SERIAL}" = "true" ]; then
    qm_args+=(--serial0 socket --vga serial0)
  else
    qm_args+=(--vga "${VGA}")
  fi

  if [ "${TABLET}" = "true" ]; then
    qm_args+=(--tablet 1)
  fi

  qm "${qm_args[@]}"
  created_vm="true"

  qm importdisk "${VMID}" "${IMAGE_DIR}/${IMAGE}" "${STORAGE}"

  # 从 qm config 动态读取 unused0 的真实卷 ID，兼容 LVM-thin / ZFS / Ceph / Dir / NFS / CIFS
  local disk_ref
  disk_ref="$(qm config "${VMID}" | awk '/^unused0:/ {print $2; exit}')"
  if [ -z "${disk_ref}" ]; then
    echo "无法从 qm config ${VMID} 中读取导入后的磁盘卷（unused0）。" >&2
    exit 1
  fi

  qm set "${VMID}" --scsi0 "${disk_ref},discard=on,ssd=1"
  qm set "${VMID}" --boot order=scsi0
  qm set "${VMID}" --ipconfig0 "${IPCONFIG0}"
  qm set "${VMID}" --ciuser "${CIUSER}"
  qm set "${VMID}" --cipassword "${ROOT_PASSWORD}"

  if [ -n "${NAMESERVER}" ]; then
    qm set "${VMID}" --nameserver "${NAMESERVER}"
  fi

  if [ -n "${SSHKEYS}" ]; then
    qm set "${VMID}" --sshkeys "${SSHKEYS}"
  fi

  qm template "${VMID}"
  created_vm="false"
  trap - ERR
}

choose_image_interactive
set_image_profile
prompt_defaults
select_storage
get_latest_release

cat <<EOF
============================================================
PVE 模板导入配置
Release：${RELEASE_TAG}
镜像 ID：${IMAGE_ID}
镜像文件：${IMAGE}
VMID：${VMID}
模板名：${NAME}
存储：${STORAGE}
内存：${MEMORY} MB
CPU：${CORES} 核
显示：${VGA}
默认用户：${CIUSER}
网络：${BRIDGE}
IP 配置：${IPCONFIG0}
DNS：${NAMESERVER:-未单独设置}
============================================================
EOF

if [ "${ASSUME_YES}" != "true" ] && [ -t 0 ]; then
  read -r -p "确认创建模板？[Y/n]: " confirm
  confirm="${confirm:-Y}"
  case "${confirm}" in
    Y|y|YES|yes) ;;
    *) echo "已取消。"; exit 0 ;;
  esac
fi

download_image
create_template

echo "============================================================"
echo "模板创建完成：${VMID} / ${NAME}"
echo "Cloud-init 默认登录：${CIUSER} / ${ROOT_PASSWORD}"
if [ "${CIUSER}" != "root" ]; then
  echo "SSH root 登录同样可用：root / ${ROOT_PASSWORD}"
fi
if [ "${IMAGE_ID}" = "debian13desktop" ]; then
  echo "桌面版提示（Debian 13 Xfce）："
  echo "  - PVE 控制台（noVNC）可直接用 ${CIUSER} / ${ROOT_PASSWORD} 登录中文桌面。"
  echo "  - Windows 远程桌面（RDP 3389 端口）已开箱就绪，直接连接虚拟机 IP 即可。"
elif [ "${IMAGE_ID}" = "ubuntu2604desktop" ]; then
  echo "桌面版提示（Ubuntu 26.04 GNOME）："
  echo "  - PVE 控制台（noVNC）可直接用 ${CIUSER} / ${ROOT_PASSWORD} 登录原生 Wayland 中文桌面。"
  echo "  - 如需远程桌面，进入桌面后在「设置 -> 系统 -> 远程桌面」一键开启原生 RDP。"
fi
if [ "${IMAGE_ID}" = "rocky10" ]; then
  echo "提示：Rocky Linux 10 要求 PVE 宿主机 CPU 支持 x86-64-v3（且 VM CPU 类型保持 host）。"
fi
echo "克隆测试示例：qm clone ${VMID} 101 --name test-${IMAGE_ID} --full 1 --storage ${STORAGE}"
echo "============================================================"
