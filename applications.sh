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
sudo systemctl enable --now systemd-resolved.service
sudo rm -f /etc/resolv.conf && sudo ln -s ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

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
    # Wayland & Sway Desktop Environment
    sway swaybg swayidle swaylock waybar wofi mako
    gammastep grim slurp wl-clipboard ydotool
    nwg-look qt5ct qt5-wayland qt6-wayland
    xdg-desktop-portal-gtk xorg-xlsclients xorg-xwayland

    # Audio (PipeWire)
    pipewire pipewire-alsa pipewire-pulse wireplumber
    alsa-utils pavucontrol

    # Graphics, Drivers & Hardware Monitoring (AMD)
    mesa vulkan-icd-loader vulkan-radeon opencl-icd-loader glfw
    amdgpu_top amdsmi htop sysstat smartmontools

    # 32-bit Libraries (Gaming & Compatibility)
    lib32-gnutls lib32-gtk3 lib32-libva lib32-libxcomposite
    lib32-libxinerama lib32-mesa lib32-opencl-icd-loader
    lib32-pipewire lib32-vulkan-icd-loader lib32-vulkan-radeon

    # Gaming & Emulation
    steam lutris wine-staging protontricks prismlauncher

    # File Management & Archiving
    thunar thunar-archive-plugin gvfs file-roller unrar
    android-file-transfer grsync ncdu

    # Applications & Productivity
    firefox thunderbird keepassxc libreoffice-fresh gnucash
    obsidian zathura feh gthumb nsxiv mpv mpg123 qbittorrent

    # Development, Virtualization & CLI Tools
    git kitty geany geany-plugins jdk-openjdk jdk8-openjdk
    python-pipx jq imagemagick wget
    virtualbox virtualbox-host-dkms linux-headers

    # System Utilities, Printing & Fonts
    btrfs-progs conky cups hplip man-db pacman-contrib reflector
    libappindicator-gtk3 hunspell-en_ca hyphen-en
    noto-fonts-emoji otf-font-awesome otf-montserrat
    ttf-dejavu ttf-droid ttf-liberation
)

AUR_APPS=(
    bibata-cursor-theme-bin
    calibre-bin
    downgrade
    heroic-games-launcher-bin
    mcomix
    python-yfinance
    swaytools
    tartube
    wpgtk
    xnconvert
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

# ==> Clone and update dotfiles repository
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

# ==> Link dotfiles, ~/.config assets, and wpgtk templates
echo "==> Linking dotfiles and configuration assets..."
LINK_SCRIPT="$DOTFILES_DIR/.scripts/link-dotfiles.sh"

if [ -f "$LINK_SCRIPT" ]; then
    bash "$LINK_SCRIPT" "$DOTFILES_DIR"
else
    echo "Warning: $LINK_SCRIPT not found; skipping symlink step." >&2
fi

# Apply git identity settings idempotently
git config --global user.email "kleshas@mailbox.org"
git config --global user.name "kleshas"

# ==> System Configurations & Housekeeping
echo "==> Configuring system services & reflector..."
sudo mkdir -p /etc/xdg/reflector
printf '%s\n' "--protocol https --age 12 --sort rate --latest 5 --save /etc/pacman.d/mirrorlist" |
    sudo tee /etc/xdg/reflector/reflector.conf > /dev/null

sudo systemctl enable reflector.timer cups.service fstrim.timer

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
