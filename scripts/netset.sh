#!/bin/bash

usage="Usage:
    $(basename "$0") [-h | --help] [--interface <interface>
	                            --dhcp <0|1> --ipv4 <address>
                                    --netmask <address> --gateway <address>]

     -h, --help                 show this help
     --interface <interface>    name of the interface to change network
                                settings of
     --dhcp <0|1>               setting DHCP usage flag: 0 - use static IP,
                            	1 - use dynamic IP from DHCP server
     --ipv4 <address>           IPv4 address for the interface (will be
		                used if static configuration method is
                                chosen with --dhcp 0)
     --netmask <address>        Network mask address for the interface
                                (will be used if static configuration
                                method is chosen with --dhcp 0)
     --gateway <address>        Default gateway address for the interface
                                (will be used if static configuration
                                method is chosen with --dhcp 0)

Examples:
   $0 --interface eth0 --dhcp 1
   $0 --interface eth0 --dhcp 0 --ipv4 192.168.1.2 --netmask 255.255.255.0 --gateway 192.168.1.1
"

# Detect network configuration method (netplan or ifupdown)
function DetectConfigMethod ()
{
  # Check if netplan is available
  if command -v netplan &> /dev/null && [ -d /etc/netplan ]; then
    CONFIG_METHOD="netplan"
    echo "Detected network configuration method: netplan"
  # Check if ifupdown (/etc/network/interfaces) is available
  elif [ -f /etc/network/interfaces ] || command -v ifup &> /dev/null; then
    CONFIG_METHOD="ifupdown"
    echo "Detected network configuration method: ifupdown (/etc/network/interfaces)"
  else
    echo "Error: No supported network configuration method found."
    echo "Neither netplan nor ifupdown (/etc/network/interfaces) is available."
    exit 1
  fi
}

# parse arguments
for (( i=1; i<=$#; i++));
do
    if [ "${!i}" = "--interface" ]
    then
        j=$((i+1))
        # Guard: reject if next token is another flag or missing
        if [ -z "${!j}" ] || [[ "${!j}" == --* ]]; then
          echo "Error: --interface requires a value."
          exit 1
        fi
        interface="${!j}"
    elif [ "${!i}" = "--ipv4" ]
    then
        j=$((i+1))
        if [ -z "${!j}" ] || [[ "${!j}" == --* ]]; then
          echo "Error: --ipv4 requires a value."
          exit 1
        fi
        ipv4="${!j}"
    elif [ "${!i}" = "--netmask" ]
    then
        j=$((i+1))
        if [ -z "${!j}" ] || [[ "${!j}" == --* ]]; then
          echo "Error: --netmask requires a value."
          exit 1
        fi
        netmask="${!j}"
    elif [ "${!i}" = "--dhcp" ]
    then
        j=$((i+1))
        if [ -z "${!j}" ] || [[ "${!j}" == --* ]]; then
          echo "Error: --dhcp requires a value (0 or 1)."
          exit 1
        fi
        dhcp="${!j}"
    elif [ "${!i}" = "--gateway" ]
    then
        j=$((i+1))
        if [ -z "${!j}" ] || [[ "${!j}" == --* ]]; then
          echo "Error: --gateway requires a value."
          exit 1
        fi
        gateway="${!j}"
    elif [ "${!i}" = "--help" ]
    then
        echo "$usage"
        exit
    elif [ "${!i}" = "-h" ]
    then
        echo "$usage"
        exit
    fi
done

# Treat 0.0.0.0 as empty (no gateway)
if [[ "${gateway}" == "0.0.0.0" ]]; then
  gateway=""
fi

echo "interface=$interface ipv4=$ipv4 netmask=$netmask dhcp=$dhcp gateway=$gateway"

# Validate required arguments
if [ -z "${interface}" ]; then
  echo "Error: --interface is required."
  exit 1
fi
if [ -z "${dhcp}" ]; then
  echo "Error: --dhcp is required (0 or 1)."
  exit 1
fi
if [ "${dhcp}" != "0" ] && [ "${dhcp}" != "1" ]; then
  echo "Error: --dhcp must be 0 or 1, got '${dhcp}'."
  exit 1
fi
if [ "${dhcp}" = "0" ]; then
  if [ -z "${ipv4}" ]; then
    echo "Error: --ipv4 is required when --dhcp 0."
    exit 1
  fi
  if [ -z "${netmask}" ]; then
    echo "Error: --netmask is required when --dhcp 0."
    exit 1
  fi
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "Can't run network update script. Must be root."
  exit 1
fi

function ConvertNetmask ()
{
  PARAMS=${netmask}
  BARRAY=({0..1}{0..1}{0..1}{0..1}{0..1}{0..1}{0..1}{0..1})
  NETMASK=${PARAMS#* }
  NETMASK=${NETMASK//./ }
  BINARY_NETMASK=$(for octet in $NETMASK; do echo -n ${BARRAY[octet]}" "; done)
  BIN_MASK_SEP1=${BINARY_NETMASK//1/1 }
  # Word-splitting is intentional here: BIN_MASK_SEP1 is a space-separated
  # string of "1" and "0" tokens that we want to split into array elements.
  # mapfile is used to avoid SC2206; printf adds a trailing newline for readarray.
  mapfile -t BINARY_MASK_ARRAY <<< "${BIN_MASK_SEP1//0/0 }"
  BITS_COUNT=0
  for i in "${BINARY_MASK_ARRAY[@]}"
  do
    [ "$i" == "1" ] && BITS_COUNT=$((BITS_COUNT + 1))
  done
  BITMASK=${BITS_COUNT}
}

function SetStaticIP ()
{
  # Remove default route only for the target interface
  ip route del default dev "${interface}" 2>/dev/null || true

  # Remove IPv4 address
  ip addr flush dev "${interface}"

  # Setup IPv4 static address
  ip addr add "${ipv4}/${netmask}" dev "${interface}"

  # Set default route if gateway is provided
  if [[ -n "${gateway}" ]]; then
    ip route replace default dev "${interface}" via "${gateway}"
  fi
}

# Remove target interface section from all existing netplan yaml files.
# Uses tmpfile+rename (atomic) — the yaml file is never absent or truncated.
# perl -i is NOT used: it replaces symlinks with regular files.
function RemoveIfaceFromNetplan ()
{
  [ -d /etc/netplan ] || return
  local yaml new_content yaml_dir tmpfile
  for yaml in /etc/netplan/*.yaml; do
    [ -f "${yaml}" ] || continue
    # Append sentinel to prevent $() from stripping trailing newlines
    new_content=$(IFACE="${interface}" perl -0777 -pe '
      BEGIN { $iface = $ENV{IFACE} }
      # Remove the interface block: "    <iface>:\n" followed by indented lines (6+ spaces)
      s/^    \Q$iface\E:.*?\n(?=    \S|\z)//ms;
    ' "${yaml}"; printf 'X')
    new_content="${new_content%X}"
    # If no interface entries remain, write a minimal valid netplan stub
    if ! printf '%s' "${new_content}" | grep -q '^    [^ ]'; then
      new_content="network:
  version: 2
"
    fi
    yaml_dir=$(dirname "${yaml}")
    tmpfile="${yaml_dir}/.$(basename "${yaml}").tmp.$$"
    printf '%s' "${new_content}" > "${tmpfile}"
    sync "${tmpfile}" 2>/dev/null || sync
    mv "${tmpfile}" "${yaml}"
    sync
  done
}

function AddStaticConfigNetplan ()
{
  # Preserve existing gateway if --gateway is empty
  if [[ -z "${gateway}" ]] && [ -d /etc/netplan ]; then
    gateway=$(perl -e '
      my $iface = $ARGV[0];
      shift;
      my $found = 0;
      for my $f (@ARGV) {
        open my $fh, "<", $f or next;
        while (<$fh>) {
          if (/^    \Q$iface\E:/) { $found = 1 }
          elsif ($found && /^\s+gateway4:\s+(\S+)/) { print $1; exit }
          elsif ($found && /^    \S/) { $found = 0 }
        }
      }
    ' "${interface}" /etc/netplan/*.yaml 2>/dev/null)
  fi

  # Build complete yaml content in memory before touching any file.
  local yaml_content
  yaml_content="network:
  version: 2
  ethernets:
    ${interface}:
      dhcp4: no
      dhcp6: no
      addresses: [ ${ipv4}/${BITMASK} ]"
  if [[ -n "${gateway}" ]]; then
    yaml_content="${yaml_content}
      gateway4: ${gateway}"
  fi
  yaml_content="${yaml_content}
"

  # Remove the interface block from any existing yaml files first, then write
  # the new dedicated yaml — all file writes happen before netplan apply.
  RemoveIfaceFromNetplan

  local target="/etc/netplan/networkd-manager-${interface}.yaml"
  local target_dir tmpfile
  target_dir=$(dirname "${target}")
  tmpfile="${target_dir}/.$(basename "${target}").tmp.$$"
  # Write to tmpfile, fsync data, rename atomically, then sync directory.
  printf '%s' "${yaml_content}" > "${tmpfile}"
  sync "${tmpfile}" 2>/dev/null || sync
  mv "${tmpfile}" "${target}"
  sync

  netplan apply
}

function AddDynamicConfigNetplan ()
{
  # Build complete yaml content in memory before touching any file.
  local yaml_content
  yaml_content="network:
  version: 2
  ethernets:
    ${interface}:
      dhcp4: true
"

  RemoveIfaceFromNetplan

  local target="/etc/netplan/networkd-manager-${interface}.yaml"
  local target_dir tmpfile
  target_dir=$(dirname "${target}")
  tmpfile="${target_dir}/.$(basename "${target}").tmp.$$"
  printf '%s' "${yaml_content}" > "${tmpfile}"
  sync "${tmpfile}" 2>/dev/null || sync
  mv "${tmpfile}" "${target}"
  sync

  netplan apply
}

# Functions for ifupdown (/etc/network/interfaces)

# Replace only the target IPv4 stanza, preserving its hardware address.
# Write into the existing inode for systems that bind-mount this file.
function UpdateIfaceConfig ()
{
  local target="/etc/network/interfaces"
  local effective_gateway
  effective_gateway=$(perl -e '
    use strict;
    use warnings;
    use Fcntl qw(LOCK_EX);
    use IO::Handle;

    my ($path, $iface, $dhcp, $address, $netmask, $gateway) = @ARGV;
    open my $file, "+<", $path or die "Cannot open $path: $!\n";
    flock $file, LOCK_EX or die "Cannot lock $path: $!\n";

    my $original = "";
    while (1) {
      my $bytes = read $file, my $chunk, 8192;
      defined $bytes or die "Cannot read $path: $!\n";
      last unless $bytes;
      $original .= $chunk;
    }

    my (@output, $position, $in_target, $activated, $loopback, $hwaddress, $old_gateway);
    # Treat backslash-continued lines as one directive or option.
    for my $line (split /(?<=\n)(?<!\\\n)(?<!\\\r\n)/, $original) {
      my $logical = $line;
      $logical =~ s/\\\r?\n//g;
      if ($logical =~ /^\h*(iface|auto|allow-[\w-]+|mapping|source(?:-directory)?)(?:\s|$)/) {
        my $directive = $1;
        $in_target = $directive eq "iface" && $logical =~ /^\h*iface\h+\Q$iface\E\h+inet\h+/;
        if ($in_target) {
          $position //= scalar @output;
          next;
        }
        if ($directive =~ /^(?:auto|allow-auto|allow-hotplug)$/) {
          my @names = split " ", $logical;
          shift @names;
          $activated ||= grep { $_ eq $iface } @names;
        }
        $loopback ||= $logical =~ /^\h*iface\h+lo\h+inet\h+loopback(?:\s|$)/;
      }
      if ($in_target && $logical =~ /^\h*[^\s#]/) {
        $hwaddress //= "    $1\n" if $logical =~ /^\h*(hwaddress\h+[^\r\n]+)/;
        $old_gateway //= $1 if $logical =~ /^\h*gateway\h+(\S+)/;
        next;
      }
      push @output, $line;
    }

    my $method = $dhcp eq "1" ? "dhcp" : "static";
    my $stanza = $activated ? "" : "auto $iface\n";
    $stanza .= "iface $iface inet $method\n";
    if ($method eq "static") {
      $gateway = $old_gateway // "" unless length $gateway;
      $stanza .= "    address $address\n    netmask $netmask\n";
      $stanza .= "    gateway $gateway\n" if length $gateway;
    }
    $stanza .= $hwaddress // "";

    if (!defined $position) {
      $stanza = "\n$stanza" if @output && $output[-1] !~ /^\s*$/;
      $output[-1] .= "\n" if @output && $output[-1] !~ /\n\z/;
      $position = scalar @output;
    }
    splice @output, $position, 0, $stanza;
    my $updated = join "", @output;
    $updated = "auto lo\niface lo inet loopback\n\n$updated" unless $loopback;

    if ($updated ne $original) {
      seek $file, 0, 0 or die "Cannot seek $path: $!\n";
      print {$file} $updated or die "Cannot write $path: $!\n";
      $file->flush or die "Cannot flush $path: $!\n";
      truncate $file, length $updated or die "Cannot truncate $path: $!\n";
      $file->sync or die "Cannot sync $path: $!\n";
    }
    close $file or die "Cannot close $path: $!\n";
    print $gateway;
  ' -- "${target}" "${interface}" "${dhcp}" "${ipv4:-}" "${netmask:-}" "${gateway:-}") || return 1
  gateway="${effective_gateway}"
}

function RestartIfupdown ()
{
  # Restart only the target interface to avoid disrupting other connections.
  # systemctl restart networking would bring down all interfaces simultaneously.
  ifdown "${interface}" 2>/dev/null || true

  # ifup with DHCP can block for up to ~60 seconds and exit non-zero if the
  # DHCP server does not respond.  Warn the user so the wait is not surprising,
  # then report success or failure explicitly instead of propagating a silent
  # non-zero exit code from ifup.
  echo "Bringing up interface ${interface} (DHCP may take up to 60 seconds)..."
  if ifup "${interface}"; then
    echo "Interface ${interface} is up."
  else
    echo "Warning: ifup ${interface} failed or DHCP did not provide an address." \
         "The configuration has been saved and will be retried on next boot."
  fi
}

# Detect configuration method
DetectConfigMethod

# Apply configuration based on detected method.
#
# Safety principle: persistent config is written to disk BEFORE any live
# network changes.  If power is lost at any point after the config write,
# the interface will come up correctly on the next reboot.
#
# For netplan: netplan apply (called inside Add*Config*) configures the
# interface via networkd — SetStaticIP is NOT called to avoid a race with
# the asynchronous networkd apply.
#
# For ifupdown: RestartIfupdown brings the interface up. SetStaticIP is
# called additionally to apply the static address
# immediately in the current runtime session without waiting for ifup.
if [[ "${dhcp}" == "1" ]]
  then
    # 1. Persist config first — safe on reboot even if power is lost mid-apply
    # 2. netplan apply / RestartIfupdown activates DHCP
    if [[ "${CONFIG_METHOD}" == "netplan" ]]; then
      AddDynamicConfigNetplan
    elif [[ "${CONFIG_METHOD}" == "ifupdown" ]]; then
      UpdateIfaceConfig || exit 1
      RestartIfupdown
    fi
  else
    if [[ "${dhcp}" == "0" ]]
      then
        ConvertNetmask
        # 1. Persist config first
        if [[ "${CONFIG_METHOD}" == "netplan" ]]; then
          # netplan apply handles the live apply; SetStaticIP would race with networkd
          AddStaticConfigNetplan
        elif [[ "${CONFIG_METHOD}" == "ifupdown" ]]; then
          UpdateIfaceConfig || exit 1
          RestartIfupdown
          # 2. Apply immediately in the current runtime session
          SetStaticIP
        fi
    fi
fi
