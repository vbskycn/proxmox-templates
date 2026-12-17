# Proxmox PVE Cloud Templates

用于在 **Proxmox VE（PVE）** 中快速部署开箱即用的 Linux Cloud-init 虚拟机模板。覆盖主流 **Debian / Ubuntu / Rocky Linux / AlmaLinux** 服务器版与两款中文桌面版，内置常用运维开发工具，且核心运行环境默认自动跟踪**最新稳定版**。

## 支持镜像（9 个 amd64 模板）

| `IMAGE_ID` | 系统 | 建议 VMID | 模板名 | 虚拟磁盘 | 默认用户 | 说明 |
| --- | --- | --- | --- | --- | --- | --- |
| `debian12` | Debian 12 (Bookworm) | `9012` | `debian-12-dev-template` | `8G` | `root` | 经典稳定服务器版 |
| `debian13` | Debian 13 (Trixie) | `9013` | `debian-13-dev-template` | `8G` | `root` | 最新稳定服务器版（默认推荐） |
| `debian13desktop` | **Debian 13 Xfce 轻量桌面版** | `9113` | `debian-13-desktop-template` | `16G` | `debian` | X11 + LightDM + **xrdp** + 中文，2G 内存流畅，无需分卷 |
| `ubuntu2404` | Ubuntu 24.04 LTS (Noble) | `9024` | `ubuntu-24.04-dev-template` | `8G` | `root` | 长期支持服务器版 |
| `ubuntu2604` | Ubuntu 26.04 LTS (Resolute) | `9026` | `ubuntu-26.04-dev-template` | `8G` | `root` | 最新 LTS 服务器版 |
| `ubuntu2604desktop` | **Ubuntu 26.04 LTS GNOME 桌面版** | `9126` | `ubuntu-26.04-desktop-template` | `20G` | `ubuntu` | 完整 `linux-generic` 内核 + 原生 Wayland + GNOME RDP + 中文 |
| `rocky9` | Rocky Linux 9 | `9039` | `rocky-9-dev-template` | `12G` | `root` | 企业级 RHEL 9 兼容（支持全部 x86-64-v2 宿主机） |
| `rocky10` | Rocky Linux 10 | `9040` | `rocky-10-dev-template` | `12G` | `root` | 新一代 RHEL 10 兼容（需宿主机 CPU 支持 `x86-64-v3`） |
| `almalinux9` | AlmaLinux 9 | `9049` | `almalinux-9-dev-template` | `12G` | `root` | 企业级 RHEL 9 兼容 |

> 已移除较老的 Ubuntu 22.04 模板，聚焦当前主流 LTS/稳定版及企业常用系统。

## 默认集成（全部默认跟踪最新稳定版）

- **PVE 协同**：`cloud-init`、`qemu-guest-agent`、`spice-vdagent`（已配置 `net.ifnames=0` 适配 PVE NoCloud `eth0` 网络）
- **基础工具**：`wget`、`curl`、`git`、`vim`、`nano`、`unzip`、`zip`、`rsync`、`pv`、`dos2unix`
- **网络排障**：`net-tools`、`iproute2`、`ping`、`traceroute`、`mtr`、`dnsutils`/`bind-utils`、`nmap`、`iperf3`、`tcpdump`、`lsof`、`socat`、`whois`
- **性能观察**：`htop`、`atop`、`iotop`、`iftop`、`nload`、`sysstat`
- **Shell 辅助**：`tmux`、`screen`、`bash-completion`、`less`、`tree`、`jq`、`zstd`
- **Docker CE**：默认安装官方 `stable` 源最新稳定版（可在构建时关闭）
- **Node.js**：默认自动解析并安装官方**最新 LTS 主版本**（`NODE_MAJOR=lts`，可在构建时指定版本或关闭）
- **Python**：保留系统 `python3` 不破坏系统包管理器，默认额外源码编译安装官方**最新正式稳定版**（`PYTHON_VERSION=latest`，安装到 `/opt/python-<版本>` 并软链至 `/usr/local/bin/python3.x` / `pip3.x`；编译工具默认在构建后自动清理，可勾选 `keep_build_tools` 保留）
- **桌面环境**：
  - `debian13desktop`：完整 `linux-image-amd64` 桌面内核 + Xfce4 + LightDM + Firefox ESR + `xrdp` + 简体中文 + Noto CJK + `ibus-libpinyin`
  - `ubuntu2604desktop`：完整 `linux-generic` 桌面内核 + 官方 `ubuntu-desktop`（原生 Wayland）+ `gnome-remote-desktop` + 简体中文语言包 + Noto CJK + `ibus-libpinyin`

默认初始凭据：

```text
服务器版默认登录：root / password（SSH 端口 22）
桌面版默认登录：  debian / password（Debian 13 桌面）或 ubuntu / password（Ubuntu 26.04 桌面）
                 桌面版同样保留 root / password 的 SSH 登录权限
```

> 公开或生产环境请首次启动后立即修改密码，或在导入/克隆时通过 Cloud-init 注入 SSH 公钥。

---

## 在 PVE 上一键快速导入（推荐）

在 PVE 宿主机 SSH 中直接执行下面一行即可交互式创建模板（选好系统后可一路回车）：

```bash
bash <(wget -qO- https://raw.githubusercontent.com/vbskycn/proxmox-templates/main/import-pve-template.sh)
```

脚本会自动完成：
- 通过 `releases/latest` 重定向获取最新 Release 标签（自动绕过 GitHub 匿名 API 限流，API 兜底），也支持用 `RELEASE_TAG` 指定历史版本。
- 自动校验本地已有镜像哈希，已下载且校验通过时直接复用；大镜像自动下载分卷、合并、校验 SHA256 并在校验后自动清理分卷防占满根分区。
- 自动识别 PVE 存储（优先 `local-lvm`，否则选第一个支持 `images`/`rootdir` 的存储），并在导入磁盘后动态读取 `unused0` 真实卷路径——**原生兼容 LVM-thin、ZFS、Ceph、Dir（`local`）、NFS、CIFS 等全部存储类型**。
- 自动按服务器版/桌面版分别配置最佳显示设备（服务器用 `serial0`，桌面用 `virtio,memory=64` + `tablet`）、`qemu-guest-agent`（启用 `fstrim_cloned_disks=1`）与 Cloud-init。

### 常用非交互示例

快速导入 Debian 13 轻量桌面版（全自动无需回车）：

```bash
ASSUME_YES=true IMAGE_ID=debian13desktop \
bash <(wget -qO- https://raw.githubusercontent.com/vbskycn/proxmox-templates/main/import-pve-template.sh)
```

导入 Ubuntu 26.04 GNOME 桌面版并预设固定 IP 与 DNS：

```bash
ASSUME_YES=true \
IMAGE_ID=ubuntu2604desktop \
VMID=9126 \
IPCONFIG0='ip=192.168.1.226/24,gw=192.168.1.1' \
NAMESERVER='223.5.5.5' \
bash <(wget -qO- https://raw.githubusercontent.com/vbskycn/proxmox-templates/main/import-pve-template.sh)
```

导入 Rocky Linux 9 到指定存储并注入 SSH 公钥：

```bash
ASSUME_YES=true \
IMAGE_ID=rocky9 \
STORAGE=local-zfs \
SSHKEYS=~/.ssh/authorized_keys \
bash <(wget -qO- https://raw.githubusercontent.com/vbskycn/proxmox-templates/main/import-pve-template.sh)
```

批量一次性导入多套常用模板：

```bash
for id in debian13 debian13desktop ubuntu2604 rocky9; do
  ASSUME_YES=true IMAGE_ID="${id}" \
  bash <(wget -qO- https://raw.githubusercontent.com/vbskycn/proxmox-templates/main/import-pve-template.sh)
done
```

---

## 桌面版使用说明

两款桌面版均已安装完整桌面内核（含 DRM/KMS/`virtio-gpu` 驱动）、清理串口主控制台残留并预配置普通桌面用户与中文环境：

1. **Debian 13 Xfce 轻量桌面版（`debian13desktop`，首选推荐）**
   - 适合绝大多数 PVE 用户与低配虚拟机（`2C / 2G` 即可流畅运行，镜像轻巧无需分卷）。
   - 开机后在 PVE Web 控制台（noVNC）直接用 `debian / password` 登录中文桌面。
   - 已内置配置好 **`xrdp`**，直接使用 Windows「远程桌面连接（mstsc）」连虚拟机 IP 的 `3389` 端口即可进入中文 Xfce 桌面。

2. **Ubuntu 26.04 LTS GNOME 桌面版（`ubuntu2604desktop`）**
   - 适合需要现代 GNOME 50 桌面的用户（建议 `2C / 4G` 以上内存）。
   - Ubuntu 26.04（GNOME 50）为**纯 Wayland 架构**（上游已移除 GNOME Xorg 会话），请勿手动写入 `WaylandEnable=false`。
   - 开机后在 PVE 控制台直接用 `ubuntu / password` 登录；如需远程桌面，进入桌面后在 **设置 → 系统 → 远程桌面** 开启 GNOME 原生 RDP（不再使用不兼容 Wayland 的 `xrdp`）。

> 提示：如果从模板克隆桌面 VM 时，您手动在 PVE 的 Cloud-init 界面把用户改成了 `root`，由于 GDM3 / LightDM 默认禁止 `root` 图形登录，请改回普通用户名（如 `debian` / `ubuntu` 或自定义用户名）再启动。

---

## 克隆虚拟机与开机验证

从模板 `9013`（Debian 13）克隆一台新 VM（VMID `101`）：

```bash
qm clone 9013 101 --name debian13-vm --full 1

# 可选：扩容磁盘（Cloud-init 开机自动扩展分区）
# qm resize 101 scsi0 +20G

# 可选：为新 VM 设置固定 IP、DNS 或新密码
# qm set 101 --ipconfig0 ip=192.168.1.101/24,gw=192.168.1.1
# qm set 101 --nameserver 223.5.5.5
# qm set 101 --cipassword "你的新密码"

qm start 101
```

查看 IP 与开机自检：

```bash
# 在 PVE 宿主机查看 VM IP
qm guest cmd 101 network-get-interfaces

# SSH 登录 VM 后检查组件版本
systemctl status qemu-guest-agent --no-pager
docker --version
node --version
python3 --version
ls /usr/local/bin/python3.*
```

---

## 手动导入参考（了解底层步骤）

如果你想完全手动执行，下面展示通用模板命令（镜像文件名见下表）：

| `IMAGE_ID` | Release 镜像文件名 |
| --- | --- |
| `debian12` | `debian-12-genericcloud-amd64-pve-custom.qcow2` |
| `debian13` | `debian-13-genericcloud-amd64-pve-custom.qcow2` |
| `debian13desktop` | `debian-13-desktop-xfce-amd64-pve-custom.qcow2` |
| `ubuntu2404` | `ubuntu-24.04-server-cloudimg-amd64-pve-custom.qcow2` |
| `ubuntu2604` | `ubuntu-26.04-server-cloudimg-amd64-pve-custom.qcow2` |
| `ubuntu2604desktop` | `ubuntu-26.04-desktop-cloudimg-amd64-pve-custom.qcow2` |
| `rocky9` | `rocky-9-genericcloud-amd64-pve-custom.qcow2` |
| `rocky10` | `rocky-10-genericcloud-amd64-pve-custom.qcow2` |
| `almalinux9` | `almalinux-9-genericcloud-amd64-pve-custom.qcow2` |

```bash
REPO="vbskycn/proxmox-templates"
RELEASE_TAG="$(curl -fsIL -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest" | awk -F'/tag/' '{print $2}')"
BASE_URL="https://github.com/${REPO}/releases/download/${RELEASE_TAG}"

VMID=9013
STORAGE="local-lvm"
NAME="debian-13-dev-template"
IMAGE="debian-13-genericcloud-amd64-pve-custom.qcow2"
IMAGE_DIR="/root/cloud-image"

mkdir -p "${IMAGE_DIR}" && cd "${IMAGE_DIR}"
wget -O "${IMAGE}.sha256" "${BASE_URL}/${IMAGE}.sha256"
wget -O "${IMAGE}" "${BASE_URL}/${IMAGE}"
awk -v image="${IMAGE}" '{print $1 "  " image}' "${IMAGE}.sha256" | sha256sum -c -

qm create "${VMID}" \
  --machine q35 --cpu cputype=host --name "${NAME}" \
  --scsi2 "${STORAGE}:cloudinit" --scsihw virtio-scsi-single \
  --serial0 socket --vga serial0 \
  --net0 virtio,bridge=vmbr0 --agent 1,fstrim_cloned_disks=1 \
  --ostype l26 --memory 2048 --cores 2
# 桌面版请把 --serial0 socket --vga serial0 替换为：--vga virtio,memory=64 --tablet 1

qm importdisk "${VMID}" "${IMAGE_DIR}/${IMAGE}" "${STORAGE}"
DISK_REF="$(qm config "${VMID}" | awk '/^unused0:/ {print $2; exit}')"
qm set "${VMID}" --scsi0 "${DISK_REF},discard=on,ssd=1"
qm set "${VMID}" --boot order=scsi0
qm set "${VMID}" --ipconfig0 ip=dhcp
qm set "${VMID}" --ciuser root --cipassword "password"
# 桌面版建议改为普通用户：--ciuser debian 或 --ciuser ubuntu
qm template "${VMID}"
```

---

## Fork 后自定义构建（GitHub Actions）

1. Fork 本仓库并在 `Actions` 中启用工作流
2. 打开 `Build PVE Cloud Templates` → `Run workflow`
3. 按需调整参数（全部保持默认即自动构建最新稳定版全套 9 个模板并发布 Release）：

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `images` | `all` | 构建目标：`all` 或逗号分隔指定子集（如 `debian13desktop,ubuntu2604desktop`） |
| `root_password` | `password` | 默认初始密码 |
| `node_major` | `lts` | `lts` 自动解析最新 Node.js LTS 主版本，也可手动填数字如 `26` |
| `python_version` | `latest` | `latest` 自动解析最新 Python 正式稳定版，也可手动填如 `3.15.3` |
| `install_docker` | `true` | 是否安装 Docker CE（官方 `stable` 最新版） |
| `install_node` | `true` | 是否安装 Node.js |
| `install_extra_python` | `true` | 是否额外源码编译安装 Python |
| `publish_release` | `true` | 是否发布到 GitHub Releases（大于 1900 MiB 自动分卷） |
| `keep_build_tools` | `false` | 是否保留完整编译工具链 |
| `apply_updates` | `true` | 是否在构建时执行系统安全更新 |

如发布 Release 遇权限报错，请在仓库 `Settings -> Actions -> General -> Workflow permissions` 开启 `Read and write permissions`。

---

## 本地构建

在 Debian 12/13 或 Ubuntu 22.04/24.04（具备 `libguestfs-tools` 与 `qemu-utils`）上运行：

```bash
chmod +x ./build-pve-cloud-image.sh

# 查看当前自动解析出的最新稳定版本
./build-pve-cloud-image.sh --resolve-only

# 构建单个镜像
IMAGE_ID=debian13 ./build-pve-cloud-image.sh
IMAGE_ID=debian13desktop ./build-pve-cloud-image.sh
IMAGE_ID=ubuntu2604desktop ./build-pve-cloud-image.sh
IMAGE_ID=rocky9 ./build-pve-cloud-image.sh
```

完整环境变量示例：

```bash
IMAGE_ID=ubuntu2604desktop \
WORKDIR=/tmp/pve-cloud-build/ubuntu2604desktop \
ROOT_PASSWORD='password' \
NODE_MAJOR=lts \
PYTHON_VERSION=latest \
INSTALL_DOCKER=true \
INSTALL_NODE=true \
INSTALL_EXTRA_PYTHON=true \
KEEP_BUILD_TOOLS=false \
APPLY_UPDATES=true \
./build-pve-cloud-image.sh
```
