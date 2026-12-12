# Node provisioning (Pi 4)

The Pi 4 (`raspberrypi4b`, k3s agent) is set up from code in [infra/](../infra/), so reinstalling it (new SD card, broken card) is: flash, copy one file, run one command. pi5 (k3s server) is still set up by hand, see [README → Bootstrapping](../README.md#bootstrapping-a-new-cluster).

| What | Where | Applied by |
|---|---|---|
| Hostname, admin user, SSH key, timezone | [infra/cloud-init/raspberrypi4b/user-data](../infra/cloud-init/raspberrypi4b/user-data) | cloud-init, on first boot |
| OS packages and updates, memory cgroup, I2C (BME280), `/data` | [infra/ansible/roles/base](../infra/ansible/roles/base/) | Ansible, from your laptop |
| k3s agent install, node labels | [infra/ansible/roles/k3s](../infra/ansible/roles/k3s/), labels in [host_vars/raspberrypi4b.yml](../infra/ansible/host_vars/raspberrypi4b.yml) | Ansible, from your laptop |
| k3s join token | `.local/k3s-token` (gitignored) | read by Ansible, never committed |

Ansible is pushed from a laptop, not pulled by the Pi: OS changes and reboots are rare and are better started by hand. Run it again after merging a change under `infra/`; it only changes what differs.

How the parts fit:
- **k3s version.** The playbook installs the version pinned in the `k3s-agent` Plan in [manifests/system-upgrade-controller/plans.yaml](../manifests/system-upgrade-controller/plans.yaml), so a fresh node joins at the version the cluster runs. It only installs k3s when it's missing; upgrades stay with system-upgrade-controller ([docs/k3s-upgrade.md](k3s-upgrade.md)). If the installed version differs from the Plan, the playbook prints a warning and leaves it alone.
- **Node labels.** They go into `node-label` in `/etc/rancher/k3s/config.yaml`, so the node registers with them. k3s applies `node-label` only at registration, so the playbook also runs `kubectl label --overwrite` from your laptop (current kubeconfig context). Changing a label in `host_vars` and running the playbook updates the cluster. Labels removed from `host_vars` are not removed from the node; do that with `kubectl label node raspberrypi4b <key>-`.
- **Join settings.** The k3s install script stores `K3S_URL` and `K3S_TOKEN` in `/etc/systemd/system/k3s-agent.service.env`, as before, so the manual upgrade in [docs/k3s-upgrade.md](k3s-upgrade.md#manual-upgrade-fallback) still works.

## One-time setup on the laptop

1. Install Ansible (pinned in [requirements.txt](../infra/ansible/requirements.txt), updated by Renovate):
   ```bash
   python3 -m venv ~/.venvs/homelab && . ~/.venvs/homelab/bin/activate
   pip install -r infra/ansible/requirements.txt
   ```
   `kubectl` must be installed and pointing at this cluster.
2. Put your SSH **public** key into [user-data](../infra/cloud-init/raspberrypi4b/user-data) in place of `REPLACE_WITH_YOUR_PUBLIC_KEY`, and commit it (a public key is not a secret). If you want another username than `homelab`, change it there and `ansible_user` in [inventory.yml](../infra/ansible/inventory.yml).
3. Copy the join token from the current Pi 4, and check the server URL:
   ```bash
   mkdir -p .local
   ssh raspberrypi4b "sudo sh -c '. /etc/systemd/system/k3s-agent.service.env && echo \$K3S_TOKEN'" > .local/k3s-token
   ssh raspberrypi4b sudo grep K3S_URL /etc/systemd/system/k3s-agent.service.env
   ```
   The URL must match `k3s_server_url` in [group_vars/k3s_agents.yml](../infra/ansible/group_vars/k3s_agents.yml). If the old Pi 4 is gone, the token is on pi5: `sudo cat /var/lib/rancher/k3s/server/node-token`.

## Moving the Pi 4 to a new SD card

The Pi 4 runs zigbee2mqtt (pinned to it by `hw=zigbee-bridge`, because the Zigbee adapter is plugged in there). Its data, including the device database, is in a `local-path` volume **on the SD card**, under `/data/local-path-storage-provisioner/`. Without it every Zigbee device has to be paired again, so the backup in step 3 matters. Keep the old card untouched until the new one works.

**1. Check what's on the Pi 4 by hand.** Anything installed outside the cluster and not in the playbook is lost with the old card. Look for it, and add what's still needed to the playbook first:
```bash
ssh raspberrypi4b 'apt-mark showmanual; systemctl list-unit-files --state=enabled --type=service; crontab -l; sudo crontab -l; ls /etc/systemd/system'
```

**2. See which pods and volumes are on the node:**
```bash
kubectl get pods -A -o wide --field-selector spec.nodeName=raspberrypi4b
kubectl get pv -o custom-columns='NAME:.metadata.name,CLAIM:.spec.claimRef.namespace,PVC:.spec.claimRef.name,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[*].matchExpressions[*].values[*],PATH:.spec.hostPath.path' | grep -E 'NAME|raspberrypi4b'
```

**3. Stop the pods and back up the data.** Draining evicts zigbee2mqtt; it stays `Pending` (it can only run on this node), and Argo CD shows it as not healthy until step 9. Zigbee devices keep their pairing; only automations that go through Zigbee stop meanwhile.
```bash
kubectl drain raspberrypi4b --ignore-daemonsets --delete-emptydir-data
ssh raspberrypi4b 'sudo tar -C / -czf - data etc/rancher etc/systemd/system/k3s-agent.service.env' > .local/pi4-backup-$(date +%F).tgz
tar -tzf .local/pi4-backup-*.tgz | grep -c local-path-storage-provisioner   # not 0
```
The backup holds the join token and zigbee2mqtt's network key, so it stays in `.local/`.

**4. Remove the node from the cluster.** k3s keeps a password per node name; a fresh install with the same name is rejected (`Node password rejected`) until the old Node object is deleted, which also deletes that password. PersistentVolumes are not deleted with the node; they reattach when a node with the same hostname comes back.
```bash
kubectl delete node raspberrypi4b
ssh raspberrypi4b sudo poweroff
```

**5. Flash the new card** with Raspberry Pi Imager: *Raspberry Pi OS Lite (64-bit)*, Trixie or newer, **without** OS customisation (it would write its own `user-data`). Then copy [user-data](../infra/cloud-init/raspberrypi4b/user-data) onto the card's boot partition (`bootfs`), replacing the file there. Ethernet works without anything else; for Wi-Fi, edit `network-config` on the card (don't commit the password).

**6. Boot the Pi 4** with the new card and the Zigbee adapter plugged in. After a couple of minutes:
```bash
ssh-keygen -R raspberrypi4b.local   # the host key is new
ssh homelab@raspberrypi4b.local true
```

**7. Restore the data before k3s is installed,** so zigbee2mqtt finds its database the moment it's scheduled (otherwise it starts with an empty folder):
```bash
cat .local/pi4-backup-*.tgz | ssh homelab@raspberrypi4b.local 'sudo tar -C / -xzf - data'
```

**8. Run the playbook.** It reboots the Pi once (memory cgroup, I2C), installs the k3s agent, waits until the node is `Ready` and labels it:
```bash
cd infra/ansible
ansible-playbook site.yml
```

**9. Check:**
```bash
kubectl get nodes -L hw,storage                       # both Ready, same version, hw=zigbee-bridge on the Pi 4
kubectl -n smart-home get pods -o wide | grep zigbee  # Running on raspberrypi4b
ssh homelab@raspberrypi4b.local sudo i2cdetect -y 1   # BME280 at 76 or 77
df -h /
```
In the zigbee2mqtt frontend, the devices should be listed and report again. The new Node object is schedulable; the cordon from step 3 was on the old one.

**If something goes wrong,** go back to the old card: `kubectl delete node raspberrypi4b`, put the old card back and boot, then `kubectl label node raspberrypi4b hw=zigbee-bridge` (the old install has no `node-label` setting).

## Changing the setup later

Change the files under `infra/` in a PR like any other change, merge it, then run `ansible-playbook site.yml` from `infra/ansible/`. `ansible-playbook site.yml --check --diff` shows what would change first. Before opening the PR, run `ansible-playbook site.yml --syntax-check`.
