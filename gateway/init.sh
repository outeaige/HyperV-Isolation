#!/bin/sh
export PATH=/sbin:/bin:/usr/sbin:/usr/bin
umask 077
mount -t proc proc /proc || exit 1
mount -t sysfs sysfs /sys || exit 1
mount -t devtmpfs devtmpfs /dev || exit 1
mkdir -p /dev/net /dev/pts /run/lock
mount -t devpts devpts /dev/pts
exec </dev/null >/dev/console 2>&1
# PID 1 reaps child processes. There is no network login or rescue shell.
exec /sbin/init
