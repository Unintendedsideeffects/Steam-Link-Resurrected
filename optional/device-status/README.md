# Optional native MQTT device status

Build with `scripts/build-optional-device-status.sh`, then export with
`scripts/export-device-status-addon.sh OUTPUT_DIR`. Provision using
`STEAMLINK_ADDON_DIR=OUTPUT_DIR STEAMLINK_MQTT_CONFIG=/path/to/device.conf`
and the normal provisioning settings. The daemon starts only with a real
`/mnt/config/usb-proxy/usb-proxy.conf`; do not commit device credentials.

The reporter maintains one MQTT session with a retained offline Last Will and
30-second keepalive. USB/input changes trigger status reports, and a monotonic
20-second heartbeat keeps availability fresh without polling device events.
State is not retained. Discovery and availability are retained. Clear legacy
retained `steamlink/<hostname>/status` once when upgrading existing devices.
Graceful shutdown publishes offline before disconnecting.

Existing status unique IDs are preserved; status expires to unavailable after
60 seconds without updates. The diagnostic connectivity binary sensor uses
HA's connectivity device class and online/offline payloads, with 60-second
expiry. The BLE scanning switch is a configuration control, not connectivity.

Run `python3 scripts/test-device-status-mqtt.py` as root (the reporter binds
a netlink uevent socket). It uses a local fake broker and native compiler to
verify persistent connection, Last Will, heartbeat, expiry, retention, and
clean shutdown. No real MQTT credentials are needed.
