# p2p-host-sync

Chart 0.1.5. Privileged per-seed DaemonSet that keeps host bootstrap inputs
current without waiting for a node reboot. It mounts `/etc/dragonfly`,
`/etc/nydus`, and `/usr/local/bin` from the host and runs with `hostPID`.

It writes from its ConfigMap to the host:

- `/etc/dragonfly/{dynconfig.yaml,scheduler-ips,certs/*}` (existing);
- `/etc/nydus/versions.env` and `/etc/nydus/updater.env` with the operator
  versions, repositories, and fallback checksums.

Host-sync does not ship or overwrite `nydus-updater`, `nydus-fs-select`, or
any nydus binary. The v3 updater is installed by `p2p-install.sh`; host-sync
only triggers the existing `/usr/local/bin/nydus-updater` once per revision.

The DaemonSet runs with `hostPID: true` and triggers
`nydus-updater.service` through
`nsenter -t 1 -m -u -i -n -p -- systemctl start nydus-updater.service`.
The updater tries the static store first: versioned client binaries,
versioned/compat nydus and snapshotter tarballs; it falls back to GitHub when
`STATIC_URL` is empty or an artifact is absent. It verifies release checksums
before installing and restarts the snapshotter only when a binary changed.
Host-sync never restarts the snapshotter or dfdaemon itself.

Values are required from the operator; this chart intentionally carries no
versions, repositories, or checksums of its own. `staticURL` may be empty only
when the static store is disabled, in which case the updater uses GitHub.

```yaml
staticURL: https://static.example.com
versions: {client: <operator>, nydus: <operator>, snapshotter: <operator>}
repos:
  client: <operator>
  nydus: <operator>
  snapshotter: <operator>
checksums:  # fallback pins; release sidecars are preferred
  client: {amd64: "...", arm64: "..."}
  nydus: {amd64: "..."}
  snapshotter: {amd64: "..."}
  snapshotterBinary: {amd64: "..."}
```

Live convergence: versions.env/updater.env and the client/nydus/snapshotter
binaries updated by the installer-provided updater. A new node still needs the
initial bootstrap block (normal cloud-init/reboot).
