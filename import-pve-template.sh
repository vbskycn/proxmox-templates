#!/bin/bash
# ============================================================
# PVE 模板一键导入与安全更新脚本
#
# 在 PVE 主机上运行，自动完成：
# 1. 获取最新 GitHub Release（优先免 API 限流重定向，API 兜底）
# 2. 下载前预检目标 VMID：严禁覆盖普通业务 VM，已有旧模板可安全更新
# 3. 写入版本备注元数据，支持自动对比版本跳过已是最新、或一键批量更新全部已有模板
# 4. 自动校验本地镜像缓存，支持单文件与分卷合并，合并后自动清理分卷
# 5. 先下后换（校验通过后再替换旧模板），动态读取 unused0 兼容全 PVE 存储
#
# 最短交互用法：
#   bash <(wget -qO- https://raw.githubusercontent.com/vbskycn/proxmox-templates/main/import-pve-template.sh)
#
# 一键更新本机全部已安装的本仓库模板：
#   bash <(wget -qO- https://raw.githubusercontent.com/vbskycn/proxmox-templates/main/import-pve-template.sh) --update-all -y
#
# 非交互更新/创建单个模板：
#   ASSUME_YES=true UPDATE_EXISTING=true IMAGE_ID=debian13desktop bash import-pve-template.sh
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
UPDATE_EXISTING="${UPDATE_EXISTING:-false}"
UPDATE_ALL="${UPDATE_ALL:-false}"
FORCE_UPDATE="${FORCE_UPDATE:-false}"

for arg in "$@"; do
  case "${arg}" in
    --update)
      UPDATE_EXISTING="true"
      ;;
    --update-all)
      UPDATE_ALL="true"
      UPDATE_EXISTING="true"
      ;;
    --force)
      FORCE_UPDATE="true"
      UPDATE_EXISTING="true"
      ;;
    -y|--yes)
      ASSUME_YES="true"
      ;;
    -h|--help)
      cat <<'EOF'
用法：
  bash import-pve-template.sh [选项]

选项：
  --update        若目标 VMID 已存在旧模板，允许安全更新覆盖（绝不覆盖普通 VM）
  --update-all    自动扫描并更新本机所有已安装的本仓库模板（保留原存储/网桥/配置）
  --force         即使模板已是最新 Release 版本也强制重建
  -y, --yes       非交互确认（等价 ASSUME_YES=true）
  -h, --help      显示帮助

常用环境变量：
  IMAGE_ID=<id>           debian12 debian13 debian13desktop ubuntu2404 ubuntu2604 ubuntu2604desktop rocky9 rocky10 almalinux9
  RELEASE_TAG=<tag>       指定 Release 标签（留空自动获取最新）
  VMID=<id>               指定模板 VMID
  STORAGE=<name>          指定 PVE 存储名（留空自动识别）
  UPDATE_EXISTING=true    允许覆盖更新已存在的同 VMID 模板
  UPDATE_ALL=true         批量更新本机全部已安装的本仓库模板
  FORCE_UPDATE=true       强制重建已是最新版本的模板
  ASSUME_YES=true         非交互模式
EOF
      exit 0
      ;;
    *)
      echo "不支持的参数：${arg}（使用 --help 查看帮助）" >&2
      exit 1
      ;;
  esac
done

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

# 解码 PVE qm config description 中的 URL 编码（如 %0A / %20 / %3A）
urldecode_desc() {
  local raw="$1"
  raw="${raw//\\/\\\\}"
  raw="${raw//+/ }"
  # 仅将合法的 %XX 十六进制序列转为 \xXX 供 printf '%b' 解码
  local encoded
  encoded="$(printf '%s' "${raw}" | sed -E 's/%([0-9A-Fa-f]{2})/\\x\1/g')"
  printf '%b' "${encoded}"
}

get_vm_config_field() {
  local cfg="$1"
  local key="$2"
  printf '%s\n' "${cfg}" | awk -v k="${key}:" '$1 == k {sub(/^[^ ]+ /, ""); print; exit}'
}

get_template_meta_field() {
  local cfg="$1"
  local field="$2"
  local desc_raw
  desc_raw="$(get_vm_config_field "${cfg}" "description")"
  [ -n "${desc_raw}" ] || return 0
  urldecode_desc "${desc_raw}" | awk -v k="${field}:" '$1 == k {sub(/^[^ ]+ /, ""); gsub(/\r/, ""); print; exit}'
}

is_template_config() {
  local cfg="$1"
  printf '%s\n' "${cfg}" | grep -Eq '^template:[[:space:]]*1([[:space:]]|$)'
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

# 兼容识别旧版未写 description 元数据的默认模板
guess_legacy_image_id() {
  local vmid="$1"
  local name="$2"
  case "${vmid}:${name}" in
    9012:debian-12-*)       echo "debian12" ;;
    9013:debian-13-*)       echo "debian13" ;;
    9113:debian-13-*)       echo "debian13desktop" ;;
    9024:ubuntu-24.04-*)    echo "ubuntu2404" ;;
    9026:ubuntu-26.04-*)    echo "ubuntu2604" ;;
    9126:ubuntu-26.04-*)    echo "ubuntu2604desktop" ;;
    9039:rocky-9-*)         echo "rocky9" ;;
    9040:rocky-10-*)        echo "rocky10" ;;
    9049:almalinux-9-*)     echo "almalinux9" ;;
    *)                      echo "" ;;
  esac
}

choose_image_interactive() {
  if [ "${UPDATE_ALL}" = "true" ] || [ -n "${IMAGE_ID}" ]; then
    return
  fi

  cat <<'EOF'
请选择要执行的操作：
  0) 更新本机所有已安装的本仓库模板（保留原存储/网桥等配置）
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
    0) UPDATE_ALL="true"; UPDATE_EXISTING="true" ;;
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

# 下载前预检目标 VMID：严禁覆盖普通 VM；已有旧模板时按策略决定更新或跳过
# 返回值：0=允许继续（REPLACING_TEMPLATE 标识是否覆盖），2=已是最新版本跳过
preflight_target_vmid() {
  REPLACING_TEMPLATE="false"
  EXISTING_RELEASE_TAG=""

  if ! qm status "${VMID}" >/dev/null 2>&1; then
    return 0
  fi

  local cfg
  cfg="$(qm config "${VMID}")"
  if ! is_template_config "${cfg}"; then
    echo "拒绝覆盖：VMID ${VMID} 是一台普通虚拟机（非模板），为防止误删业务数据已中止。请更换 VMID。" >&2
    exit 1
  fi

  local old_name
  old_name="$(get_vm_config_field "${cfg}" "name")"
  EXISTING_RELEASE_TAG="$(get_template_meta_field "${cfg}" "release_tag")"

  if [ -n "${EXISTING_RELEASE_TAG}" ] && [ "${EXISTING_RELEASE_TAG}" = "${RELEASE_TAG}" ] && [ "${FORCE_UPDATE}" != "true" ]; then
    echo "模板 ${VMID}（${old_name:-${NAME}}）已是目标版本 ${RELEASE_TAG}，无需重复更新（如需强制重建请加 --force）。"
    return 2
  fi

  if [ "${UPDATE_EXISTING}" = "true" ]; then
    REPLACING_TEMPLATE="true"
    echo "将安全更新旧模板：VMID ${VMID}（${old_name:-${NAME}}，${EXISTING_RELEASE_TAG:-旧版本} -> ${RELEASE_TAG}）"
    return 0
  fi

  if [ "${ASSUME_YES}" != "true" ] && [ -t 0 ]; then
    read -r -p "检测到已有模板 ${VMID}（${old_name:-${NAME}}，当前：${EXISTING_RELEASE_TAG:-未知版本}），是否更新为 ${RELEASE_TAG}？[Y/n]: " ans
    ans="${ans:-Y}"
    case "${ans}" in
      Y|y|YES|yes)
        REPLACING_TEMPLATE="true"
        return 0
        ;;
      *)
        echo "已取消更新。"
        exit 0
        ;;
    esac
  fi

  echo "模板 ${VMID}（${old_name:-${NAME}}）已存在。如需更新覆盖，请传入 --update 或设置 UPDATE_EXISTING=true。" >&2
  exit 1
}

create_template() {
  # 先下后换：此时新版镜像已下载并校验通过，再安全删除旧模板
  if [ "${REPLACING_TEMPLATE}" = "true" ]; then
    local cfg
    cfg="$(qm config "${VMID}")"
    if ! is_template_config "${cfg}"; then
      echo "安全中止：VMID ${VMID} 不再是模板，拒绝删除。" >&2
      exit 1
    fi

    echo "正在移除旧模板 ${VMID} 以切换至 ${RELEASE_TAG}..."
    if ! qm destroy "${VMID}" --purge 1; then
      echo "无法删除旧模板 ${VMID}（可能仍被链接克隆虚拟机依赖）。" >&2
      echo "新版镜像已缓存于 ${IMAGE_DIR}/${IMAGE}，可改用新 VMID 重新导入，或清理链接克隆后重试。" >&2
      return 1
    fi
  elif qm status "${VMID}" >/dev/null 2>&1; then
    echo "VMID ${VMID} 已存在，请换一个 VMID 或使用 --update 更新旧模板。" >&2
    return 1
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
    return 1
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

  local desc
  desc="$(printf 'Managed by %s\nimage_id: %s\nrelease_tag: %s\ndefault_user: %s' \
    "${REPO}" "${IMAGE_ID}" "${RELEASE_TAG}" "${CIUSER}")"
  qm set "${VMID}" --description "${desc}"

  qm template "${VMID}"
  created_vm="false"
  trap - ERR
}

# 从已有模板配置中提取自定义设置，批量更新时原样继承
extract_existing_settings() {
  local cfg="$1"
  local val=""

  val="$(get_vm_config_field "${cfg}" "name")"
  if [ -n "${val}" ]; then NAME="${val}"; fi

  # 从 scsi0（如 local-zfs:base-9013-disk-0,...）提取原存储名
  val="$(get_vm_config_field "${cfg}" "scsi0" | sed -nE 's/^([^:,]+):.*/\1/p')"
  if [ -n "${val}" ]; then STORAGE="${val}"; fi

  val="$(get_vm_config_field "${cfg}" "net0" | sed -nE 's/.*bridge=([^, ]+).*/\1/p')"
  if [ -n "${val}" ]; then BRIDGE="${val}"; fi

  val="$(get_vm_config_field "${cfg}" "memory")"
  if [ -n "${val}" ]; then MEMORY="${val}"; fi

  val="$(get_vm_config_field "${cfg}" "cores")"
  if [ -n "${val}" ]; then CORES="${val}"; fi

  val="$(get_vm_config_field "${cfg}" "ipconfig0")"
  if [ -n "${val}" ]; then IPCONFIG0="${val}"; fi

  val="$(get_vm_config_field "${cfg}" "nameserver")"
  NAMESERVER="${val}"

  val="$(get_vm_config_field "${cfg}" "ciuser")"
  if [ -n "${val}" ]; then CIUSER="${val}"; fi
}

run_update_all() {
  get_latest_release
  echo "目标 Release：${RELEASE_TAG}"
  echo "正在扫描本机 PVE 已安装的本仓库模板..."

  local vmid_list
  vmid_list="$(qm list 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+$/ {print $1}')"
  if [ -z "${vmid_list}" ]; then
    echo "未发现任何虚拟机或模板。"
    exit 0
  fi

  local targets=()
  local skipped=0
  local vmid cfg name img_id cur_tag

  for vmid in ${vmid_list}; do
    cfg="$(qm config "${vmid}" 2>/dev/null || true)"
    [ -n "${cfg}" ] || continue
    is_template_config "${cfg}" || continue

    name="$(get_vm_config_field "${cfg}" "name")"
    img_id="$(get_template_meta_field "${cfg}" "image_id")"
    cur_tag="$(get_template_meta_field "${cfg}" "release_tag")"

    if [ -z "${img_id}" ]; then
      img_id="$(guess_legacy_image_id "${vmid}" "${name}")"
    fi
    [ -n "${img_id}" ] || continue

    if [ -n "${cur_tag}" ] && [ "${cur_tag}" = "${RELEASE_TAG}" ] && [ "${FORCE_UPDATE}" != "true" ]; then
      echo "  [已是最新] VMID ${vmid} | ${name} | ${img_id} | ${cur_tag}"
      skipped=$((skipped + 1))
      continue
    fi

    echo "  [待更新]   VMID ${vmid} | ${name} | ${img_id} | ${cur_tag:-未知版本} -> ${RELEASE_TAG}"
    targets+=("${vmid}|${img_id}")
  done

  if [ "${#targets[@]}" -eq 0 ]; then
    if [ "${skipped}" -gt 0 ]; then
      echo "本机 ${skipped} 个本仓库模板均已是最新版本 ${RELEASE_TAG}，无需更新（加 --force 可强制重建）。"
    else
      echo "未在本机发现由本仓库管理的模板。"
    fi
    exit 0
  fi

  if [ "${ASSUME_YES}" != "true" ] && [ -t 0 ]; then
    read -r -p "共发现 ${#targets[@]} 个待更新模板（另有 ${skipped} 个已是最新），确认开始更新？[Y/n]: " confirm
    confirm="${confirm:-Y}"
    case "${confirm}" in
      Y|y|YES|yes) ;;
      *) echo "已取消。"; exit 0 ;;
    esac
  fi

  local updated=0
  local failed=0
  local entry target_vmid target_img

  for entry in "${targets[@]}"; do
    target_vmid="${entry%%|*}"
    target_img="${entry#*|}"
    echo "------------------------------------------------------------"
    echo "开始更新模板：VMID ${target_vmid} (${target_img}) -> ${RELEASE_TAG}"

    # 重置每次循环的模板级变量并继承旧模板配置
    IMAGE_ID="${target_img}"
    VMID="${target_vmid}"
    NAME=""
    STORAGE=""
    BRIDGE="vmbr0"
    MEMORY=""
    CORES="2"
    CIUSER=""
    IPCONFIG0="ip=dhcp"
    NAMESERVER=""
    VGA=""
    SERIAL=""
    TABLET=""

    cfg="$(qm config "${VMID}")"
    extract_existing_settings "${cfg}"
    set_image_profile
    select_storage
    REPLACING_TEMPLATE="true"

    if download_image && create_template; then
      echo "更新成功：VMID ${VMID} / ${NAME} (${RELEASE_TAG})"
      updated=$((updated + 1))
    else
      echo "更新失败：VMID ${VMID} / ${NAME}，已跳过并继续其余模板。" >&2
      failed=$((failed + 1))
    fi
  done

  echo "============================================================"
  echo "批量更新完成（目标版本：${RELEASE_TAG}）"
  echo "已更新：${updated} 个 | 已是最新跳过：${skipped} 个 | 失败：${failed} 个"
  echo "============================================================"
  [ "${failed}" -eq 0 ]
}

choose_image_interactive

if [ "${UPDATE_ALL}" = "true" ]; then
  run_update_all
  exit 0
fi

set_image_profile
prompt_defaults
select_storage
get_latest_release

# 下载镜像前先做 VMID 预检（防误删普通 VM、避免版本相同白下载）
preflight_rc=0
preflight_target_vmid || preflight_rc=$?
if [ "${preflight_rc}" -eq 2 ]; then
  exit 0
fi

ACTION_LABEL="新建模板"
if [ "${REPLACING_TEMPLATE}" = "true" ]; then
  ACTION_LABEL="安全更新旧模板（${EXISTING_RELEASE_TAG:-旧版本} -> ${RELEASE_TAG}）"
fi

cat <<EOF
============================================================
PVE 模板导入配置
操作：${ACTION_LABEL}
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
  read -r -p "确认继续？[Y/n]: " confirm
  confirm="${confirm:-Y}"
  case "${confirm}" in
    Y|y|YES|yes) ;;
    *) echo "已取消。"; exit 0 ;;
  esac
fi

download_image
create_template

echo "============================================================"
if [ "${REPLACING_TEMPLATE}" = "true" ]; then
  echo "模板更新完成：${VMID} / ${NAME}（${RELEASE_TAG}）"
else
  echo "模板创建完成：${VMID} / ${NAME}（${RELEASE_TAG}）"
fi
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
  echo "  - Windows 远程桌面（原生 GNOME RDP 3389 端口）已默认开启，使用 ubuntu / ${ROOT_PASSWORD} 直连即可。"
fi
if [ "${IMAGE_ID}" = "rocky10" ]; then
  echo "提示：Rocky Linux 10 要求 PVE 宿主机 CPU 支持 x86-64-v3（且 VM CPU 类型保持 host）。"
fi
echo "克隆测试示例：qm clone ${VMID} 101 --name test-${IMAGE_ID} --full 1 --storage ${STORAGE}"
echo "============================================================"
