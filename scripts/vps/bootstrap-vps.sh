#!/usr/bin/env bash
# Base setup of a CI host. Idempotent: safe to re-run. Runs as root over SSH, through the
# host's alias (scripts/vps/README.md, "Access from every device"):
#
#   ssh -o BatchMode=yes anwisa-vps1 'bash -s' < scripts/vps/bootstrap-vps.sh
#
# It does not touch PasswordAuthentication: scripts/vps/disable-password-auth.sh does that as a
# separate step, run only after key login works from a second, separate connection.
set -uo pipefail

echo "== apt update/upgrade =="
export DEBIAN_FRONTEND=noninteractive
apt-get update -y || exit 1
apt-get upgrade -y
# No `set -e` from here on: `apt-get upgrade` can exit non-zero only because of the grub-pc
# case handled right below while every other package upgraded, and a hard stop would discard
# that work. Every step below that must abort checks its own exit status instead.

echo "== grub-pc device mismatch =="
# The provider's image can carry a grub-pc debconf install device that does not exist on the
# host (/dev/vda on a host whose root disk is a SCSI /dev/sda). `grub-install` then fails on
# every apt run ("/dev/vda does not exist, so cannot grub-install to it!") and leaves grub-pc
# half-configured. Repoint debconf at the disk that holds the root filesystem now, not at a
# fixed device name, so the step stays right if the device name changes.
if dpkg --audit 2>/dev/null | grep -q '^ grub-pc'; then
  root_disk="/dev/$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null | head -1)"
  if [ -b "$root_disk" ]; then
    echo "grub-pc half-configured; repointing debconf at $root_disk"
    echo "grub-pc grub-pc/install_devices multiselect $root_disk" | debconf-set-selections
    echo "grub-pc grub-pc/install_devices_disks_changed multiselect $root_disk" | debconf-set-selections
    dpkg --configure -a
  else
    echo "grub-pc half-configured but could not resolve the root block device - leaving it for manual attention (not fatal to the rest of this script)."
  fi
fi

echo "== unattended-upgrades =="
apt-get install -y unattended-upgrades
# The package can be installed with its periodic timer off (both knobs "0"). Set both
# explicitly instead of trusting the package default.
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
systemctl enable --now unattended-upgrades

echo "== git =="
apt-get install -y git

echo "== curl =="
# The PowerShell 7 install below uses curl. Installing it here makes a missing curl fail with a
# clear message instead of "curl: command not found" deep inside the pwsh block.
apt-get install -y curl

echo "== PowerShell 7 =="
if ! command -v pwsh >/dev/null 2>&1; then
  tmp_deb="$(mktemp --suffix=.deb)"
  # Microsoft's packages-microsoft-prod repository setup for Ubuntu. If the URL returns 404 for
  # a new release, check https://learn.microsoft.com/powershell/scripting/install/install-ubuntu
  # for the current release mapping before editing it.
  source /etc/os-release
  curl -fsSL "https://packages.microsoft.com/config/ubuntu/${VERSION_ID}/packages-microsoft-prod.deb" -o "$tmp_deb"
  dpkg -i "$tmp_deb"
  rm -f "$tmp_deb"
  apt-get update -y
  apt-get install -y powershell
fi

echo "== missing SSH host keys =="
# sshd_config lists rsa, ecdsa and ed25519 host keys, but the image can ship only the rsa one;
# every client probe that does not offer RSA then logs "Unable to negotiate ... no matching host
# key type found". ssh-keygen -A creates only the missing keys and never touches an existing one.
ssh-keygen -A
systemctl reload ssh || systemctl restart ssh.socket

echo "== timezone =="
# Asia/Bangkok is the image default and the host clock is NTP-synced; it is set explicitly so a
# rebuilt host keeps the same timezone.
timedatectl set-timezone Asia/Bangkok

echo "== unprivileged user: rfg =="
# The runner service account: every runner on the host runs as this user, in its home directory.
if ! id rfg >/dev/null 2>&1; then
  adduser --disabled-password --gecos "" rfg
  usermod -aG sudo rfg
fi
# The key install runs on every run, outside the `id rfg` guard above: a run that created the
# user and then failed to copy the key would otherwise leave the user without a key for good,
# because every later run skips the guarded block. install/cp/chown/chmod are idempotent.
install -d -m 700 -o rfg -g rfg /home/rfg/.ssh
cp /root/.ssh/authorized_keys /home/rfg/.ssh/authorized_keys
chown rfg:rfg /home/rfg/.ssh/authorized_keys
chmod 600 /home/rfg/.ssh/authorized_keys

echo "== verification =="
# `set -e` is off in this script (see the note after `apt-get upgrade -y`), so each failure is
# checked here explicitly.
fail=0
command -v pwsh >/dev/null 2>&1 || { echo "FAIL: pwsh not on PATH"; fail=1; }
command -v git >/dev/null 2>&1 || { echo "FAIL: git not on PATH"; fail=1; }
id rfg >/dev/null 2>&1 || { echo "FAIL: rfg user not created"; fail=1; }
[ -s /home/rfg/.ssh/authorized_keys ] || { echo "FAIL: rfg has no authorized_keys"; fail=1; }
[ -f /etc/ssh/ssh_host_ecdsa_key ] || { echo "FAIL: ecdsa host key missing"; fail=1; }
[ -f /etc/ssh/ssh_host_ed25519_key ] || { echo "FAIL: ed25519 host key missing"; fail=1; }
systemctl is-active --quiet unattended-upgrades || { echo "FAIL: unattended-upgrades not active"; fail=1; }

echo "== versions =="
cat /etc/os-release
pwsh --version
git --version

if [ "$fail" -ne 0 ]; then
  echo "== bootstrap-vps.sh FINISHED WITH FAILURES - see FAIL lines above =="
  exit 1
fi
echo "== bootstrap-vps.sh done =="
