# Upgrading k3s

How to upgrade k3s on both nodes. Normally this is a Renovate PR that bumps `version:` in [manifests/system-upgrade-controller/plans.yaml](../manifests/system-upgrade-controller/plans.yaml); merging it makes [system-upgrade-controller](https://github.com/rancher/system-upgrade-controller) (SUC) upgrade pi5, then the Pi 4. The [manual procedure](#manual-upgrade-fallback) is the fallback.

Last done on 2026-11-28 (manually), from v1.33 to **v1.37.2+k3s1**, in about 20 minutes, without any app restarts.

## How it works

- **One minor version at a time.** Kubernetes doesn't support skipping minor versions, and SUC doesn't prevent it. Renovate opens one PR per minor version when the cluster lags behind (`separateMultipleMinor`): merge them in order, and each one only after the previous upgrade has finished on both nodes.
- **Two Plans, same version.** `k3s-server` upgrades pi5 (control plane). `k3s-agent` upgrades the Pi 4, and its `prepare` step waits until `k3s-server` has finished and pi5 runs the new version. Renovate keeps both versions in one PR.
- **No `channel:`.** The version is pinned, so k3s only changes through a reviewed PR.
- **The k3s database is backed up by hand before merging** (see [Before merging](#before-merging-a-k3s-renovate-pr)). The Plans don't do it: SUC mounts the whole host filesystem into every container of an upgrade Job, so automating it would mean trusting an extra image with the host. That's left for later.
- **Cordon, but don't drain.** The apps are pinned (SSD data on pi5, Zigbee adapter on the Pi 4) and have nowhere else to go. They don't need to move anyway: when k3s restarts, running containers keep going. Each node is cordoned during its upgrade and uncordoned afterwards.
- **What the upgrade does:** the upgrade Job (privileged, host root mounted) replaces `/usr/local/bin/k3s` with the binary from `rancher/k3s-upgrade:<version>` and restarts k3s. `/etc/rancher/k3s/config.yaml` (pi5: `disable: [local-storage]`; Pi 4: `node-label`, written by [Ansible](node-provisioning.md)) and the Pi 4's join settings are not touched.
- **A version equal to the running one is a no-op**: the Job finds the same binary and exits, and the node is uncordoned again.
- **No downgrades.** `k3s-upgrade` refuses to install an older version. The Plan fails and the node stays cordoned (see [If an upgrade fails](#if-an-upgrade-fails)).

## One-time setup

On pi5, create a backup folder on the SSD (root only: the backups contain all cluster Secrets) and install the SQLite command-line tool:

```bash
sudo install -d -m 700 -o root -g root /data/backups/k3s
sudo apt install sqlite3
```

## Before merging a k3s Renovate PR

k3s PRs are never automerged, not even patch versions, because of these steps.

1. **Read the k3s release notes** for the target version (<https://docs.k3s.io/release-notes/>), especially for a new minor: the Kubernetes changes, and the versions of the bundled Traefik, CoreDNS and metrics-server.
2. **cgroup v2 on both nodes.** Since Kubernetes 1.35 the kubelet refuses to start on cgroup v1. Checked on 2026-11-28; recheck only after reinstalling a node.
   ```bash
   stat -fc %T /sys/fs/cgroup/   # must print cgroup2fs
   ```
3. **Deprecated APIs.**
   ```bash
   kubectl get --raw /metrics | grep apiserver_requested_deprecated_apis
   ```
   Lines with an empty `removed_release` are only deprecated and are fine. Anything with a `removed_release` at or below the target version must be fixed first.
   On 2026-11-28 only core `v1 endpoints` and `hub.traefik.io/v1alpha1 apiaccesses` showed up, both without a removal date.
4. **Traefik customisations.**
   ```bash
   kubectl get helmchartconfig -A
   ```
   If this lists anything, check it against the release notes of the Traefik version the target k3s ships (see the k3s release notes table). There were none on 2026-11-28.
5. **Argo CD supports the target Kubernetes version** (its "Tested versions" table, see [argocd-upgrade.md](argocd-upgrade.md)). Upgrade Argo CD first if not.
6. **App backups.** At least the Immich Postgres, Home Assistant and Nextcloud databases.
7. **Free disk on the Pi 4**, with `df -h /`. Every upgrade pulls new system images onto its SD card.
8. **Back up the k3s database on pi5.** k3s can't be downgraded, so this backup is the way back (see [If an upgrade fails](#if-an-upgrade-fails)). The online `.backup` gives a consistent copy while k3s keeps running; a plain `cp` of a running SQLite database may not. The server token is needed to read a restored database, so it's copied along.
   ```bash
   ts=$(date -u +%Y%m%dT%H%M%SZ); v=$(k3s --version | awk 'NR==1{print $3}')
   sudo sqlite3 /var/lib/rancher/k3s/server/db/state.db ".backup '/data/backups/k3s/state-$ts-before-upgrade-from-$v.db'"
   sudo sqlite3 "/data/backups/k3s/state-$ts-before-upgrade-from-$v.db" 'PRAGMA integrity_check;'   # must print ok
   sudo cp /var/lib/rancher/k3s/server/token "/data/backups/k3s/token-$ts"
   ```
9. **Nothing is broken now**: both nodes Ready and uncordoned, all apps Synced/Healthy, so you can tell afterwards what the upgrade changed.
   ```bash
   kubectl get nodes -o wide
   kubectl get applications -n argocd
   ```

## Upgrade

Merge the PR. Within about three minutes Argo CD syncs the new version into the Plans, and SUC starts:

1. A Job on **pi5**: cordon, upgrade. The API is down for 30–60 seconds while k3s restarts, then pi5 is uncordoned.
2. A Job on **the Pi 4**: waits for pi5 (`prepare`), cordon, upgrade, uncordon.

Watch it:

```bash
kubectl -n system-upgrade get plans -o wide
kubectl -n system-upgrade get jobs,pods
kubectl get nodes -o wide -w
```

Finished Jobs are deleted after 15 minutes.

## Check

When both Jobs have completed, usually within ten minutes:

```bash
kubectl get nodes -o wide                            # both on the new version, Ready, not SchedulingDisabled
kubectl get pods -A | grep -vE 'Running|Completed'   # nothing stuck
kubectl get applications -n argocd                   # Synced / Healthy
```

Then open Home Assistant, Zigbee2MQTT, Immich and Nextcloud.

## What's normal during an upgrade

All of these showed up on 2026-11-28 and cleared up by themselves:

- **The API is down for 30–60 seconds** while pi5 restarts.
- **k3s replaces its bundled parts** (CoreDNS, metrics-server, Traefik, the `svclb-traefik` pods) in some steps. New pods show up with new hash names and ages of a few seconds.
- **`helm-install-traefik` fails once or twice before completing.** It runs before the API is ready.
- **Short health-check failures for pods that talk to the API**, like `local-path-provisioner` and `kube-state-metrics` (`Readiness`/`Liveness probe failed ... 503`), while pi5 restarts.
- **metrics-server failing readiness** (`statuscode: 500`) for a minute after each kubelet restart.
- **`InvalidDiskCapacity: invalid capacity 0 on image filesystem`**, logged once when the Pi 4's kubelet starts.

A pod that keeps restarting, a node that stays `NotReady`, or an upgrade Job that keeps failing is **not** normal. Stop there and look at the Job's pod logs, and at `journalctl -u k3s` (pi5) or `journalctl -u k3s-agent` (Pi 4).

## If an upgrade fails

A failing Job is retried (up to 15 minutes per Job, then a new Job); the node stays cordoned meanwhile.

- **Back out before pi5 was upgraded:** revert the Renovate PR (a `revert:` PR). The Plans then target the running version again, and the Jobs succeed as a no-op.
- **pi5 was upgraded but is broken:** k3s can't be downgraded in place, and the reverted Plan will fail on pi5 (downgrade refused) until pi5 runs the old version again. On pi5:
  1. Revert the Renovate PR first, so SUC doesn't upgrade pi5 again after the restore.
  2. `sudo systemctl stop k3s`
  3. Restore the backup taken before this upgrade (see [Before merging](#before-merging-a-k3s-renovate-pr), step 8):
     ```bash
     sudo cp /data/backups/k3s/state-<timestamp>-before-upgrade-from-<version>.db /var/lib/rancher/k3s/server/db/state.db
     sudo rm -f /var/lib/rancher/k3s/server/db/state.db-wal /var/lib/rancher/k3s/server/db/state.db-shm
     ```
     The token on pi5 is unchanged by an upgrade. Only when restoring onto a reinstalled system disk, also copy `token-<timestamp>` back to `/var/lib/rancher/k3s/server/token`.
  4. Reinstall the previous version (exact version, e.g. `v1.37.2+k3s1`):
     ```bash
     curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=<previous> sh -
     ```
  5. If the Pi 4 was already upgraded too, reinstall the previous version there with the agent command from the [manual upgrade](#manual-upgrade-fallback), using `INSTALL_K3S_VERSION=<previous>` instead of `INSTALL_K3S_CHANNEL`.
  6. The Plans now find the old version and succeed; nodes are uncordoned. If one stays cordoned: `kubectl uncordon <node>`.

## Manual upgrade (fallback)

For when SUC itself is broken. After a manual upgrade, set `version:` in both Plans to the version now running (a PR; the Plan run is then a no-op). Otherwise the next Renovate PR may target a version older than the running one, which fails and leaves the nodes cordoned.

Run once beforehand: on the Pi 4, `sudo cat /etc/systemd/system/k3s-agent.service.env` must show `K3S_URL` and `K3S_TOKEN`. The agent command below reads them from there. **Never run the install script on the Pi 4 without `K3S_URL`, or it sets the Pi 4 up as a second server.**

Each step is one minor version. Replace `v1.XX` with the minor version of this step.

**1. Back up the k3s database on pi5**, as in [Before merging](#before-merging-a-k3s-renovate-pr), step 8. Without `sqlite3`, stop k3s instead (`sudo systemctl stop k3s`; containers keep running), copy `/var/lib/rancher/k3s/server/db` and `/var/lib/rancher/k3s/server/token` with `tar`, and start it again.

**2. Upgrade pi5.** Its only setting, `disable: [local-storage]`, lives in `/etc/rancher/k3s/config.yaml`, which the install script doesn't touch.
```bash
curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL=v1.XX sh -
```

**3. Check** with the commands in [Check](#check).

**4. Upgrade the Pi 4.** This reuses its existing join settings:
```bash
sudo sh -c '. /etc/systemd/system/k3s-agent.service.env && curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL=v1.XX K3S_URL="$K3S_URL" K3S_TOKEN="$K3S_TOKEN" sh -'
```

**5. Check again.** Both nodes should show the same version.

## Version notes

- **1.34.13:** brought the big Traefik jump, 3.3.6 → 3.7.15, earlier than expected. Traefik logs new warnings recommending optional settings (`SafeNaming`, `aliasHeadersStrategy`, encoded characters). The old behaviour is kept, so nothing had to change.
- **1.35:** the kubelet requires cgroup v2.
- **1.37.2:** installs the Kubernetes Gateway API resource types (optional, unused here) and restarts Traefik with updated settings. The old Traefik pod serves traffic until the new one is ready.

## Afterwards

- Delete old backups in `/data/backups/k3s/`; keeping the last few is enough. Old system images are cleaned up by the kubelet's image garbage collection.
- Update the "Last done" line at the top of this file, and add version notes if something needed special handling.
