#!/bin/bash

EXPECTED_UUID="3a8e1fee-ebd2-4262-b3a0-64241609aa81"

ACTUAL_UUID=$(findmnt -n -o UUID \
    --mountpoint /mnt/timemachine)

if [ "$ACTUAL_UUID" != "$EXPECTED_UUID" ]; then
    logger -t samba-timemachine "ERROR: SSD mount check failed"
    exit 1
fi

exit 0
