# Deployment

This repository builds a generic Steam Link overlay. Use scripts/create-key.sh or scripts/provision-key.sh with target-specific values supplied interactively; generated keys, Wi-Fi credentials and broker configuration are deployment data and must remain outside Git. The existing local device-status reliability commit and VirtualHere optional-config fix are preserved.

The private steamlink-usbip-bridge repository owns deployed Proxmox USB/IP services. Private steamlink-usb-proxy branches preserve historical household scratch source; do not overwrite newer public source with those snapshots. No service or device was deployed by this synchronization.

This reconciliation does not deploy, restart, or delete anything. Secrets and runtime data stay on the deployment machines.
