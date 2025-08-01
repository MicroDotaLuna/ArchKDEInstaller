#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# -----------------------------------------------------------------------------
# Colors & Helper Functions / 颜色与帮助函数
# -----------------------------------------------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
print_header(){ echo -e "\n${YELLOW}==== $* ==== ${NC}"; }
print_step()  { echo -e "\n${YELLOW}==> $*${NC}"; }
print_success(){ echo -e "${GREEN}[✔] $*${NC}"; }
print_warning(){ echo -e "${RED}[!] $*${NC}"; }

# 验证用户名格式
validate_username() {
  [[ "$1" =~ ^[a-z][a-z0-9-]{0,18}[a-z0-9]$ ]] && return 0
  return 1
}

# 验证主机名格式
validate_hostname() {
  [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]] && return 0
  return 1
}

# 验证时区格式
validate_timezone() {
  [[ -d "/usr/share/zoneinfo/$1" ]] && return 0
  return 1
}

# 验证分区是否存在
validate_partition() {
  [[ -b "$1" ]] && return 0
  return 1
}

# 验证磁盘是否存在
validate_disk() {
  [[ -b "$1" ]] && [[ "$(lsblk -dno TYPE "$1")" == "disk" ]] && return 0
  return 1
}

# 验证EFI分区
validate_efi_partition() {
  local part="$1"
  
  # 检查分区类型是否为EFI (GPT)
  local guid_output
  guid_output=$(sfdisk --part-type "$part" 2>/dev/null | tr '[:upper:]' '[:lower:]')
  if [[ "$guid_output" == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" ]]; then
    return 0
  fi
  
  # 检查分区类型是否为EFI (MBR)
  local mbr_id
  mbr_id=$(sfdisk --part-type "$part" 2>/dev/null)
  if [[ "$mbr_id" == "EF" || "$mbr_id" == "ef" ]]; then
    return 0
  fi
  
  # 检查文件系统是否为FAT
  if lsblk -no FSTYPE "$part" | grep -qiE 'fat|vfat'; then
    return 0
  fi
  
  return 1
}


# 验证大小格式
validate_size() {
  [[ "$1" =~ ^[0-9]+[MG]$ ]] && return 0
  return 1
}

# 检测 SSD / 检测是否为 SSD
is_ssd(){
  local base
  base=$(lsblk -no PKNAME "$1" 2>/dev/null)
  [[ -f /sys/block/$base/queue/rotational ]] && grep -q '^0$' /sys/block/$base/queue/rotational
}

# -----------------------------------------------------------------------------
# Variables / 用户输入变量
# -----------------------------------------------------------------------------
NEW_USER=""; NEW_HOSTNAME=""; TZ=""; CPU_PKG=""
GPU_PKGS=(); GPU_VENDOR=""
WANT_ESP=0; FORMAT_ESP=0; ESP_PART=""; ROOT_PART=""
WANT_SWAP=0; SWAP_SZ="2G"
BTRFS_OPTS=""

stage=1

while (( stage>=1 && stage<=19 )); do
  case $stage in

    1)
      # 1. Check interactive shell / 检查交互式 shell
      while (( stage==1 )); do
        print_header "1. Check interactive shell / 检查交互式 shell"
        tty -s || { print_warning "Please run in an interactive shell / 请在交互式 shell 中运行"; exit 1; }
        stage=2
        break
      done
      ;;

    2)
      # 2. Username / 用户名 (带验证)
      while (( stage==2 )); do
        print_header "2. Username / 用户名"
        read -rp "Enter username [min 2 chars, a-z0-9-, no leading/trailing -] [b=back]: " input
        input=${input,,}
        
        if [[ $input == b ]]; then
          stage=1; break
        fi
        
        if ! validate_username "$input"; then
          print_warning "Invalid username! Must be 2-20 chars: lowercase, digits, hyphens, no leading/trailing hyphens"
          print_warning "无效用户名！必须2-20字符：小写字母、数字、连字符，不能以连字符开头或结尾"
          continue
        fi
        
        NEW_USER=$input
        print_success "User: $NEW_USER"
        stage=3
        break
      done
      ;;

    3)
      # 3. Hostname / 主机名 (带验证)
      while (( stage==3 )); do
        print_header "3. Hostname / 主机名"
        read -rp "Enter hostname [valid domain format] [b=back]: " input
        input=${input,,}
        
        if [[ $input == b ]]; then
          stage=2; break
        fi
        
        if ! validate_hostname "$input"; then
          print_warning "Invalid hostname! Must be valid domain format (e.g. mypc, archlinux.local)"
          print_warning "无效主机名！必须是有效的域名格式（例如：mypc, archlinux.local）"
          continue
        fi
        
        NEW_HOSTNAME=$input
        print_success "Hostname: $NEW_HOSTNAME"
        stage=4
        break
      done
      ;;

    4)
      # 4. Timezone / 时区 (带验证)
      while (( stage==4 )); do
        print_header "4. Timezone / 时区"
        PS3="Select timezone (0=custom, b=back): "
        options=(Asia/Shanghai Asia/Tokyo UTC "Custom")
        select opt in "${options[@]}"; do
          if [[ $REPLY == b ]]; then
            stage=3; break
          elif [[ $REPLY == 0 ]]; then
            read -rp "Custom TZ (e.g. Europe/London) [b=back]: " input
            [[ $input == b ]] && continue
            
            if ! validate_timezone "$input"; then
              print_warning "Invalid timezone! Check /usr/share/zoneinfo"
              print_warning "无效时区！请检查 /usr/share/zoneinfo"
              continue
            fi
            
            TZ=$input; break
          elif [[ -n $opt ]]; then
            TZ=$opt; break
          else
            echo "Invalid, try again"
          fi
        done
        print_success "Timezone: $TZ"
        stage=5
        break
      done
      ;;

    5)
      # 5. CPU Microcode / CPU 微码
      while (( stage==5 )); do
        print_header "5. CPU Microcode / CPU 微码"
        if grep -q 'AuthenticAMD' /proc/cpuinfo; then
          CPU_PKG="amd-ucode"
        else
          CPU_PKG="intel-ucode"
        fi
        print_success "Microcode pkg: $CPU_PKG"
        stage=6
        break
      done
      ;;

    6)
      # 6. GPU Drivers / GPU 驱动
      while (( stage == 6 )); do
        print_header "6. GPU Drivers / GPU 驱动"
        PS3="Select GPU vendor [b=back]: "
        options=(NVIDIA AMD Intel None)
        select opt in "${options[@]}"; do
          if [[ $REPLY == b ]]; then
            stage=5
            break
          fi

          case $opt in
            NVIDIA)
              GPU_PKGS=(nvidia nvidia-utils nvidia-settings libglvnd \
                        lib32-nvidia-utils lib32-libglvnd)
              GPU_VENDOR="nvidia" ;;
            AMD)
              GPU_PKGS=(mesa lib32-mesa xf86-video-amdgpu \
                        vulkan-radeon lib32-vulkan-radeon \
                        libva-mesa-driver lib32-libva-mesa-driver \
                        mesa-vdpau lib32-mesa-vdpau)
              GPU_VENDOR="amd" ;;
            Intel)
              GPU_PKGS=(mesa lib32-mesa xf86-video-intel \
                        vulkan-intel lib32-vulkan-intel \
                        intel-media-driver)
              GPU_VENDOR="intel" ;;
            None)
              GPU_PKGS=()
              GPU_VENDOR="none" ;;
            *)
              echo "Invalid, try again"
              continue ;;
          esac

          print_success "GPU list: ${GPU_PKGS[*]:-none}"
          stage=7
          break
        done
      done
      ;;

    7)
      # 7. Partition Scheme / 分区方案
      while (( stage == 7 )); do
        print_header "7. Partition Scheme / 分区方案"
        PS3="Choose (b=back): "
        options=(\
          "Auto-create ESP+ROOT (wipe disk) / 自动 ESP+ROOT" \
          "Manual reuse existing ESP+ROOT / 手动复用 ESP+ROOT"\
        )
        select opt in "${options[@]}"; do
          if [[ $REPLY == b ]]; then
            stage=6
            break
          fi

          case $REPLY in
            1)
              WANT_ESP=1
              stage=8
              break 2
              ;;
            2)
              WANT_ESP=1
              FORMAT_ESP=0
              stage=9
              break 2
              ;;
            *)
              echo "Invalid, try again"
              ;;
          esac
        done
      done
      ;;
    8)
      # 8. Auto ESP+ROOT / 自动 ESP+ROOT (带验证)
      while (( stage == 8 )); do
        print_header "8. Auto ESP+ROOT / 自动 ESP+ROOT"

        # 列出所有真实硬盘
        mapfile -t DISKS < <(
          lsblk -dpno NAME,RM,TYPE,TRAN |
            awk '$2=="0" && $3=="disk" && $4!="usb"{print $1}'
        )
        
        if (( ${#DISKS[@]} == 0 )); then
          print_warning "No disks found! Check storage devices."
          print_warning "未检测到硬盘！请检查存储设备。"
          exit 1
        fi

        PS3="Select disk to wipe (b=back): "
        select d in "${DISKS[@]}"; do
          [[ $REPLY == b ]] && { stage=7; break; }
          [[ -n $d ]] && { TARGET_DISK=$d; break; }
          echo "Invalid choice, try again"
        done

        # 验证磁盘选择
        if ! validate_disk "$TARGET_DISK"; then
          print_warning "Invalid disk selection: $TARGET_DISK"
          print_warning "无效的磁盘选择: $TARGET_DISK"
          stage=8
          continue
        fi

        while true; do
          read -rp "EFI size MiB [default 512, b=back]: " input
          input=${input,,}
          [[ $input == b ]] && { stage=8; break 2; }
          
          if [[ -z $input ]]; then
            ESPSIZE=512
            break
          fi
          
          if [[ $input =~ ^[0-9]+$ ]]; then
            if (( input >= 100 && input <= 1024 )); then
              ESPSIZE=$input
              break
            else
              print_warning "Size must be between 100-1024 MiB"
              print_warning "大小必须在 100-1024 MiB 之间"
            fi
          else
            print_warning "Invalid size! Enter a number (e.g. 512)"
            print_warning "无效大小！请输入数字 (例如 512)"
          fi
        done

        print_step "Partitioning $TARGET_DISK"
        parted -s "$TARGET_DISK" \
          mklabel gpt \
          mkpart primary 1MiB "${ESPSIZE}MiB" set 1 esp on \
          mkpart primary "${ESPSIZE}MiB" 100%
        partprobe "$TARGET_DISK" && sleep 2

        suf=$([[ "$TARGET_DISK" =~ (nvme|mmcblk) ]] && echo p || echo "")
        ESP_PART="${TARGET_DISK}${suf}1"
        ROOT_PART="${TARGET_DISK}${suf}2"

        # 验证分区创建
        if ! validate_partition "$ESP_PART" || ! validate_partition "$ROOT_PART"; then
          print_warning "Partition creation failed! Check disk: $TARGET_DISK"
          print_warning "分区创建失败！请检查磁盘: $TARGET_DISK"
          stage=8
          continue
        fi

        FORMAT_ESP=1
        print_success "ESP=$ESP_PART, ROOT=$ROOT_PART"
        stage=10
        break
      done
      ;;

    9)
  # 9. Use existing ESP / 使用已有 ESP (改进版)
  while (( stage == 9 )); do
    print_header "9. Use existing ESP / 使用已有 ESP (改进版)"

    # 改进的ESP分区检测
    print_step "Detecting EFI System Partitions (ESP)..."
    mapfile -t ESPS < <(
      lsblk -prno NAME,RM,TRAN,TYPE,PARTTYPE,FSTYPE 2>/dev/null |
        while read -r name rm tran type parttype fstype; do
          if [[ $rm == "0" && $tran != "usb" && $type == "part" ]]; then
            # 同时检查分区类型和文件系统
            if [[ "$parttype" == "EF00" || "$parttype" == "ef" || \
                  "$fstype" =~ [Ff][Aa][Tt] ]]; then
              echo "$name"
            fi
          fi
        done
    )

    # 更详细的错误处理
    if (( ${#ESPS[@]} == 0 )); then
      print_warning "No valid ESP found! Possible reasons:"
      print_warning "1. No partitions marked as EFI System Partition"
      print_warning "2. Not formatted as FAT32"
      print_warning "3. On a USB device (skipped)"
      print_warning "未找到有效的ESP分区！可能原因："
      print_warning "1. 没有标记为EFI系统分区"
      print_warning "2. 未格式化为FAT32"
      print_warning "3. 位于USB设备上(已跳过)"
      
      print_step "Debug information - All partitions:"
      lsblk -prno NAME,RM,TRAN,TYPE,PARTTYPE,FSTYPE,SIZE,MOUNTPOINT
      print_step "To manually specify an ESP, you can:"
      print_step "1. Create a new ESP with 'cgdisk' or 'gdisk'"
      print_step "2. Format as FAT32 with 'mkfs.fat -F32 /dev/partition'"
      
      stage=7
      break
    fi

    # 让用户选取 ESP
    PS3="Select ESP (b=back): "
    select e in "${ESPS[@]}"; do
      [[ $REPLY == b ]] && { stage=7; break; }
      [[ -n $e ]] && { ESP_PART=$e; break; }
      echo "Invalid selection"
    done

    # 再次验证并确认
    if ! validate_efi_partition "$ESP_PART"; then
      print_warning "Selected partition is not a valid ESP: $ESP_PART"
      print_warning "选择的分区不是有效的ESP: $ESP_PART"
      stage=9
      continue
    fi
    print_success "ESP=$ESP_PART"

    # 列出剩余所有可用 ROOT 分区
    mapfile -t ROOTS < <(
      lsblk -prno NAME,RM,TRAN,TYPE 2>/dev/null |
        awk -v esp="$ESP_PART" '$1!=esp && $2=="0" && $3!="usb" && $4=="part"{print $1}'
    )

    if (( ${#ROOTS[@]} == 0 )); then
      print_warning "No available partitions for ROOT"
      print_warning "没有可用的ROOT分区"
      stage=9
      continue
    fi

    PS3="Select ROOT partition (b=back): "
    select r in "${ROOTS[@]}"; do
      [[ $REPLY == b ]] && { stage=9; break; }
      [[ -n $r ]] && { ROOT_PART=$r; break; }
      echo "Invalid selection"
    done

    if ! validate_partition "$ROOT_PART"; then
      print_warning "Selected partition is invalid: $ROOT_PART"
      print_warning "选择的分区无效: $ROOT_PART"
      stage=9
      continue
    fi
    print_success "ROOT=$ROOT_PART"

    # 进入下一步
    stage=10
    break
  done
  ;;

      
    # 10. Summary & Confirm / 摘要 & 确认
    10)
      while (( stage == 10 )); do
        print_header "10. Summary & Confirm / 摘要 & 确认"
        cat <<EOF
User:      $NEW_USER
Host:      $NEW_HOSTNAME
Timezone:  $TZ
Microcode: $CPU_PKG
GPU:       ${GPU_PKGS[*]:-none}
ESP:       $ESP_PART  (format: $([[ $FORMAT_ESP -eq 1 ]] && echo yes || echo no))
ROOT:      $ROOT_PART
EOF
        read -rp "Proceed? [Y/n] [b=back]: " input
        input=${input,,}
        if [[ $input == b ]]; then
          stage=9
        elif [[ $input =~ ^n ]]; then
          echo "Installation canceled"
          exit 1
        else
          print_success "Proceeding with install"
          stage=11
        fi
        break
      done
      ;;

    # 11. Swap Subvolume / Swap 子卷
    11)
      while (( stage == 11 )); do
        print_header "11. Swap Subvolume / Swap 子卷"
        read -rp "Create swap subvol? [y/N] [b=back]: " input
        input=${input,,}
        if [[ $input == b ]]; then
          stage=10
        elif [[ $input =~ ^[Yy]$ ]]; then
          WANT_SWAP=1
        else
          WANT_SWAP=0
        fi
        stage=12
        break
      done
      ;;

    # 12. Swap Size / Swap 大小 (带验证)
    12)
      while (( stage == 12 )); do
        print_header "12. Swap Size / Swap 大小"
        if (( WANT_SWAP )); then
          while true; do
            read -rp "Swap size [default $SWAP_SZ, b=back]: " input
            input=${input,,}
            if [[ $input == b ]]; then
              stage=11
              break
            fi
            
            if [[ -z $input ]]; then
              break
            fi
            
            if validate_size "$input"; then
              SWAP_SZ=$input
              break
            else
              print_warning "Invalid size! Use format like 4G, 8192M"
              print_warning "无效大小！请使用类似 4G, 8192M 的格式"
            fi
          done
        fi
        print_success "Final swap size: $SWAP_SZ"
        stage=13
        break
      done
      ;;

    # 13. Format & Mount / 格式化 & 挂载
    13)
      while (( stage == 13 )); do
        print_header "13. Format & Mount / 格式化 & 挂载"
        
        # 确认ROOT分区
        if ! validate_partition "$ROOT_PART"; then
          print_warning "Invalid ROOT partition: $ROOT_PART"
          print_warning "无效的ROOT分区: $ROOT_PART"
          stage=10
          break
        fi
        
        print_step "Formatting ROOT → Btrfs"
        mkfs.btrfs -f -L ArchLinux "$ROOT_PART"
        print_step "Mount ROOT → /mnt"
        mkdir -p /mnt
        mount "$ROOT_PART" /mnt
        
        stage=14
        break
      done
      ;;
    
    # 14. Btrfs Subvolumes / Btrfs 子卷
    14)
      while (( stage == 14 )); do
        print_header "14. Btrfs Subvolumes / Btrfs 子卷"
        if is_ssd "$ROOT_PART"; then
          BTRFS_OPTS="noatime,ssd,compress=zstd,discard=async,space_cache=v2"
        else
          BTRFS_OPTS="noatime,compress=zstd,space_cache=v2"
        fi
        print_step "Mount options: $BTRFS_OPTS"

        SUBVOLS=( @ @home @var_log @var_cache @var_tmp @snapshots )
        (( WANT_SWAP )) && SUBVOLS+=( @swap )

        for sv in "${SUBVOLS[@]}"; do
          print_step "Creating subvolume $sv"
          btrfs subvolume create "/mnt/$sv"
          if [[ "$sv" =~ ^@(var_log|var_cache|var_tmp|swap)$ ]]; then
            print_step "Disabling COW on $sv"
            chattr +C "/mnt/$sv"
          fi
        done
        
        umount /mnt
        stage=15
        break
      done
      ;;
    
    # 15. Mount all subvolumes / 挂载所有子卷
    15)
      while (( stage == 15 )); do
        print_header "15. Mount subvolumes / 挂载所有子卷"
        mount -t btrfs -o subvol=@,${BTRFS_OPTS} "$ROOT_PART" /mnt
        
        for sv in "${SUBVOLS[@]:1}"; do
          case "$sv" in
            @var_log)    dst="var/log" ;;
            @var_cache)  dst="var/cache" ;;
            @var_tmp)    dst="var/tmp" ;;
            @snapshots)  dst=".snapshots" ;;
            *)           dst="${sv#@}" ;;
          esac
          mkdir -p "/mnt/$dst"
          print_step "Mount $sv → /mnt/$dst"
          mount -t btrfs -o subvol=$sv,${BTRFS_OPTS} "$ROOT_PART" "/mnt/$dst"
        done

        if (( WANT_ESP )); then
          # 确认ESP分区
          if ! validate_partition "$ESP_PART"; then
            print_warning "Invalid ESP partition: $ESP_PART"
            print_warning "无效的ESP分区: $ESP_PART"
            stage=10
            break
          fi
          
          if (( FORMAT_ESP == 1 )); then
            print_step "Formatting ESP"
            mkfs.fat -F32 "$ESP_PART"
          fi
          print_step "Mounting ESP → /mnt/boot/efi"
          mkdir -p /mnt/boot/efi
          mount "$ESP_PART" /mnt/boot/efi
        fi
        
        stage=16
        break
      done
      ;;
    
    # 16. Swap Configuration / 配置 Swap
    16)
      while (( stage == 16 )); do
        print_header "16. Swap Configuration / 配置 Swap"
        if (( WANT_SWAP )); then
          SWAPFILE=/mnt/swap/swapfile
          print_step "Creating swapfile ($SWAP_SZ)"
          btrfs filesystem mkswapfile --size "$SWAP_SZ" "$SWAPFILE"
          chmod 600 "$SWAPFILE"
          swapon "$SWAPFILE"
          print_success "Swap enabled"
        else
          print_success "Skipping swap"
        fi
        
        stage=17
        break
      done
      ;;
    
    # 17. Base System Installation / 安装基础系统
    17)
      while (( stage == 17 )); do
        print_header "17. Base System Installation / 安装基础系统"
        pacstrap /mnt \
          base base-devel linux linux-firmware btrfs-progs \
          "$CPU_PKG" zsh nano sudo "${GPU_PKGS[@]}"
        print_step "Generating fstab"
        genfstab -U /mnt >> /mnt/etc/fstab
        print_success "fstab generated"
        
        stage=18
        break
      done
      ;;
    
    # 18. System Configuration inside chroot / chroot 内系统配置
    18)
      while (( stage == 18 )); do
        print_header "18. System Configuration inside chroot / chroot 内系统配置"
        
        arch-chroot /mnt /bin/bash -c "
set -euo pipefail

# 时区与本地化
ln -sf \"/usr/share/zoneinfo/${TZ}\" /etc/localtime
hwclock --systohc
echo \"${NEW_HOSTNAME}\" > /etc/hostname

cat > /etc/hosts <<H
127.0.0.1 localhost
::1       localhost
127.0.1.1 ${NEW_HOSTNAME}.localdomain ${NEW_HOSTNAME}
H

cat > /etc/locale.gen <<L
en_US.UTF-8 UTF-8
zh_CN.UTF-8 UTF-8
L

locale-gen
echo LANG=zh_CN.UTF-8 > /etc/locale.conf
echo KEYMAP=us > /etc/vconsole.conf

# 创建用户与sudo
useradd -m -G wheel -s /bin/zsh \"${NEW_USER}\"
echo \"${NEW_USER} ALL=(ALL) ALL\" > /etc/sudoers.d/${NEW_USER}
chmod 440 /etc/sudoers.d/${NEW_USER}

# Pacman源与密钥
cat >> /etc/pacman.conf <<P
[multilib]
Include = /etc/pacman.d/mirrorlist
[archlinuxcn]
Server = https://mirrors.tuna.tsinghua.edu.cn/archlinuxcn/\$arch
[arch4edu]
Server = https://mirrors.bfsu.edu.cn/arch4edu/\$arch
P
pacman -Sy --noconfirm archlinuxcn-keyring
pacman-key --recv-keys 7931B6D628C8D3BA
pacman-key --lsign-key 7931B6D628C8D3BA
pacman -Sy --noconfirm \
  networkmanager efibootmgr refind snapper \
  pipewire pipewire-pulse wireplumber \
  sof-firmware fcitx5-im fcitx5-rime git \
  ntfs-3g plymouth

# 启用服务
systemctl --global enable pipewire pipewire-pulse wireplumber
systemctl enable NetworkManager fstrim.timer snapper-timeline.timer snapper-cleanup.timer

# Fcitx5配置
mkdir -p /home/$NEW_USER/.config/environment.d
cat >/home/$NEW_USER/.config/environment.d/fcitx5.conf <<EFCITX
XMODIFIERS=@im=fcitx
SDL_IM_MODULE=fcitx
GLFW_IM_MODULE=ibus
EFCITX
chown -R $NEW_USER:$NEW_USER /home/$NEW_USER

# 内核模块配置
case \"$GPU_VENDOR\" in
  amd)    MODULES=(amdgpu) ;;
  intel)  MODULES=(i915) ;;
  nvidia) 
    MODULES=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)
    echo \"options nvidia-drm modeset=1\" > /etc/modprobe.d/nvidia.conf
    ;;
  *)      MODULES=() ;;
esac
HOOKS=(base udev plymouth microcode autodetect modconf block btrfs filesystems keyboard fsck)
hooks_line=\"HOOKS=(\${HOOKS[*]})\"
modules_line=\"MODULES=(\${MODULES[*]})\"

sed -i \"s|^MODULES=.*|\$modules_line|\" /etc/mkinitcpio.conf
sed -i \"s|^HOOKS=.*|\$hooks_line|\"   /etc/mkinitcpio.conf
mkinitcpio -P

ROOT_DEV=\"\$(findmnt -n -o SOURCE /)\"
ROOT_UUID=\"\$(blkid -s UUID -o value \"\$ROOT_DEV\")\"
refind-install

cat > /boot/efi/EFI/refind/refind.conf <<REFIND_CONF
timeout                 5
use_nvram               false
resolution              max
use_graphics_for        linux,windows
dont_scan_dirs          @,@/boot,ESP:/EFI
dont_scan_files         initramfs-linux-fallback.img

menuentry \"ArchLinux\" {
    icon     /EFI/refind/icons/os_arch.png
    volume   ArchLinux
    loader   /@/boot/vmlinuz-linux
    initrd   /@/boot/initramfs-linux.img
    options  \"root=UUID=\$ROOT_UUID rw rootflags=subvol=@ quiet loglevel=3 splash nowatchdog\"

    submenuentry \"Boot using fallback initramfs\" {
        initrd   /@/boot/initramfs-linux-fallback.img
    }

    submenuentry \"Boot to terminal\" {
        add_options \"systemd.unit=multi-user.target\"
    }
}
REFIND_CONF

cat > /boot/refind_linux.conf <<REFIND_LINUX
\"Boot with standard options\"  \"root=UUID=\$ROOT_UUID rw rootflags=subvol=@ quiet loglevel=3 splash nowatchdog\"
\"Boot to single-user mode\"    \"root=UUID=\$ROOT_UUID rw rootflags=subvol=@ quiet loglevel=3 splash nowatchdog single\"
\"Boot with minimal options\"   \"ro root=UUID=\$ROOT_UUID\"
REFIND_LINUX

mkdir -p /boot/efi/EFI/refind/icons
"
        
        stage=19
        break
      done
      ;;
    
    # 19. Set Passwords / 设置密码
    19)
      while (( stage == 19 )); do
        print_header "19. Set Passwords / 设置密码"
        print_step "Setting root password"
        arch-chroot /mnt passwd root
        
        print_step "Setting user password for $NEW_USER"
        arch-chroot /mnt passwd "$NEW_USER"
        
        print_success "Installation complete! Run: umount -R /mnt && reboot"
        exit 0
      done
      ;;
  esac
done