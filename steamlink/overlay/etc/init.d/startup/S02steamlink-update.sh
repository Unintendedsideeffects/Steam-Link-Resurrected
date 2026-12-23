#!/bin/sh
#
# Run updater boot recovery synchronously before later startup hooks (S03..S99)
# launch, then start the update daemon in the background.
# Ordered at S02 so stock S01config has already finished copying any USB stick
# overlay, while all service hooks S03..S99 still wait for any rollback restore.

UPDATER=/mnt/config/update/steamlink-update
# While a release is unproven, the updater that installed it stays in charge.
OLD=/mnt/config/update/journal/updater
KEEPER=$UPDATER
[ ! -x "$OLD" ] || KEEPER=$OLD
[ -x "$KEEPER" ] || exit 0

"$KEEPER" boot >/dev/null 2>&1 || true
(
    [ "$KEEPER" != "$OLD" ] || [ ! -x "$OLD" ] || "$OLD" _health_gate
    exec "$UPDATER" daemon
) </dev/null >/dev/null 2>&1 &
exit 0
