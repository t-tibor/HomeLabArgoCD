# Immich Postgres: major version upgrades

Immich runs its own Postgres ([manifests/immich/db.yml](../manifests/immich/db.yml)), from Immich's image `ghcr.io/immich-app/postgres:<major>-vectorchord<version>`, which adds the vector extensions Immich needs. Its data is on the static PV `immich-pgdata-pv` on pi5's SSD, mounted at `/var/lib/postgresql/data`.

Renovate never proposes a new tag of this image (README → *Dependency updates*): a new Postgres major needs the steps below.

## How the upgrade works

Immich publishes an `-upgrade` variant of the image (e.g. `19-vectorchord1.5.0-upgrade`) that also contains the older Postgres servers (14 to 18). Its script upgrades an older cluster on the volume with `pg_upgrade` ([source](https://github.com/immich-app/base-images/tree/main/postgres)). Here that script runs in an init container (`major-upgrade`) of the StatefulSet, and the main container runs the regular image of the new major. So one merge does the upgrade, with no second tag change afterwards.

The init container is only in `db.yml` during an upgrade. The 14 → 19 upgrade (December 2026, PR #80) added it and a later PR removed it. For the next major, add it again next to the `postgres` container, with the `-upgrade` tag of the new image pinned by digest, the same env, volume mount and resources as the `postgres` container, and `PGDATA` set to the new major's folder in both:

```yaml
      initContainers:
        - name: major-upgrade
          image: ghcr.io/immich-app/postgres:<major>-vectorchord<version>-upgrade@sha256:<digest>
          command: ["/usr/local/bin/major-upgrade.sh"]
          env: # same as the postgres container, with PGDATA=/var/lib/postgresql/data/<major>
          volumeMounts: # same as the postgres container
          resources: # same as the postgres container
```

What the init container does on a cluster of an older major:

1. Starts the old cluster on a local socket only and drops the `vchord` extension (with its vector indexes) from every database, because `pg_upgrade` can't carry it across majors.
2. Creates the new cluster in `PGDATA` (`/var/lib/postgresql/data/19`) and copies the data into it with `pg_upgrade --copy`, along with the old `postgresql.conf` and `pg_hba.conf`.
3. Moves the old cluster's files into `/var/lib/postgresql/data/<old major>.bak` (e.g. `14.bak`).

When the volume already holds a cluster of the new major, it only checks and exits, so it is safe on every restart. An interrupted upgrade is retried on the next start. When Immich then connects, it creates the `vchord` extension again and rebuilds its vector indexes.

Postgres 18 and later keep the cluster in a folder named after the major. With the volume still mounted at `/var/lib/postgresql/data`, that is `data/19`, which is why `PGDATA` is set in both containers.

## Before merging

1. **Back up the database** (the `.bak` folder is a second copy, but without the vector extension):

   ```bash
   mkdir -p .local/backups
   kubectl exec -n immich immich-postgres-0 -- pg_dumpall -U immich --clean --if-exists \
     | gzip > .local/backups/immich-pg$(date +%F).sql.gz
   ```

2. **Check free space.** The upgrade copies the data, so the SSD needs free space for a second copy of the cluster:

   ```bash
   kubectl exec -n immich immich-postgres-0 -- du -sh /var/lib/postgresql/data
   kubectl exec -n immich immich-postgres-0 -- df -h /var/lib/postgresql/data
   ```

## After merging

Argo CD restarts the Postgres pod. The Immich server can't reach the database while the init container runs and shows connection errors until Postgres is up again.

```bash
kubectl logs -n immich immich-postgres-0 -c major-upgrade -f   # ends with "Major upgrade 14 -> 19 complete"
kubectl exec -n immich immich-postgres-0 -- psql -U immich -c 'SELECT version();'
kubectl exec -n immich immich-postgres-0 -- psql -U immich -c '\dx'   # vchord listed once Immich has started
kubectl logs -n immich deploy/immich-server | grep -i -E 'vector|index|error'
```

Then check in the Immich web app that the timeline, search and people pages work.

## Cleanup

Once everything looks good (a few days):

1. Remove the `major-upgrade` init container in a PR. It is a no-op by then, but its image is large and only needed for the next major.
2. Delete the old cluster (here `14.bak`): `kubectl exec -n immich immich-postgres-0 -- rm -rf /var/lib/postgresql/data/14.bak`.

## Rollback

Before the `.bak` folder is deleted:

1. Pause auto-sync of the `immich` app in Argo CD, then stop the database: `kubectl scale statefulset -n immich immich-postgres --replicas=0`.
2. On pi5, in the PV's folder (`kubectl get pv immich-pgdata-pv -o jsonpath='{.spec.hostPath.path}'`): delete `19/` and move the contents of `14.bak/` back into the folder itself.
3. Revert the PR, so the StatefulSet runs the old image again without the init container, and resume auto-sync. Immich creates the `vchord` extension again and rebuilds its indexes.

If that fails, restore the `pg_dumpall` backup into an empty cluster of the old image.
