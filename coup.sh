#!/usr/bin/env bash
#
# A small DHCP server that runs in the console, for Linux and macOS.
#
# Hands out addresses from a pool on the local adapter whose subnet contains that pool.
# Leases are kept in memory and are lost when the script stops. Press Ctrl+C to stop.
#
# Keep this file compatible with bash 3.2, the version that comes with macOS.

usage() {
    cat <<'END'
Usage: coup.sh [--pool FIRST-LAST] [--gateway ADDRESS] [--dns ADDRESS,ADDRESS]

  --pool     First and last address to hand out, for example 192.168.50.100-192.168.50.200.
             If omitted, the script asks for it, and also for the gateway and DNS servers.
  --gateway  Default gateway for the clients. Must be in the same subnet as the pool. Optional.
  --dns      One or more DNS servers for the clients, separated by commas. Optional.

Examples:
  sudo bash coup.sh --pool 192.168.50.100-192.168.50.200 --gateway 192.168.50.1 --dns 1.1.1.1,8.8.8.8
  curl -fsSL https://github.com/opencoup/coup/raw/main/coup.sh | sudo bash
  curl -fsSL https://github.com/opencoup/coup/raw/main/coup.sh | sudo bash -s -- --pool 192.168.50.100-192.168.50.200
END
}

export LC_ALL=C

lease_seconds=3600
offer_seconds=60

message_names=(
    [1]=DISCOVER
    [2]=OFFER
    [3]=REQUEST
    [4]=DECLINE
    [5]=ACK
    [6]=NAK
    [7]=RELEASE
    [8]=INFORM
)

# Both are indexed by the address as a number.
lease_mac=()
lease_expires=()

if [ -t 1 ]; then
    red=$'\e[31m' green=$'\e[32m' yellow=$'\e[33m' reset=$'\e[0m'
fi

complain() {
    echo "$yellow$1$reset" >&2
}

fail() {
    echo "$red$1$reset" >&2
    exit 1
}

# --- Addresses ---

octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
ipv4="$octet(\.$octet){3}"
address_pattern="^[[:space:]]*($ipv4)[[:space:]]*\$"
pool_pattern="^[[:space:]]*($ipv4)[[:space:]]*-[[:space:]]*($ipv4)[[:space:]]*\$"

to_number() {
    local IFS=.
    set -- $1
    echo $((($1 << 24) + ($2 << 16) + ($3 << 8) + $4))
}

to_address() {
    echo "$(($1 >> 24)).$(($1 >> 16 & 255)).$(($1 >> 8 & 255)).$(($1 & 255))"
}

prefix_length() {
    local mask=$1 length=0
    while ((mask & 0x80000000)); do
        ((length++, mask <<= 1))
    done
    echo $length
}

# Prints "adapter address mask" for each address of this computer, the last two as numbers.
local_networks() {
    local name address size
    if [ "$os" = Darwin ]; then
        ifconfig | awk '
            /^[^ \t]/ { name = $1; sub(/:$/, "", name) }
            $1 == "inet" { for (i = 3; i < NF; i++) if ($i == "netmask") print name, $2, $(i + 1) }'
    else
        ip -o -4 addr show | awk '{ split($4, part, "/"); print $2, part[1], part[2] ? part[2] : 32 }'
    fi |
        while read -r name address size; do
            # macOS shows the mask as 0xffffff00, Linux shows its length.
            [[ $size == 0x* ]] || size=$((0xFFFFFFFF << (32 - size) & 0xFFFFFFFF))
            echo "$name $(to_number "$address") $((size))"
        done
}

# Turns "first-last" into the pool plus the adapter that serves it, or explains what is wrong.
resolve_pool() {
    local name address mask
    if ! [[ $1 =~ $pool_pattern ]]; then
        complain "'$1' is not a valid pool. Use first-last, for example 192.168.50.100-192.168.50.200."
        return 1
    fi

    pool_start=$(to_number "${BASH_REMATCH[1]}")
    pool_end=$(to_number "${BASH_REMATCH[5]}")
    if ((pool_start > pool_end)); then
        complain 'The first address of the pool is higher than the last one.'
        return 1
    fi

    # The smallest subnet that contains the pool wins.
    server_mask=-1
    while read -r name address mask; do
        if ((pool_start >= (address & mask) && pool_end <= (address | mask ^ 0xFFFFFFFF) && mask > server_mask)); then
            adapter=$name
            server=$address
            server_mask=$mask
        fi
    done < <(local_networks)

    if ((server_mask < 0)); then
        complain "No adapter on this computer is in the subnet of $1. Give the adapter a static address in that subnet first."
        return 1
    fi

    network_first=$((server & server_mask))
    network_last=$((server | server_mask ^ 0xFFFFFFFF))
    if ((pool_start == network_first || pool_end == network_last)); then
        complain 'The pool includes the network or broadcast address of the subnet.'
        return 1
    fi
}

resolve_gateway() {
    if ! [[ $1 =~ $address_pattern ]]; then
        complain "'$1' is not a valid gateway address."
        return 1
    fi

    gateway=$(to_number "${BASH_REMATCH[1]}")
    if ((gateway <= network_first || gateway >= network_last)); then
        complain "The gateway $1 is not a usable address in the subnet of the pool."
        return 1
    fi
}

resolve_dns() {
    local item items
    dns=()
    read -r -a items <<<"${1//,/ }"
    for item in "${items[@]}"; do
        if ! [[ $item =~ $address_pattern ]]; then
            complain "'$item' is not a valid DNS server address."
            return 1
        fi
        dns+=("$(to_number "$item")")
    done
}

# Asks until the given function accepts the answer. Returns 1 if the answer is blank.
# Reads from the terminal itself, because in "curl | bash" the standard input is this script.
read_valid() {
    local prompt=$1 resolve=$2 text
    while true; do
        printf '%-49s: ' "$prompt" # the longest prompt
        read -r text </dev/tty
        [[ $text =~ [^[:space:]] ]] || return 1
        "$resolve" "$text" && return 0
    done
}

read_pool() {
    local name address mask
    echo 'Adapters on this computer:'
    while read -r name address mask; do
        [[ $name == lo* ]] || printf '  %-18s %s\n' "$(to_address "$address")/$(prefix_length "$mask")" "$name"
    done < <(local_networks)

    read_valid 'DHCP pool, first-last (blank to quit)' resolve_pool
}

# --- Leases ---

is_available() {
    local address=$1 mac=$2 reserved
    ((address >= pool_start && address <= pool_end)) || return 1
    for reserved in "$server" $gateway "${dns[@]}"; do
        ((address != reserved)) || return 1
    done
    [ -z "${lease_mac[address]}" ] || [ "${lease_mac[address]}" = "$mac" ] || ((lease_expires[address] < SECONDS))
}

# Sets $found to the address the client already has, or else the one it asks for, or else the first free one.
find_address() {
    local mac=$1 wanted=$2
    for found in "${!lease_mac[@]}"; do
        [ "${lease_mac[found]}" = "$mac" ] && return 0
    done

    found=$wanted
    is_available "$found" "$mac" && return 0

    for ((found = pool_start; found <= pool_end; found++)); do
        is_available "$found" "$mac" && return 0
    done
    return 1
}

remove_lease() {
    local mac=$1 address
    for address in "${!lease_mac[@]}"; do
        if [ "${lease_mac[address]}" = "$mac" ]; then
            unset "lease_mac[$address]" "lease_expires[$address]"
        fi
    done
}

set_lease() {
    local address=$1 mac=$2 seconds=$3
    remove_lease "$mac"
    lease_mac[address]=$mac
    lease_expires[address]=$((SECONDS + seconds))
}

# --- Network ---

# Bash cannot listen on a UDP port, so this small Perl program receives and sends the packets, written as hex.
# It does one thing per line it reads: "receive" waits for a packet, "send ADDRESS HEX" sends one.
network_helper='
    use strict;
    use Socket;
    $| = 1;
    my ($os, $adapter, $server) = @ARGV;

    sub open_socket {
        my ($address, $option, $value) = @_;
        my $socket;
        my $opened = socket($socket, PF_INET, SOCK_DGRAM, 0)
            && setsockopt($socket, SOL_SOCKET, SO_BROADCAST, 1)
            && setsockopt($socket, SOL_SOCKET, $option, $value)
            && bind($socket, sockaddr_in(67, $address));
        if (!$opened) {
            print "$!\n";
            exit 1;
        }
        return $socket;
    }

    # A socket with the address of the adapter would not receive broadcasts, so listen on all addresses.
    my @sockets;
    if ($os eq "Darwin") {
        # The second socket makes the answers leave through the right adapter.
        # Requests from other networks do come in, but no answer goes back to them.
        push @sockets, open_socket(INADDR_ANY, SO_REUSEADDR, 1);
        push @sockets, open_socket(inet_aton($server), SO_REUSEADDR, 1);
    }
    else {
        # SO_BINDTODEVICE (25) limits the socket to one adapter, so that no other network is served.
        push @sockets, open_socket(INADDR_ANY, 25, "$adapter\0");
    }
    print "ready\n";

    while (my $line = <STDIN>) {
        my ($command, $address, $data) = split " ", $line;
        if ($command eq "send") {
            my $sent = send($sockets[-1], pack("H*", $data), 0, sockaddr_in(68, inet_aton($address)));
            print $sent ? "sent\n" : "$!\n";
            next;
        }

        my ($sender, $packet);
        until ($sender) {
            my $ready = "";
            vec($ready, fileno($_), 1) = 1 for \*STDIN, @sockets;
            next if select($ready, undef, undef, undef) < 1;

            # Nothing is sent to us while we wait, so this means that the script has ended.
            exit if vec($ready, fileno(STDIN), 1);

            my ($socket) = grep { vec($ready, fileno($_), 1) } @sockets;
            $sender = recv($socket, $packet, 4096, 0);
        }
        my ($port, $from) = sockaddr_in($sender);
        print inet_ntoa($from), ":$port ", uc unpack("H*", $packet), "\n";
    }
'

# Starts the helper with its input on file descriptor 3 and its output on 4. Sets $status to "ready" or the error.
start_network() {
    local folder
    folder=$(mktemp -d) && mkfifo "$folder/in" "$folder/out" || fail 'Cannot create temporary files.'
    perl -e "$network_helper" "$os" "$adapter" "$(to_address "$server")" <"$folder/in" >"$folder/out" &
    exec 3>"$folder/in" 4<"$folder/out"
    rm -rf "$folder"
    read -r status <&4
}

# --- Packets (RFC 2131 and RFC 2132) ---

# Reads the request in $packet, where each byte is two hex digits. Returns 1 and sets $problem if it is not usable.
read_packet() {
    local size=$((${#packet} / 2)) i=240 code length value char name=''

    problem="$size bytes is too short for a DHCP message"
    ((size >= 241)) || return 1
    problem='it is not a DHCP message'
    [ "${packet:472:8}" = 63825363 ] || return 1
    problem='it is not a request from a client'
    [ "${packet:0:2}" = 01 ] || return 1

    # The hardware type in the second byte is not checked, because some clients send 0 instead of 1 for Ethernet.
    problem="the hardware address is $((16#${packet:4:2})) bytes long instead of 6"
    [ "${packet:4:2}" = 06 ] || return 1

    type=''
    server_id=''
    current=$((16#${packet:24:8}))
    wanted=$current
    relay=$((16#${packet:48:8}))

    while ((i < size)); do
        code=$((16#${packet:i * 2:2}))
        ((code != 255)) || break
        if ((code == 0)); then
            ((i++))
            continue
        fi

        problem="option $code is cut off"
        ((i + 1 < size)) || return 1
        length=$((16#${packet:i * 2 + 2:2}))
        ((i + 2 + length <= size)) || return 1
        value=${packet:i * 2 + 4:length * 2}
        ((i += 2 + length))

        case $code:$length in
            53:1) type=$((16#$value)) ;;
            54:4) server_id=$((16#$value)) ;;
            50:4) wanted=$((16#$value)) ;;
            12:*)
                # The name comes from the network, so keep control characters away from the console.
                name=''
                while [ -n "$value" ]; do
                    printf -v char "\\x${value:0:2}"
                    [[ $char == [A-Za-z0-9_.-] ]] && name+=$char
                    value=${value:2}
                done
                ;;
        esac
    done

    problem='the DHCP message type is missing'
    [ -n "$type" ] || return 1

    mac=${packet:56:2}-${packet:58:2}-${packet:60:2}-${packet:62:2}-${packet:64:2}-${packet:66:2}
    client=$mac${name:+ $name}
}

# In the log, "<-" is a message from a client and "->" is our answer.
# The sender column fits a hardware address and a 15-character name.
write_log() {
    local from=$1 text=$2 color=$3
    printf '%s%s  %-33s  %s%s\n' "$color" "$(date +%H:%M:%S)" "$from" "$text" "${color:+$reset}"
}

# Adds an option whose value is one or more 4-byte numbers, such as addresses.
add_option() {
    local code=$1
    shift
    options+=$(printf '%02X%02X' "$code" $((4 * $#)))$(printf '%08X' "$@")
}

send_reply() {
    local type=$1 address=$2 reason=$3 options reply target step result
    printf -v options '3501%02X' "$type"
    add_option 54 "$server"

    if ((type != 6)); then
        add_option 1 "$server_mask"
        add_option 51 "$lease_seconds"
        [ -z "$gateway" ] || add_option 3 "$gateway"
        ((${#dns[@]} == 0)) || add_option 6 "${dns[@]}"
    fi

    reply=02${packet:2:4}00                     # reply, hardware type and address length, hops
    reply+=${packet:8:8}0000${packet:20:4}      # transaction id, seconds, flags
    reply+=00000000$(printf '%08X' "$address") # current address, new address
    reply+=0000000000000000${packet:56:32}      # next server, relay agent, client hardware address
    reply+=$(printf '%0384d' 0)                 # server name and boot file
    reply+=63825363${options}FF
    printf -v reply '%-600s' "$reply" # at least 300 bytes
    reply=${reply// /0}

    # A client that renews its address expects the answer there. Others may not have one yet, so broadcast.
    target=255.255.255.255
    if ((type == 5 && current == address)); then
        target=$(to_address "$address")
    fi

    printf -v step '%-8s' "${message_names[type]}"
    step="-> $step"
    echo "send $target $reply" >&3
    read -r result <&4

    if [ "$result" != sent ]; then
        write_log "$client" "$step FAILED, could not send: $result" "$red"
    elif ((type == 6)); then
        write_log "$client" "$step $reason" "$red"
    else
        write_log "$client" "$step $(to_address "$address")" "$green"
    fi
}

handle_request() {
    local wanted_text step in_pool=0 for_other_server=0 holds_wanted=0 reason
    wanted_text=$(to_address "$wanted")
    [ -n "$server_id" ] && ((server_id != server)) && for_other_server=1
    [ "${lease_mac[wanted]}" = "$mac" ] && holds_wanted=1

    step=${message_names[type]:-message type $type}
    if ((wanted != 0)); then
        printf -v step '%-8s %s' "$step" "$wanted_text"
    fi
    write_log "$client" "<- $step"

    # A relay agent forwards requests from other subnets, which this pool cannot serve.
    if ((relay != 0)); then
        write_log "$client" 'No answer: the request was relayed from another subnet' "$yellow"
        return
    fi

    case $type in
        1) # DISCOVER
            if ! find_address "$mac" "$wanted"; then
                write_log "$client" 'No OFFER: the pool has no free address' "$red"
                return
            fi

            # Reserve the address briefly, unless the client already has a running lease on it.
            if [ "${lease_mac[found]}" != "$mac" ] || ((lease_expires[found] < SECONDS)); then
                set_lease "$found" "$mac" "$offer_seconds"
            fi

            send_reply 2 "$found"
            ;;
        3) # REQUEST
            if ((for_other_server)); then
                remove_lease "$mac"
                write_log "$client" "No ACK: the client chose another DHCP server, $(to_address "$server_id")" "$yellow"
                return
            fi

            if is_available "$wanted" "$mac"; then
                set_lease "$wanted" "$mac" "$lease_seconds"
                send_reply 5 "$wanted"
                return
            fi

            # Without a server id, an address outside the pool may belong to another DHCP server.
            ((wanted >= pool_start && wanted <= pool_end)) && in_pool=1
            if [ -z "$server_id" ] && ((!in_pool)); then
                write_log "$client" "No ACK: $wanted_text is not in the pool" "$yellow"
                return
            fi

            reason='is not in the pool'
            ((in_pool)) && reason='is not available'
            send_reply 6 0 "$wanted_text $reason"
            ;;
        4) # DECLINE: the client found the address already in use, so rest it for a while
            ((!for_other_server && holds_wanted)) || return
            lease_mac[wanted]=declined
            lease_expires[wanted]=$((SECONDS + lease_seconds))
            write_log "$client" "$wanted_text is in use by another device, skipping it for now" "$yellow"
            ;;
        7) # RELEASE
            ((!for_other_server && holds_wanted)) || return
            unset "lease_mac[$wanted]" "lease_expires[$wanted]"
            write_log "$client" "$wanted_text is free again"
            ;;
    esac
}

# --- Main ---

main() {
    local pool='' gateway_text='' dns_text='' tool item list=''

    while (($# > 0)); do
        case $1 in
            -h | --help)
                usage
                exit
                ;;
            --pool | --gateway | --dns)
                (($# > 1)) || fail "$1 needs a value."
                ;;
            *) fail "Unknown option '$1'. Use --help to see the options." ;;
        esac

        case $1 in
            --pool) pool=$2 ;;
            --gateway) gateway_text=$2 ;;
            --dns) dns_text=$2 ;;
        esac
        shift 2
    done

    os=$(uname)
    ((EUID == 0)) || fail 'DHCP uses port 67, which needs root. Run the script with sudo.'
    for tool in perl $([ "$os" = Darwin ] && echo ifconfig || echo ip); do
        command -v "$tool" >/dev/null || fail "This script needs '$tool', which is not installed."
    done

    if [ -n "$pool" ]; then
        resolve_pool "$pool" || exit 1
    else
        { true </dev/tty; } 2>/dev/null || fail 'There is no terminal to ask for the pool. Use --pool.'
        read_pool || exit 0
    fi

    # Only ask for the optional settings when the pool was asked for too, so that --pool alone runs unattended.
    if [ -n "$gateway_text" ]; then
        resolve_gateway "$gateway_text" || exit 1
    elif [ -z "$pool" ]; then
        read_valid 'Gateway (blank for none)' resolve_gateway || gateway=''
    fi

    if [ -n "$dns_text" ]; then
        resolve_dns "$dns_text" || exit 1
    elif [ -z "$pool" ]; then
        read_valid 'DNS servers, separated by commas (blank for none)' resolve_dns || dns=()
    fi

    start_network
    if [ "$status" != ready ]; then
        fail "Cannot listen on $(to_address "$server"):67. Another DHCP server may be running, or the adapter may be disconnected. ($status)"
    fi

    for item in "${dns[@]}"; do
        list+=${list:+, }$(to_address "$item")
    done

    echo "${green}DHCP server listening on $(to_address "$server"):67 ($adapter)$reset"
    echo "Pool   : $(to_address "$pool_start") - $(to_address "$pool_end")"
    echo "Gateway: $([ -n "$gateway" ] && to_address "$gateway" || echo none)"
    echo "DNS    : ${list:-none}"
    echo 'Press Ctrl+C to stop.'

    while echo receive >&3 && read -r sender packet <&4; do
        if read_packet; then
            handle_request
        else
            write_log "$sender" "Ignored a packet: $problem" "$yellow"
        fi
    done
    fail 'The network helper stopped unexpectedly.'
}

# Keep this as the last line, so that a download that is cut off does nothing.
main "$@"
