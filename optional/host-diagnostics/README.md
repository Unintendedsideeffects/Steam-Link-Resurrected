# External diagnostics

Records the health of one Steam Link from another Linux machine, so there is
evidence even when the Steam Link is down. Needs `nc`, `ssh` and `od`.

- Healthy: one check a minute, one full snapshot every 30 minutes.
- Unhealthy: a check every 10 seconds, and a snapshot at each state change.
- The BLE check sends a real request through the Bluetooth plugin. An open port
  is not enough: a jammed proxy still accepts connections.

Install `steamlink-diagnostics.sh` as `/usr/local/sbin/steamlink-diagnostics`
and the unit in `/etc/systemd/system/`, then create
`/etc/default/steamlink-diagnostics`:

```sh
TARGET=steamlink.example
KEY=/root/.ssh/steamlink
```

`LOG_DIR`, `KNOWN_HOSTS`, `SAMPLE_INTERVAL`, `FAULT_INTERVAL`,
`SNAPSHOT_INTERVAL` and `ROTATE_BYTES` are optional. The host key must already
be in `KNOWN_HOSTS`. Snapshots contain network details; do not publish them.
