#!/usr/bin/env bash

set -euo pipefail

# Ensure sudo credentials are cached upfront and keep alive until script exits
sudo -v

while true; do
    sudo -n true
    sleep 60
    kill -0 "$$" || exit
done 2>/dev/null &
SUDO_KEEPALIVE_PID=$!

cleanup() {
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
}
trap cleanup EXIT

echo "==> Configuring system DNS..."
sudo systemctl enable systemd-resolved.service
sudo ln -sf ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

# ==> Automatically Enable Multilib Repository if missing or commented out
if ! grep -q "^\[multilib\]" /etc/pacman.conf; then
    echo "==> Enabling multilib repository..."
    if grep -q "^#\[multilib\]" /etc/pacman.conf; then
        sudo sed -i '/^#\[multilib\]/s/^#//' /etc/pacman.conf
        sudo sed -i '/^\[multilib\]/{n;s/^#//}' /etc/pacman.conf
    else
        printf "\n[multilib]\nInclude = /etc/pacman.d/mirrorlist\n" | sudo tee -a /etc/pacman.conf
    fi
fi

# --- APP CONFIGURATION LISTS ---
PACMAN_APPS=(
    alsa-utils amdgpu_top amdsmi android-file-transfer btrfs-progs conky cups feh
    file-roller firefox gammastep geany geany-plugins git glfw gnucash grim grsync gthumb gvfs
    hplip htop hunspell-en_ca hyphen-en imagemagick jdk-openjdk jdk8-openjdk
    keepassxc kitty lib32-gnutls lib32-gtk3 lib32-libva lib32-libva-mesa-driver
    lib32-libxcomposite lib32-libxinerama lib32-mesa lib32-opencl-icd-loader lib32-pipewire
    lib32-vulkan-icd-loader lib32-vulkan-intel lib32-vulkan-radeon libappindicator-gtk3
    libreoffice-fresh libva-mesa-driver linux-headers lutris mako man-db mesa mpg123 mpv ncdu
    noto-fonts-emoji nwg-look obsidian opencl-icd-loader otf-font-awesome otf-montserrat
    pacman-contrib pavucontrol pipewire pipewire-alsa pipewire-pulse prismlauncher protontricks
    python-pipx qbittorrent qt5-wayland qt5ct qt6-wayland reflector slurp smartmontools steam
    swaybg swayidle swaylock sysstat thunar thunar-archive-plugin thunderbird ttf-dejavu
    ttf-droid ttf-liberation unrar virtualbox virtualbox-host-dkms vulkan-icd-loader
    vulkan-intel vulkan-radeon waybar wget wine-staging wl-clipboard wofi xf86-video-amdgpu
    xdg-desktop-portal-gtk xorg-xlsclients xorg-xwayland ydotool zathura
)

AUR_APPS=(
    bibata-cursor-theme-bin
    calibre-bin
    catppuccin-gtk-theme-frappe
    catppuccin-gtk-theme-macchiato
    catppuccin-gtk-theme-mocha
    downgrade
    heroic-games-launcher-bin
    mcomix
    nsxiv-demon
    prelockd
    swaytools
    tartube
    wpgtk
    xnconvert
    yfinance
)

# ==> Synchronize official packages
echo "==> Synchronizing system packages..."
sudo pacman -Syu --needed --noconfirm "${PACMAN_APPS[@]}"

# ==> Install yay safely inside an isolated temporary sandbox
if ! command -v yay &> /dev/null; then
    echo "==> Preparing AUR helper (yay)..."
    YAY_DIR=$(mktemp -d)
    git clone https://aur.archlinux.org/yay-bin.git "$YAY_DIR"
    (
        cd "$YAY_DIR"
        makepkg -si --noconfirm
    )
    rm -rf "$YAY_DIR"
fi

# ==> Run AUR software provisioning routines
echo "==> Refreshing AUR applications..."
yay -S --needed --noconfirm \
    --answerclean All \
    --answerdiff None \
    --answerupgrade None \
    "${AUR_APPS[@]}"

# ==> Clone and configure profile runtime assets
echo "==> Resolving dotfiles tracking tree..."
DOTFILES_DIR="$HOME/.dotfiles"
DOTFILES_REPO="https://github.com/kleshas/dotfiles"

if [ -d "$DOTFILES_DIR/.git" ]; then
    git -C "$DOTFILES_DIR" pull --ff-only
elif [ ! -e "$DOTFILES_DIR" ]; then
    git clone "$DOTFILES_REPO" "$DOTFILES_DIR"
else
    echo "Warning: $DOTFILES_DIR exists and is not a git repository; skipping clone/pull." >&2
fi

# Deploy profile files idempotently (only back up if content differs)
for profile_file in .profile .bashrc .bash_profile .Xresources .Xdefaults; do
    src="$DOTFILES_DIR/$profile_file"
    dst="$HOME/$profile_file"

    if [ -f "$src" ]; then
        if [ -f "$dst" ] && ! cmp -s "$src" "$dst"; then
            cp "$dst" "${dst}.bak"
        fi
        cp "$src" "$dst"
    fi
done

# ==> Executing GNU Stow safely across package directories
echo "==> Executing GNU Stow..."
if [ -d "$DOTFILES_DIR/stow" ]; then
    for pkg_dir in "$DOTFILES_DIR/stow"/*/; do
        [ -d "$pkg_dir" ] || continue
        pkg_name=$(basename "$pkg_dir")
        stow --restow -d "$DOTFILES_DIR/stow" -t "$HOME" "$pkg_name"
    done
fi

# Apply git identity settings idempotently
git config --global user.email "kleshas@mailbox.org"
git config --global user.name "kleshas"

# ==> System Configurations & Housekeeping
echo "==> Configuring system services & reflector..."
sudo mkdir -p /etc/xdg/reflector
printf '%s\n' "--protocol https --age 12 --sort rate --latest 5 --save /etc/pacman.d/mirrorlist" |
    sudo tee /etc/xdg/reflector/reflector.conf > /dev/null

sudo systemctl enable reflector.service cups.service fstrim.timer prelockd.service

# Sync /etc/crypttab only if present in dotfiles and content changed
if [ -f "$DOTFILES_DIR/crypttab" ]; then
    if [ ! -f /etc/crypttab ] || ! cmp -s "$DOTFILES_DIR/crypttab" /etc/crypttab; then
        [ -f /etc/crypttab ] && sudo cp /etc/crypttab /etc/crypttab.bak
        sudo cp "$DOTFILES_DIR/crypttab" /etc/crypttab
        sudo chmod 0600 /etc/crypttab
    fi
fi

# Append non-comment, non-empty lines from dotfiles/fstab only if not already present
if [ -f "$DOTFILES_DIR/fstab" ]; then
    backed_up_fstab=0

    while IFS= read -r line || [ -n "$line" ]; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue

        if ! sudo grep -qxF "$line" /etc/fstab; then
            if [ "$backed_up_fstab" -eq 0 ]; then
                sudo cp /etc/fstab /etc/fstab.bak
                backed_up_fstab=1
            fi
            printf '%s\n' "$line" | sudo tee -a /etc/fstab > /dev/null
        fi
    done < "$DOTFILES_DIR/fstab"
fi

# Clean cache at the end
echo "==> Sweeping pacman cache..."
sudo pacman -Sc --noconfirm

echo "==> Installation completely finished! System ready for restart."
