#!/bin/sh

NAME=pyssdp_server
INSTALL_DIR=/usr/lib/pyssdp_server

fail()
{
    echo "Error: $*" >&2
    exit 1
}

# systemd is the init system of the system (not just an installed package)
is_systemd()
{
    [ -d /run/systemd/system ] || [ "$(cat /proc/1/comm 2>/dev/null)" = "systemd" ]
}

[ "$(id -u)" -eq 0 ] || fail "root rights are required to remove the server from the system (run the script with sudo)"

# Nothing can be removed from a filesystem that is mounted read-only
if { [ -e "/etc/systemd/system/$NAME.service" ] || [ -e "/etc/init.d/$NAME" ]; } && [ ! -w /etc ]
then
    fail "/etc is not writable: the filesystem seems to be mounted read-only. Remount it read-write (mount -o remount,rw /) and run the script again"
fi

installed=0

if [ -e "/etc/systemd/system/$NAME.service" ]
then
    echo "Stopping and disabling PySSDP Server service..."
    # disable service
    if is_systemd
    then
        systemctl stop "$NAME"
        systemctl disable "$NAME"
    fi
    rm -f "/etc/systemd/system/$NAME.service"
    installed=1
fi

if [ -e "/etc/init.d/$NAME" ]
then
    echo "Stopping and disabling PySSDP Server service..."
    # disable service
    "/etc/init.d/$NAME" stop
    update-rc.d "$NAME" remove
    rm -f "/etc/init.d/$NAME"
    installed=1
fi

if [ "$installed" = 1 ] || [ -d "$INSTALL_DIR" ]
then
    echo "Removing its files..."
    # remove service source files from the system
    rm -rf "$INSTALL_DIR"
    echo "PySSDP Server is now uninstalled from the system."

    # the log and the local settings are not a part of the service (LOG_FILE can be set in the local settings)
    [ -r "/etc/default/$NAME" ] && . "/etc/default/$NAME"
    for file in "${LOG_FILE:-/var/log/$NAME.log}" "/run/$NAME.log" "/etc/default/$NAME"
    do
        if [ -e "$file" ]
        then
            echo "Left in place, remove it manually if it is not needed: $file"
        fi
    done
else
    echo "PySSDP Server is not installed."
fi
