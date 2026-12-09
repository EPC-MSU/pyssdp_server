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

# Python 3.6 or newer with the venv module, the virtual environment is created with it.
# The system python3 is taken unless it is older than 3.6, then the versioned interpreters are checked.
# The interpreter can also be set explicitly: sudo PYTHON=/opt/python36/bin/python3 ./install.sh
find_python()
{
    PYTHON=${PYTHON:-}
    for candidate in "$PYTHON" python3 python3.6 python3.7 python3.8 python3.9 python3.10 python3.11 \
                     python3.12 python3.13 /opt/python*/bin/python3
    do
        if [ -n "$candidate" ] && "$candidate" -c 'import sys, venv; sys.exit(sys.version_info < (3, 6))' 2>/dev/null
        then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

echo "Starting the installation of PySSDP Server..."

[ "$(id -u)" -eq 0 ] || fail "root rights are required to install the server into the system (run the script with sudo)"

# Nothing can be installed on a filesystem that is mounted read-only
if [ ! -w /usr/lib ] || [ ! -w /etc ]
then
    fail "/usr/lib or /etc is not writable: the filesystem seems to be mounted read-only. Remount it read-write (mount -o remount,rw /) and run the script again"
fi

# folder with the server source files: the parent of the folder with this script
SRC_DIR=$(cd "$(dirname "$0")/.." && pwd -P)
[ -f "$SRC_DIR/main.py" ] || fail "server files are not found in $SRC_DIR"

# if this service is already installed - stop it, it will be installed anew
if [ -e "/etc/systemd/system/$NAME.service" ] || [ -e "/etc/init.d/$NAME" ]
then
    echo "PySSDP Server is already installed so it will now be reinstalled."
    if is_systemd
    then
        systemctl stop "$NAME"
        systemctl disable "$NAME"
    else
        [ -e "/etc/init.d/$NAME" ] && "/etc/init.d/$NAME" stop
        [ -e "/etc/init.d/$NAME" ] && update-rc.d "$NAME" remove
    fi
fi

# The installed copy must be an exact copy of the source folder, so the old one is removed completely.
# There is nothing to copy if the script is run from the installed copy itself.
if [ "$SRC_DIR" != "$INSTALL_DIR" ]
then
    rm -rf "$INSTALL_DIR"
    mkdir -p "$INSTALL_DIR"
    echo "Copying the server files to the $INSTALL_DIR directory..."
    cp -a "$SRC_DIR"/. "$INSTALL_DIR"/ || fail "the server files could not be copied to $INSTALL_DIR"
fi

PYTHON=$(find_python) || fail "Python 3.6 or newer with the venv module is not found. Set the PYTHON variable to the needed interpreter, for example: sudo PYTHON=/opt/python36/bin/python3 ./install.sh"

echo "Creating a virtual environment with $PYTHON ($("$PYTHON" --version 2>&1))..."
# remove venv if exist and create it anew with requirements
rm -rf "$INSTALL_DIR/venv"
"$PYTHON" -m venv "$INSTALL_DIR/venv" || fail "the virtual environment could not be created"
"$INSTALL_DIR/venv/bin/python3" -m pip install --upgrade pip || echo "Warning: pip could not be upgraded, the bundled version will be used."
"$INSTALL_DIR/venv/bin/python3" -m pip install -r "$INSTALL_DIR/requirements.txt" || fail "the Python modules required by the server could not be installed"

if is_systemd
then
    echo "Creating and starting a systemd service..."
    # copy
    cp "$SRC_DIR/pyssdp_server.service" /etc/systemd/system

    # enable service
    systemctl enable "$NAME"
    systemctl start "$NAME"
else
    echo "Creating and starting a sysvinit service..."
    # copy the init script
    cp "$SRC_DIR/pyssdp_server.init" "/etc/init.d/$NAME" || fail "the init script could not be installed"
    chmod 755 "/etc/init.d/$NAME"

    # enable service
    update-rc.d "$NAME" defaults || fail "the service could not be enabled"
    "/etc/init.d/$NAME" start || fail "the service could not be started"
    echo "PySSDP Server is installed and started: 'service $NAME status' shows its state, the log is in /var/log/$NAME.log."
    echo "The settings of the service (the log file, additional options of the server) can be changed in /etc/default/$NAME."
fi
