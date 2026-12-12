#!/bin/sh
# Read-only: prints a node's OS and k3s settings, so they can be captured in
# the Ansible setup under infra/ansible/. Changes nothing on the node.
#
# Usage, from your laptop (replace pi5 with the node's SSH name):
#   ssh pi5 'sudo sh -s' < infra/scripts/collect-node-info.sh > .local/pi5-info.txt
#
# Token-like values are replaced by <hidden>. Still read the output before
# sharing it anywhere.

hide() {
  # Mask values of keys that look like secrets (token, password, secret, key).
  sed -E 's/((token|TOKEN|password|PASSWORD|secret|SECRET|key|KEY)[A-Za-z_-]*[[:space:]]*[:=][[:space:]]*).*/\1<hidden>/'
}
section() { printf '\n===== %s =====\n' "$1"; }
show() {  # show <file>: print the file with secrets masked, or say it's missing
  if [ -e "$1" ]; then hide < "$1"; else echo "(missing: $1)"; fi
}

section "host";            hostnamectl 2>/dev/null; uname -m; . /etc/os-release && echo "$PRETTY_NAME"
section "users";           getent passwd | awk -F: '$3>=1000 && $3<60000 && $7 !~ /(nologin|false)$/ {print $1, $6, $7}'
section "network";         ip -br addr
section "k3s version";     /usr/local/bin/k3s --version 2>&1 | head -1
section "k3s services";    systemctl list-unit-files 'k3s*' --no-legend
section "k3s.service ExecStart"; systemctl cat k3s 2>/dev/null | sed -n '/^ExecStart/,/^$/p' | hide
section "k3s-agent.service ExecStart"; systemctl cat k3s-agent 2>/dev/null | sed -n '/^ExecStart/,/^$/p' | hide
section "service env files"
for f in /etc/systemd/system/k3s*.env; do [ -e "$f" ] && { echo "--- $f"; sed -E 's/=.*/=<hidden>/' "$f"; }; done
section "/etc/rancher/k3s"; ls -la /etc/rancher/k3s 2>&1
section "config.yaml";     show /etc/rancher/k3s/config.yaml
section "config.yaml.d";   for f in /etc/rancher/k3s/config.yaml.d/*; do [ -e "$f" ] && { echo "--- $f"; show "$f"; }; done
section "registries.yaml"; show /etc/rancher/k3s/registries.yaml
section "server datastore"; ls /var/lib/rancher/k3s/server/db 2>&1
section "auto-deploy manifests (server/manifests)"; ls -la /var/lib/rancher/k3s/server/manifests 2>&1
section "cmdline.txt";     cat /boot/firmware/cmdline.txt 2>&1
section "config.txt (no comments)"; grep -vE '^\s*(#|$)' /boot/firmware/config.txt 2>&1
section "cgroup controllers"; cat /sys/fs/cgroup/cgroup.controllers
section "disks";           lsblk -o NAME,SIZE,TYPE,FSTYPE,UUID,MOUNTPOINTS
section "fstab";           grep -vE '^\s*(#|$)' /etc/fstab
section "/data";           findmnt /data 2>&1; ls /data 2>&1
section "swap";            swapon --show 2>&1; free -h
section "manually installed packages"; apt-mark showmanual
section "enabled services"; systemctl list-unit-files --type=service --state=enabled --no-legend
section "timers";          systemctl list-timers --all --no-legend
section "custom units in /etc/systemd/system"; ls /etc/systemd/system
section "cron";            ls /etc/cron.d 2>&1; crontab -l 2>&1; for u in $(getent passwd | awk -F: '$3>=1000 && $3<60000 && $7 !~ /(nologin|false)$/ {print $1}'); do echo "--- $u"; crontab -l -u "$u" 2>&1; done
section "sysctl overrides"; grep -rhvE '^\s*(#|$)' /etc/sysctl.d/ /etc/sysctl.conf 2>/dev/null
section "kernel modules loaded at boot"; grep -rhvE '^\s*(#|$)' /etc/modules /etc/modules-load.d/ 2>/dev/null
section "unattended-upgrades"; dpkg -l unattended-upgrades 2>/dev/null | tail -1
