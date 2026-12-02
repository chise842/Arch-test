#!/usr/bin/env bash
# Arch ISO / UEFI x86_64 / destructive clean install
set -Eeuo pipefail
exec 3</dev/tty
M=/mnt
owned=0
trap 'printf "Error at line %s\n" "$LINENO" >&2' ERR
cleanup() {
    local rc=$?
    if (( owned )); then
        umount -R "$M" || { echo 'Unmount failed; check /mnt before reboot.' >&2; rc=1; }
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
die() { echo "Error: $*" >&2; exit 1; }
ask() { read -r -p "$2" "$1" <&3; }
[[ $EUID == 0 && -d /run/archiso && -d /sys/firmware/efi/efivars ]] || die 'Boot Arch ISO in UEFI mode as root.'
[[ $(uname -m) == x86_64 ]] || die 'x86_64 required.'
[[ -z $(findmnt -rn -o TARGET | grep -E '^/mnt(/|$)' || true) ]] || die '/mnt is in use.'
for cmd in parted wipefs mkfs.fat mkfs.btrfs btrfs pacstrap genfstab arch-chroot efibootmgr curl; do
    command -v "$cmd" >/dev/null || die "Missing $cmd"
done
curl -fsL --max-time 20 https://archlinux.org/ -o /dev/null || die 'Connect to the internet first.'
timedatectl set-ntp true
lsblk -d -o NAME,PATH,SIZE,MODEL,TRAN,TYPE
ask disk 'Target disk: '
disk=$(readlink -f -- "$disk")
[[ -b $disk && $(lsblk -dn -o TYPE "$disk") == disk ]] || die 'Select a whole disk.'
[[ $(lsblk -bdn -o SIZE "$disk") -ge $((16*1024**3)) ]] || die 'At least 16 GiB required.'
# Reject mounted descendants, swap and mapped devices, rather than unmounting them.
check_disk() {
    local dev type mounts
    while read -r dev type; do
        [[ $type == disk || $type == part ]] || die "Active mapping: $dev"
        mounts=$(lsblk -dn -o MOUNTPOINTS "$dev")
        [[ -z $mounts ]] || die "Device in use: $dev ($mounts)"
        if swapon --noheadings --raw --show=NAME | grep -Fxq "$dev"; then die "Active swap: $dev"; fi
    done < <(lsblk -nrpo NAME,TYPE "$disk")
    local live
    live=$(findmnt -rn -M /run/archiso/bootmnt -o SOURCE || true)
    if [[ -b $live ]] && lsblk -snrpo NAME "$live" | grep -Fxq "$disk"; then die 'Installer disk selected.'; fi
}
check_disk
ask host 'Hostname [arch]: '; host=${host:-arch}
ask user 'Username: '
[[ $host =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die 'Invalid hostname.'
[[ $user =~ ^[a-z_][a-z0-9_-]{0,30}$ && $user != root ]] || die 'Invalid username.'
getent passwd "$user" >/dev/null && die 'Choose a non-system username.'
ask zone 'Timezone [Asia/Tokyo]: '; zone=${zone:-Asia/Tokyo}
[[ $zone != /* && $zone != *..* && -f /usr/share/zoneinfo/$zone ]] || die 'Invalid timezone.'
ask keymap 'Console keymap [us]: '; keymap=${keymap:-us}
[[ $keymap =~ ^[a-zA-Z0-9_-]+$ ]] || die 'Invalid keymap.'
loadkeys "$keymap" || die 'Invalid keymap.'
packages=(base linux linux-firmware btrfs-progs limine sudo iwd kbd)
case $(awk '/^vendor_id/{print $3; exit}' /proc/cpuinfo) in
    GenuineIntel) packages+=(intel-ucode);;
    AuthenticAMD) packages+=(amd-ucode);;
esac
lsblk -o NAME,SIZE,TYPE,FSTYPE,MODEL "$disk"
printf '\nALL DATA ON %s WILL BE LOST.\n' "$disk"
ask confirm "Type ERASE $disk to continue: "
[[ $confirm == "ERASE $disk" ]] || die 'Cancelled.'
check_disk
wipefs -a "$disk"
parted -s -a optimal "$disk" mklabel gpt mkpart ESP fat32 1MiB 4097MiB set 1 esp on mkpart root 4097MiB 100%
partprobe "$disk"
udevadm settle
if [[ $disk =~ [0-9]$ ]]; then esp=${disk}p1; root=${disk}p2; else esp=${disk}1; root=${disk}2; fi
for ((i=0;i<50;i++)); do [[ -b $esp && -b $root ]] && break; sleep .2; done
[[ -b $esp && -b $root ]] || die 'Partitions not found.'
mkfs.fat -F32 "$esp"
mkfs.btrfs -f "$root"
mount -o subvolid=5 "$root" "$M"
owned=1
for sub in @ @home @snapshots; do btrfs subvolume create "$M/$sub"; done
umount "$M"
owned=0
mount -o subvol=@ "$root" "$M"
owned=1
mkdir -p "$M"/{boot,home,.snapshots}
mount -o subvol=@home "$root" "$M/home"
mount -o subvol=@snapshots "$root" "$M/.snapshots"
mount "$esp" "$M/boot"
pacstrap -K "$M" "${packages[@]}"
genfstab -U "$M" > "$M/etc/fstab"
uuid=$(blkid -s UUID -o value "$root")
[[ -n $uuid ]] || die 'Missing root UUID.'
arch-chroot "$M" /bin/bash -s -- "$host" "$user" "$zone" "$keymap" "$uuid" <<'CHROOT'
set -euo pipefail
host=$1 user=$2 zone=$3 keymap=$4 uuid=$5
ln -sf "/usr/share/zoneinfo/$zone" /etc/localtime
hwclock --systohc
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
printf 'LANG=en_US.UTF-8\n' > /etc/locale.conf
printf 'KEYMAP=%s\n' "$keymap" > /etc/vconsole.conf
printf '%s\n' "$host" > /etc/hostname
printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s.localdomain %s\n' "$host" "$host" > /etc/hosts
useradd -m -G wheel -s /bin/bash "$user"
printf '%%wheel ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/wheel
chmod 440 /etc/sudoers.d/wheel
visudo -c
mkdir -p /etc/systemd/network /etc/iwd /etc/mkinitcpio.conf.d
cat > /etc/systemd/network/20-wired.network <<'EOF'
[Match]
Name=en* eth*
[Network]
DHCP=yes
EOF
cat > /etc/systemd/network/25-wireless.network <<'EOF'
[Match]
Name=wl*
[Network]
DHCP=yes
EOF
printf '[General]\nEnableNetworkConfiguration=false\n' > /etc/iwd/main.conf
systemctl enable systemd-networkd systemd-resolved iwd systemd-timesyncd
systemctl set-default multi-user.target
printf 'MODULES+=(btrfs)\n' > /etc/mkinitcpio.conf.d/10-btrfs.conf
mkinitcpio -P
install -Dm644 /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI
cat > /boot/limine.conf <<EOF
timeout: 5
/Arch Linux
    protocol: linux
    kernel_path: boot():/vmlinuz-linux
    module_path: boot():/initramfs-linux.img
    kernel_cmdline: root=UUID=$uuid rw rootflags=subvol=@
EOF
[[ -s /boot/vmlinuz-linux && -s /boot/initramfs-linux.img ]]
CHROOT
# passwd reads the terminal directly; no plaintext password files.
echo 'Set root password:'
arch-chroot "$M" passwd root <&3
echo "Set password for $user:"
arch-chroot "$M" passwd "$user" <&3
# arch-chroot temporarily bind-mounts resolv.conf; replace it outside chroot.
ln -sfn /run/systemd/resolve/stub-resolv.conf "$M/etc/resolv.conf"
efibootmgr --create --disk "$disk" --part 1 --label 'Arch Linux (Limine)' --loader '\EFI\BOOT\BOOTX64.EFI' || echo 'Warning: NVRAM registration failed; select the EFI fallback file manually.' >&2
sync
umount -R "$M"
owned=0
echo 'Installation complete. Remove ISO media and reboot.'
