#!/bin/bash
set -euo pipefail

# Error trap for debugging
trap 'echo ""; echo "ERROR: Bootstrap failed at line $LINENO"; exit 1' ERR

# Debian Trixie -> Niri setup script
# Run as your regular user (will prompt for sudo as needed)

USERNAME="${1:-$(whoami)}"
GRUB_RESOLUTION="${2:-1280x720}"

echo "==> Setting up niri for user: $USERNAME"
echo "==> GRUB resolution: $GRUB_RESOLUTION"
echo ""

# --- Brave Browser ---
if [ -f /etc/apt/sources.list.d/brave-browser-release.list ]; then
    echo "==> Brave repository already configured, skipping..."
else
    echo "==> Adding Brave repository..."
    # Key is already in binary gpg format, no dearmor needed
    curl -fsSL https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg | \
        sudo tee /usr/share/keyrings/brave-browser-archive-keyring.gpg > /dev/null
    echo "deb [arch=amd64 signed-by=/usr/share/keyrings/brave-browser-archive-keyring.gpg] https://brave-browser-apt-release.s3.brave.com/ stable main" | \
        sudo tee /etc/apt/sources.list.d/brave-browser-release.list > /dev/null
fi

# --- 1Password ---
if [ -f /etc/apt/sources.list.d/1password.list ]; then
    echo "==> 1Password repository already configured, skipping..."
else
    echo "==> Adding 1Password repository..."
    curl -fsSL https://downloads.1password.com/linux/keys/1password.asc | \
        sudo gpg --batch --yes --dearmor -o /usr/share/keyrings/1password-archive-keyring.gpg

    echo "deb [arch=amd64 signed-by=/usr/share/keyrings/1password-archive-keyring.gpg] https://downloads.1password.com/linux/debian/amd64 stable main" | \
        sudo tee /etc/apt/sources.list.d/1password.list > /dev/null

    sudo mkdir -p /etc/debsig/policies/AC2D62742012EA22/
    curl -fsSL https://downloads.1password.com/linux/debian/debsig/1password.pol | \
        sudo tee /etc/debsig/policies/AC2D62742012EA22/1password.pol > /dev/null

    sudo mkdir -p /usr/share/debsig/keyrings/AC2D62742012EA22
    curl -fsSL https://downloads.1password.com/linux/keys/1password.asc | \
        sudo gpg --batch --yes --dearmor -o /usr/share/debsig/keyrings/AC2D62742012EA22/debsig.gpg
fi

# --- System packages ---
echo "==> Installing system packages..."
sudo apt update
sudo apt install -y \
    brave-browser \
    1password \
    rustup \
    gcc clang pkg-config \
    libudev-dev libgbm-dev libxkbcommon-dev libegl1-mesa-dev libxcb-cursor-dev \
    libwayland-dev libinput-dev libdbus-1-dev libsystemd-dev \
    libseat-dev libpipewire-0.3-dev libpango1.0-dev libdisplay-info-dev \
    alacritty fuzzel pipewire wireplumber \
    xdg-desktop-portal-gtk fonts-noto polkitd \
    fonts-terminus git nautilus \
    iwd resolvconf

# --- Rust setup ---
echo "==> Setting up Rust..."
export PATH="$HOME/.cargo/bin:$PATH"
rustup default stable
cargo install --locked cargo-deb

# --- Build niri ---
if command -v niri &>/dev/null; then
    echo "==> niri already installed, skipping build..."
else
    echo "==> Cloning and building niri..."
    NIRI_DIR="$HOME/niri"

    if [ -d "$NIRI_DIR" ]; then
        echo "    niri directory exists, pulling latest..."
        git -C "$NIRI_DIR" fetch --tags
    else
        git clone https://github.com/YaLTeR/niri.git "$NIRI_DIR"
    fi

    # Checkout latest stable tag
    LATEST_TAG=$(git -C "$NIRI_DIR" tag --sort=-v:refname | head -1)
    if [ -n "$LATEST_TAG" ]; then
        echo "    Checking out latest stable: $LATEST_TAG"
        git -C "$NIRI_DIR" checkout "$LATEST_TAG"
    else
        echo "    WARNING: No tags found, building from HEAD"
    fi

    echo "==> Building niri .deb package (this may take a while)..."
    cargo deb --manifest-path "$NIRI_DIR/Cargo.toml" -p niri

    # Install niri
    echo "==> Installing niri..."
    NIRI_DEB=$(ls -t "$NIRI_DIR/target/debian/niri_"*.deb 2>/dev/null | head -1)
    if [ -n "$NIRI_DEB" ]; then
        sudo dpkg -i "$NIRI_DEB" || sudo apt install -f -y
    else
        echo "ERROR: No niri .deb found in $NIRI_DIR/target/debian/"
        exit 1
    fi
fi

# --- GRUB configuration ---
echo "==> Configuring GRUB resolution..."
if grep -q "^GRUB_GFXMODE=" /etc/default/grub; then
    sudo sed -i "s/^GRUB_GFXMODE=.*/GRUB_GFXMODE=$GRUB_RESOLUTION/" /etc/default/grub
else
    echo "GRUB_GFXMODE=$GRUB_RESOLUTION" | sudo tee -a /etc/default/grub > /dev/null
fi
sudo update-grub

# --- Console font for HiDPI ---
echo "==> Configuring console font..."
sudo tee /etc/default/console-setup > /dev/null << 'EOF'
ACTIVE_CONSOLES="/dev/tty[1-6]"
CHARMAP="UTF-8"
CODESET="guess"
FONTFACE="TerminusBold"
FONTSIZE="16x32"
EOF
sudo update-initramfs -u

# --- Auto-login on tty1 ---
echo "==> Setting up auto-login for $USERNAME on tty1..."
sudo mkdir -p /etc/systemd/system/getty@tty1.service.d
sudo tee /etc/systemd/system/getty@tty1.service.d/autologin.conf > /dev/null << EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin $USERNAME --noclear %I \$TERM
EOF

# --- Add user to required groups ---
echo "==> Adding $USERNAME to video, input, render groups..."
sudo usermod -aG video,input,render "$USERNAME"

# --- Set systemd default target ---
echo "==> Setting default target to multi-user..."
sudo systemctl set-default multi-user.target

# --- WiFi with iwd ---
echo "==> Configuring iwd for WiFi..."

# Configure iwd
sudo mkdir -p /etc/iwd
sudo tee /etc/iwd/main.conf > /dev/null << 'EOF'
[General]
EnableNetworkConfiguration=true

[Network]
NameResolvingService=resolvconf
EOF

# Configure NetworkManager to use iwd backend (passive)
sudo mkdir -p /etc/NetworkManager/conf.d
sudo tee /etc/NetworkManager/conf.d/iwd.conf > /dev/null << 'EOF'
[device]
wifi.backend=iwd
EOF

# Prompt for WiFi credentials
echo ""
echo "==> WiFi Setup"
read -rp "    WiFi network name (SSID): " WIFI_SSID
read -rp "    WiFi password: " WIFI_PASSWORD

if [ -n "$WIFI_SSID" ] && [ -n "$WIFI_PASSWORD" ]; then
    # Create iwd network config
    sudo mkdir -p /var/lib/iwd
    sudo tee "/var/lib/iwd/${WIFI_SSID}.psk" > /dev/null << EOF
[Security]
Passphrase=${WIFI_PASSWORD}
EOF
    sudo chmod 600 "/var/lib/iwd/${WIFI_SSID}.psk"

    # Clean up /etc/network/interfaces (remove wpa_supplicant wifi config)
    echo "    Cleaning up /etc/network/interfaces..."
    sudo cp /etc/network/interfaces /etc/network/interfaces.bak 2>/dev/null || true
    sudo tee /etc/network/interfaces > /dev/null << 'INTERFACES'
# This file describes the network interfaces available on your system
# and how to activate them. For more information, see interfaces(5).

source /etc/network/interfaces.d/*

# The loopback network interface
auto lo
iface lo inet loopback
INTERFACES

    # Switch from wpa_supplicant to iwd
    echo "==> Switching to iwd..."
    sudo systemctl disable --now wpa_supplicant 2>/dev/null || true
    sudo systemctl enable --now iwd

    # Wait for connection
    echo "    Waiting for WiFi connection..."
    sleep 3

    if ping -c 1 -W 5 8.8.8.8 &>/dev/null; then
        echo "    WiFi connected successfully!"
    else
        echo "    WARNING: WiFi may not be connected. Check with 'iwctl station wlan0 show'"
    fi

    echo ""
    echo "    WiFi config stored in: /var/lib/iwd/${WIFI_SSID}.psk"
    echo "    To fix SSID/password: sudo vi \"/var/lib/iwd/${WIFI_SSID}.psk\""
    echo "    To connect to a different network: iwctl"
else
    echo "    Skipping WiFi setup (no credentials provided)"
    echo "    You can configure WiFi later with: iwctl"
fi

echo ""
echo "==> Setup complete!"
echo ""
echo "To start niri manually after reboot:"
echo "    niri-session"
echo ""
echo "Reboot to apply changes."

