#!/bin/sh
# Sourced by dracut's die() (rd.shell=0) right before it halts the machine,
# e.g. "Failed to mount block device of live image". Never give up: report and
# reboot into onboarding instead (fdo-retry reboots; the halt is never reached).
reason=$(sed -n "s/^warn dracut: FATAL: '\(.*\)'$/\1/p" "$hookdir/emergency/01-die.sh" 2>/dev/null | tail -n 1)
/usr/bin/bash /usr/libexec/fdo/fdo-retry initrd "dracut: ${reason:-fatal error}"
