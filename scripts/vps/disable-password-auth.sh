#!/usr/bin/env bash
# Disables SSH password authentication. Kept separate from bootstrap-vps.sh on purpose: run it
# only after key login has been confirmed from a second, independent SSH connection, so a broken
# key setup cannot lock the host out. It is not a step to run blind inside a bulk bootstrap.
#
#   ssh -o BatchMode=yes anwisa-vps1 'bash -s' < scripts/vps/disable-password-auth.sh
#
# If key login ever breaks, the way back in is the provider panel's VNC console, not SSH.
set -euo pipefail

# `sshd -T` prints the effective, merged configuration, the only thing worth checking here.
# Grepping sshd_config's own text is not enough: Ubuntu 24.04's sshd_config opens with
# `Include /etc/ssh/sshd_config.d/*.conf` before its own directives, and sshd keeps the first
# value it reads for each keyword. A cloud-init drop-in such as
# /etc/ssh/sshd_config.d/50-cloud-init.conf with `PasswordAuthentication yes` therefore wins over
# `PasswordAuthentication no` further down in the main file, while `sshd -t` validates clean and
# `reload` succeeds. Editing and grepping only the main file would report success with password
# login still live.
if [ "$(sshd -T | grep -i '^passwordauthentication' | awk '{print tolower($2)}')" = "no" ]; then
  echo "PasswordAuthentication already no (effective config via sshd -T) - nothing to do."
  exit 0
fi

conf=/etc/ssh/sshd_config
override=/etc/ssh/sshd_config.d/10-disable-password-auth.conf
# Numbered below cloud-init's 50- so the sorted Include (first match wins) reads this file's value
# first. Editing 50-cloud-init.conf instead would not last: cloud-init's ssh module can rewrite
# that file on a later boot (frequency "always") and bring password login back.
if [ -f "$conf" ]; then
  cp "$conf" "$conf.bak.$(date +%Y%m%d%H%M%S)"
fi
printf 'PasswordAuthentication no\n' > "$override"

sshd -t   # fail loudly before touching the running service
systemctl reload ssh || systemctl restart ssh.socket
echo "PasswordAuthentication set to no via $override and sshd reloaded."

effective="$(sshd -T | grep -i '^passwordauthentication' | awk '{print tolower($2)}')"
echo "Effective PasswordAuthentication (sshd -T): $effective"
if [ "$effective" != "no" ]; then
  echo "FAIL: sshd -T still reports PasswordAuthentication=$effective after reload - something else is still overriding this. Check /etc/ssh/sshd_config.d/ for a file sorting ahead of $override." >&2
  exit 1
fi
