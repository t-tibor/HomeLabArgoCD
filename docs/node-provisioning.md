# Node provisioning

Both nodes' OS and k3s settings are code in [infra/](../infra/). For the Pi 4 (`pi4`, k3s agent) that covers a full reinstall (new SD card, broken card): flash with Raspberry Pi Imager, run one command. For pi5 (k3s server, control plane) Ansible manages the settings of the running node; a reinstall of pi5 is a new cluster and is not automated yet (see [pi5](#pi5-control-plane)).

| What | Where | Applied by |
|---|---|---|
| Hostname, admin user `pi`, SSH key, timezone (Pi 4) | Raspberry Pi Imager's OS customisation, not in Git | cloud-init, on first boot |
| OS packages and updates (both nodes) | [base_node](../infra/ansible/roles/base_node/) | Ansible, from your laptop |
| Capabilities, one role each (see [Roles](#roles)): logs in RAM, SD card mount options, I2C sensors, Zigbee adapter, NVMe SSD, swap on the SSD; the groups `pi` needs for the hardware (`i2c`, `dialout`) | [roles/](../infra/ansible/roles/), settings in each role's `defaults/main.yml` | Ansible, from your laptop |
| k3s install, memory cgroup, `/data` for local-path volumes, `/etc/rancher/k3s/config.yaml`, node labels | [k3s_node](../infra/ansible/roles/k3s_node/), labels and settings from the capability roles | Ansible, from your laptop |
| Which node is server or agent, SSH names | [inventory.yml](../infra/ansible/inventory.yml), [group_vars/](../infra/ansible/group_vars/) | Ansible |
| k3s join token | `.local/k3s-token` (gitignored) | read by Ansible, never committed |

Ansible is pushed from a laptop, not pulled by the Pi: OS changes and reboots are rare and are better started by hand. Run it again after merging a change under `infra/`; it only changes what differs.

## Roles

Each role is one capability, named for what the node is once it has it. [site.yml](../infra/ansible/site.yml) has one play per node that lists its roles, so the play reads as a description of the node:

| Role | The node... | pi5 | Pi 4 |
|---|---|:-:|:-:|
| [base_node](../infra/ansible/roles/base_node/) | is a Raspberry Pi OS 64-bit node: package upgrades, `unattended-upgrades` | ✓ | ✓ |
| [lazy_sd_writer](../infra/ansible/roles/lazy_sd_writer/defaults/main.yml) | writes to its SD card root filesystem in batches (`commit=60,noatime,lazytime`) | | ✓ |
| [ram_logging_node](../infra/ansible/roles/ram_logging_node/defaults/main.yml) | keeps the journal and all of `/var/log` in RAM, with small pod logs | ✓ | ✓ |
| [i2c_sensor_host](../infra/ansible/roles/i2c_sensor_host/) | has sensors on the I2C bus (BME280): I2C on, `i2c-tools` | | ✓ |
| [zigbee_bridge](../infra/ansible/roles/zigbee_bridge/defaults/main.yml) | has the Zigbee USB adapter: label `hw=zigbee-bridge`, checks the adapter is plugged in | | ✓ |
| [ssd_storage_node](../infra/ansible/roles/ssd_storage_node/defaults/main.yml) | keeps k3s and `/data` on an NVMe SSD: label `storage=ssd` | ✓ | |
| [ssd_swapper](../infra/ansible/roles/ssd_swapper/defaults/main.yml) | swaps to a partition on the SSD, not a file on the SD card | ✓ | |
| [k3s_node](../infra/ansible/roles/k3s_node/) | runs k3s (server or agent, from the inventory group): memory cgroup, `/data` for local-path volumes (`k3s_node_local_path_dir`), install, config, labels; last in every play | ✓ | ✓ |

- **Settings** are in each role's `defaults/main.yml`; override one for a single node in `host_vars/<node>.yml`. Values tied to one machine's hardware have no default and live only in `host_vars` (pi5's NVMe partition UUIDs, `ssd_storage_node_mounts`). Variables start with the role's name (`ram_logging_node_tmpfs_size`).
- **Labels and k3s settings belong to the role that needs them.** A role puts its node labels in `<role>_k3s_node_labels` and its `config.yaml` keys in `<role>_k3s_node_config` (e.g. `zigbee_bridge_k3s_node_labels: {hw: zigbee-bridge}`, `ram_logging_node_k3s_node_config` with the pod log `kubelet-arg`). `k3s_node` merges those of the roles listed in the node's play (`ansible_play_role_names`; lists are appended), so taking a role off a node also takes its label and settings with it. Setting such a variable in `group_vars` or `host_vars` changes it only on nodes that have the role. Settings of no particular capability go in `k3s_node_labels` / `k3s_node_config` in `group_vars` or `host_vars` (the server's `disable: [local-storage]` is in [group_vars/k3s_servers.yml](../infra/ansible/group_vars/k3s_servers.yml)).
- **Reboots.** The roles depend on `base_node` (its `Reboot` handler); `k3s_node` reboots once, before installing k3s, if any role asked for it. `ssd_swapper` doesn't depend on `ssd_storage_node` or k3s: it only needs a swap partition.
- **A new capability** gets its own role under `roles/`, with `meta/main.yml` depending on `base_node`, and is added to the plays of the nodes that have it, before `k3s_node`.

How the parts fit:
- **k3s config.** Ansible writes the whole `/etc/rancher/k3s/config.yaml` from the labels and settings of the node's roles (see [Roles](#roles); pi5: `disable: [local-storage]`, `storage=ssd`) and restarts k3s when it changes, keeping the previous file next to it as a backup. A setting that is only in the file on the node and not in Git is removed, so change k3s settings in Git, not on the node.
- **k3s version.** The playbook installs the version pinned in the matching Plan (`k3s-server` or `k3s-agent`) in [manifests/system-upgrade-controller/plans.yaml](../manifests/system-upgrade-controller/plans.yaml), so a fresh node joins at the version the cluster runs. It only installs k3s when it's missing; upgrades stay with system-upgrade-controller ([docs/k3s-upgrade.md](k3s-upgrade.md)). If the installed version differs from the Plan, the playbook prints a warning and leaves it alone.
- **Node labels.** They go into `node-label` in `/etc/rancher/k3s/config.yaml`, so the node registers with them. k3s applies `node-label` only at registration, so the playbook also runs `kubectl label --overwrite` from your laptop (current kubeconfig context). Changing a label in a role, adding a role or removing one and running the playbook updates the cluster. The playbook records the label keys it set in the node annotation `homelab.ansible/managed-labels` and removes those that are no longer in Git; labels it never set (by hand, or by k3s itself) are left alone.
- **Join settings.** The k3s install script stores `K3S_URL` and `K3S_TOKEN` in `/etc/systemd/system/k3s-agent.service.env`, as before, so the manual upgrade in [docs/k3s-upgrade.md](k3s-upgrade.md#manual-upgrade-fallback) still works.

## Running it

From `infra/ansible/`:
```bash
ansible all -m ping                              # can Ansible reach both nodes?
ansible-playbook site.yml --check --diff         # dry run: what would change
ansible-playbook site.yml                        # apply to both nodes
ansible-playbook site.yml --limit pi5            # one node only
ansible-playbook site.yml -e base_node_upgrade_packages=false   # skip the apt upgrade
```
Always do the dry run first when pi5 is involved: a changed `config.yaml` restarts k3s on the control plane (running pods keep going, the API is unavailable for a few seconds). The playbook never reboots a node for package updates; it reboots only if the memory cgroup or I2C had to be switched on, or when `/var/log` is first put on a RAM disk.

## SD card wear (Pi 4)

Measured in December 2026 (Prometheus `node_disk_written_bytes_total`, and [measure-sd-writes.sh](../infra/scripts/measure-sd-writes.sh) for which process and folder writes): the Pi 4 wrote about 2.5 GB/day to its SD card, in many small writes (about 10 KiB each), which wear SD cards the most. The biggest writers were journald, container logs (Argo CD, Headlamp) and Immich's Valkey snapshots. Several settings follow [DietPi](https://dietpi.com/docs/software/log_system/)'s; its hourly log wiping is left out, because it could empty a failing pod's log. Set in the Pi 4's [lazy_sd_writer](../infra/ansible/roles/lazy_sd_writer/defaults/main.yml) and [ram_logging_node](../infra/ansible/roles/ram_logging_node/defaults/main.yml) roles:

- **Journal in RAM** (`ram_logging_node_journal_max_use`): `Storage=volatile`, capped at 50 MB, in `/run/log/journal`. System logs from before a reboot or crash are gone. With `/var/log` in RAM too this keeps the journal in its own budget, so it can't crowd out pod logs.
- **`commit=60,noatime,lazytime` on the root filesystem** (`lazy_sd_writer_root_mount_opts`): ext4 collects writes for 60 s instead of 5 s, and file timestamps are only written out with other changes. A power cut loses at most the last minute of writes; the filesystem itself stays consistent. A clean reboot loses nothing.
- **All of `/var/log` in RAM** (`ram_logging_node_tmpfs_size: 128M`, like DietPi-RAMlog): a tmpfs, so pod logs (`/var/log/pods`) and every other log file are gone after a reboot. A failing pod's fresh logs (`kubectl logs`, `--previous`) are still there while the node runs. To fit, the kubelet keeps at most 2 × 1 MiB of logs per container (`container-log-max-size`/`-files` in `ram_logging_node_k3s_node_config`, default 5 × 10 MiB). A `systemd-tmpfiles` config recreates the folders programs expect (`/var/log/apt`, ...) at every boot; a node adds its own in `ram_logging_node_extra_tmpfiles` (pi5: `/var/log/postgresql`). Adding it reboots the node once, because mounting over `/var/log` while programs write there would hide their files.
- **No rsyslog**, so nothing writes the journal a second time to `/var/log/syslog`.

The app side (Valkey without snapshots, quieter Argo CD and Headlamp logs) is in the apps' values. To measure again:
```bash
ssh pi@pi4 'sudo sh -s 600' < infra/scripts/measure-sd-writes.sh
```

## One-time setup on the laptop

1. Install Ansible (pinned in [requirements.txt](../infra/ansible/requirements.txt), updated by Renovate):
   ```bash
   python3 -m venv ~/.venvs/homelab && . ~/.venvs/homelab/bin/activate
   pip install -r infra/ansible/requirements.txt
   ```
   `kubectl` must be installed and pointing at this cluster.
2. Both nodes use the user `pi` ([group_vars/all.yml](../infra/ansible/group_vars/all.yml) → `ansible_user`); to use another one, change it there and in Raspberry Pi Imager. Ansible needs `sudo` without a password for it; if it asks for one, add `--ask-become-pass` (`-K`).
3. Copy the join token from the current Pi 4, and check the server URL:
   ```bash
   mkdir -p .local
   ssh pi@pi4 "sudo sh -c '. /etc/systemd/system/k3s-agent.service.env && echo \$K3S_TOKEN'" > .local/k3s-token
   ssh pi@pi4 sudo grep K3S_URL /etc/systemd/system/k3s-agent.service.env
   ```
   The URL must match `k3s_server_url` in [group_vars/k3s_agents.yml](../infra/ansible/group_vars/k3s_agents.yml) (currently `https://pi5:6443`). Don't use a `.local` name there: k3s can't resolve mDNS names ([k3s#2085](https://github.com/k3s-io/k3s/issues/2085)). The new node must resolve the name on its own (router DNS), because cloud-init (set up by Imager) can rewrite `/etc/hosts` and drop any entry added by hand; check with `ssh pi@pi4 'grep pi5 /etc/hosts'`, and if it is there, use pi5's IP instead. The playbook checks that the node reaches the server before installing k3s. If the old Pi 4 is gone, the token is on pi5: `sudo cat /var/lib/rancher/k3s/server/node-token`.

## Moving the Pi 4 to a new SD card

The Pi 4 runs zigbee2mqtt (pinned to it by `hw=zigbee-bridge`, because the Zigbee adapter is plugged in there). Its data, including the device database, is in a `local-path` volume **on the SD card**, under `/data/local-path-storage-provisioner/`. Without it every Zigbee device has to be paired again, so the backup in step 3 matters. Keep the old card untouched until the new one works.

**1. Check what's on the Pi 4 by hand.** Anything installed outside the cluster and not in the playbook is lost with the old card. Look for it, and add what's still needed to the playbook first:
```bash
ssh pi@pi4 'apt-mark showmanual; systemctl list-unit-files --state=enabled --type=service; crontab -l; sudo crontab -l; ls /etc/systemd/system'
```

**2. See which pods and volumes are on the node:**
```bash
kubectl get pods -A -o wide --field-selector spec.nodeName=pi4
kubectl get pv -o custom-columns='NAME:.metadata.name,CLAIM:.spec.claimRef.namespace,PVC:.spec.claimRef.name,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[*].matchExpressions[*].values[*],PATH:.spec.hostPath.path' | grep -E 'NAME|pi4'
```

**3. Stop the pods and back up the data.** Draining evicts zigbee2mqtt; it stays `Pending` (it can only run on this node), and Argo CD shows it as not healthy until step 9. Zigbee devices keep their pairing; only automations that go through Zigbee stop meanwhile.
```bash
kubectl drain pi4 --ignore-daemonsets --delete-emptydir-data
ssh pi@pi4 'sudo tar -C / -czf - data etc/rancher etc/systemd/system/k3s-agent.service.env' > .local/pi4-backup-$(date +%F).tgz
tar -tzf .local/pi4-backup-*.tgz | grep -c local-path-storage-provisioner   # not 0
```
The backup holds the join token and zigbee2mqtt's network key, so it stays in `.local/`.

**4. Remove the node from the cluster.** k3s keeps a password per node name; a fresh install with the same name is rejected (`Node password rejected`) until the old Node object is deleted, which also deletes that password. PersistentVolumes are not deleted with the node; they reattach when a node with the same hostname comes back. If the new card gets a different hostname, they don't: see [Renaming the Pi 4](#renaming-the-pi-4).
```bash
kubectl delete node pi4
ssh pi@pi4 sudo poweroff
```

**5. Flash the new card** with Raspberry Pi Imager: *Raspberry Pi OS Lite (64-bit)*, Trixie or newer, with OS customisation: hostname `pi4`, user `pi`, SSH with your public key only (no password login), timezone `Europe/Budapest`. Imager writes these into `user-data` on the card's boot partition; nothing else is needed on the card, the playbook adds `pi` to the `i2c` and `dialout` groups. Ethernet works without anything else; set Wi-Fi in Imager if you need it.

If you change the hostname here, also change it in [inventory.yml](../infra/ansible/inventory.yml) and [site.yml](../infra/ansible/site.yml), and move zigbee2mqtt's volume before step 8 (see [Renaming the Pi 4](#renaming-the-pi-4)).

**6. Boot the Pi 4** with the new card and the Zigbee adapter plugged in. After a couple of minutes:
```bash
ssh-keygen -R pi4   # the host key is new
ssh pi@pi4 true
```

**7. Restore the data before k3s is installed,** so zigbee2mqtt finds its database the moment it's scheduled (otherwise it starts with an empty folder):
```bash
cat .local/pi4-backup-*.tgz | ssh pi@pi4 'sudo tar -C / -xzf - data'
```

**8. Run the playbook on the Pi 4 only.** It reboots the Pi once (memory cgroup, I2C, `/var/log` on a RAM disk), installs the k3s agent, waits until the node is `Ready` and labels it. Keep `--limit`: without it the playbook also runs on pi5 (package upgrades, swap move, k3s restart on the control plane) in the middle of the move.
```bash
cd infra/ansible
ansible-playbook site.yml --limit pi4
```

**9. Check:**
```bash
kubectl get nodes -L hw,storage                       # both Ready, same version, hw=zigbee-bridge on the Pi 4
kubectl -n smart-home get pods -o wide | grep zigbee  # Running on pi4
ssh pi@pi4 sudo i2cdetect -y 1   # BME280 at 76 or 77
df -h /
```
In the zigbee2mqtt frontend, the devices should be listed and report again. The new Node object is schedulable; the cordon from step 3 was on the old one.

**If something goes wrong,** go back to the old card: `kubectl delete node pi4`, put the old card back and boot, then `kubectl label node pi4 hw=zigbee-bridge` (the old install has no `node-label` setting).

## Renaming the Pi 4

The Pi 4 was called `raspberrypi4b` until the move to the 64 GB card in December 2026, when it became `pi4` (`ssh pi@pi4`). The Kubernetes node name is the hostname, so the Node object is `pi4` now too. Nothing in `apps/` or `manifests/` uses the node name (zigbee2mqtt is placed by the `hw=zigbee-bridge` label), but zigbee2mqtt's `local-path` PersistentVolume is pinned to the old name: its `nodeAffinity` says `kubernetes.io/hostname In [raspberrypi4b]`, and that field can't be changed. Until the volume is recreated for the new name, zigbee2mqtt stays `Pending` on the renamed node.

Do this after the old Node object is deleted (step 4) and before the playbook joins the renamed node (step 8), so zigbee2mqtt can't be scheduled in between. The data itself stays where it is: the folder under `/data/local-path-storage-provisioner/` keeps its name, only the Kubernetes objects change.

```bash
PV=$(kubectl -n smart-home get pvc data-volume-zigbee2mqtt-0 -o jsonpath='{.spec.volumeName}')
kubectl get pv "$PV" -o yaml > .local/zigbee2mqtt-pv-old.yaml   # keep, for the path and size
# Keep the volume's folder when the PV is deleted (the default policy would delete it).
kubectl patch pv "$PV" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
# Delete the claim and the pod; the StatefulSet recreates both, and the new claim
# waits (Pending), because no node has hw=zigbee-bridge yet.
kubectl -n smart-home delete pvc data-volume-zigbee2mqtt-0 --wait=false
kubectl -n smart-home delete pod zigbee2mqtt-0
kubectl delete pv "$PV"
kubectl -n smart-home get pvc data-volume-zigbee2mqtt-0   # Pending, no VOLUME
```

Then create the same volume for the new name, reserved for that claim (`claimRef`), so the scheduler binds it instead of `local-path` creating an empty one. Take `path` and `storage` from `.local/zigbee2mqtt-pv-old.yaml`:
```bash
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: PersistentVolume
metadata:
  name: <PV name from the old file>
  annotations:
    pv.kubernetes.io/provisioned-by: rancher.io/local-path
    local.path.provisioner/selected-node: pi4
spec:
  accessModes: [ReadWriteOnce]
  capacity:
    storage: 500Mi
  claimRef:
    namespace: smart-home
    name: data-volume-zigbee2mqtt-0
  local:
    path: /data/local-path-storage-provisioner/<folder from the old file>
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: [pi4]
  persistentVolumeReclaimPolicy: Delete
  storageClassName: local-path
  volumeMode: Filesystem
YAML
```
The annotations make `local-path` treat it as one of its own volumes, so it deletes the folder if the claim is ever deleted, as before. Then go on with step 8; in step 9, `kubectl -n smart-home get pvc` shows the claim `Bound` to this volume.

**Rolling back to the old card** after this: its hostname is still `raspberrypi4b`, so do the same with `raspberrypi4b` in place of `pi4`, then `kubectl label node raspberrypi4b hw=zigbee-bridge`.

## pi5 (control plane)

pi5 was set up by hand before this existed. Ansible now manages its packages and k3s config, but:
- **It doesn't install k3s on pi5 while k3s is there.** It only would on a freshly installed pi5, and that creates a **new, empty cluster**: the Pi 4 would have to rejoin with the new token, and Argo CD, the secrets and the static PersistentVolumes would have to be set up again ([README → Bootstrapping](../README.md#bootstrapping-a-new-cluster)), or the k3s database restored from a backup ([docs/k3s-upgrade.md](k3s-upgrade.md), step 8 of *Before merging*). A tested reinstall procedure for pi5 is still to do, together with mounting the SSD at `/data`.
- Its settings ([group_vars/k3s_servers.yml](../infra/ansible/group_vars/k3s_servers.yml) for k3s, [host_vars/pi5.yml](../infra/ansible/host_vars/pi5.yml) for the NVMe partitions, [ssd_storage_node](../infra/ansible/roles/ssd_storage_node/defaults/main.yml) for the `storage=ssd` label) were taken from the node in December 2026: SSH user `pi`, `config.yaml` with only `disable: [local-storage]`, and the three NVMe partitions in `/etc/fstab` (`/var/log`, `/var/lib/rancher`, `/data`; the `/var/log` one becomes swap, see [SD card wear (pi5)](#sd-card-wear-pi5)). The first run adds `node-label: [storage=ssd]` to `config.yaml`, which restarts k3s once (the label is already on the node, so nothing else changes).
- Not managed by Ansible (yet): Raspberry Pi OS Bookworm itself (the Pi 4 gets Trixie on reinstall), the Pi 4's 512 MB swap file on the SD card (`dphys-swapfile`), and a **PostgreSQL server installed directly on pi5** (`postgresql.service`, outside the cluster). Check whether it's still used before a reinstall.
- Git (its roles and `group_vars`) must hold **every** setting of pi5's `config.yaml`, or a run removes it. Before changing k3s settings by hand there, or after a while, compare again with the read-only [collect-node-info.sh](../infra/scripts/collect-node-info.sh):
  ```bash
  ssh pi5 'sudo sh -s' < infra/scripts/collect-node-info.sh > .local/pi5-info.txt
  ```
  and run `ansible-playbook site.yml --limit pi5 --check --diff` to see the difference before applying.

## SD card wear (pi5)

pi5's `/var/lib/rancher` (container images, k3s database) and `/data` are on the NVMe. Two things wrote heavily to its SD card (December 2026 measurements): the swap file (about 455 MB/day; pi5 uses 16 KiB memory pages) and Trivy's server, whose `/tmp` was an `emptyDir` under `/var/lib/kubelet` (hour-long bursts of about 2 GB). Trivy's temp folder is a PVC on the NVMe now (see [security-scanning.md](security-scanning.md)), which brought the SD card down to about 1 GB/day.

Logs and swap swap places: pi5 gets the same RAM logging as the Pi 4 (`ram_logging_node`), which frees the 10G NVMe partition that held `/var/log`, and that partition becomes swap. Swap thus has its own partition, independent of k3s and app data. pi5's logs use about 40 MB, well within the 128 MB RAM disk. The cost: k3s server logs (journal) from before a crash or reboot are gone, as on the Pi 4. The [ssd_swapper](../infra/ansible/roles/ssd_swapper/defaults/main.yml) role puts it in `/etc/fstab` by UUID (`ssd_swapper_partition` in [host_vars/pi5.yml](../infra/ansible/host_vars/pi5.yml)) and swaps on it, then swaps off the old file, disables `dphys-swapfile` and deletes `/var/swap` from the SD card. Formatting erases a partition, so that one step is done by hand. On the running pi5:

1. `ansible-playbook site.yml --limit pi5 --skip-tags ssd_swapper --check --diff`, then without `--check`. `ram_logging_node` replaces the `/var/log` line in `/etc/fstab` with a tmpfs and reboots pi5 once (every pod on pi5 and the Kubernetes API are down for a few minutes). The old log partition is no longer mounted after the reboot. `--skip-tags ssd_swapper` is needed only this once: `ssd_swapper` stops the play while its partition is mounted or not formatted as swap.
2. Format the old log partition as swap, keeping its UUID so `host_vars` stays the same (this erases the old logs on it):
   ```bash
   findmnt /var/log                                   # must say tmpfs
   lsblk -f /dev/nvme0n1p1                            # ext4, UUID 1186a1ae-..., not mounted
   sudo mkswap -L swap -U 1186a1ae-76f2-4c07-8951-f24567c2b1fe /dev/nvme0n1p1
   ```
3. `ansible-playbook site.yml --limit pi5` again: it turns on the swap partition and removes the swap file.

If the partition is mounted or not formatted as swap, `ssd_swapper` stops the play with a message saying which.

`/var/lib/kubelet` itself stays on the SD card: apart from `emptyDir` volumes it holds only small files (Secrets, ConfigMaps, service account tokens). When an app writes a lot to an `emptyDir`, change that app (a PVC, or `medium: Memory` for small data, as for Immich's Valkey) rather than moving the whole folder, which would stop k3s and every pod on pi5. To find such writers, watch pi5's SD card writes in Prometheus (`rate(node_disk_written_bytes_total{device="mmcblk0"}[5m])`) and look in `/var/lib/kubelet/pods/*/volumes/kubernetes.io~empty-dir/` during a burst.

## Changing the setup later

Change the files under `infra/` in a PR like any other change, merge it, then run `ansible-playbook site.yml` from `infra/ansible/`. `ansible-playbook site.yml --check --diff` shows what would change first. Before opening the PR, run `ansible-playbook site.yml --syntax-check`.
