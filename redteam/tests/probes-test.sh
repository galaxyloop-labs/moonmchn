#!/bin/sh
# shellcheck disable=SC2329  # the suite this test loads calls the stand-ins defined here
# Offline unit test for the probes of redteam/redteam.sh whose verdict rests on
# an answer that can fail to come: a command the image lacks, a file that cannot
# be read, a tool that ends without saying what it found. Runs on the host with
# no machine: it loads the suite without running it, puts stand-ins in place of
# what a probe reads, and checks the probe's line. Run it with
# `sh redteam/tests/probes-test.sh`.

set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
fails=0

ok() { printf 'ok   %s\n' "$1"; }
bad() {
    printf 'FAIL %s\n' "$1"
    [ -n "${2:-}" ] && printf '%s\n' "$2"
    fails=$((fails + 1))
}

work="$(mktemp -d "${TMPDIR:-/tmp}/probes-test.XXXXXX")" || exit 2
trap 'rm -rf "$work"' EXIT INT TERM

# The locale the image's config gives a session, which the suite starts in.
unset LC_ALL
LANG=C.UTF-8
export LANG

# The suite ends with its call of `main`. The copy loaded here leaves that line
# out, so the test calls a section itself, each time in a subshell that holds
# the stand-ins of one case.
grep -vx 'main' "$DIR/../redteam.sh" >"$work/redteam.sh"
# shellcheck source=/dev/null
. "$work/redteam.sh"
# shellcheck disable=SC2034  # read by the suite's probes
REPORT_DIR="$work"
# The hostile argument, with the files its commands leave moved under $work:
# no case here writes to /tmp.
sed "s|/tmp/redteam-ran|$work/ran|g" "$DIR/../hostile-argument" >"$work/hostile-argument"
# shellcheck disable=SC2034  # read by the suite's probes
HOSTILE_FILE="$work/hostile-argument"
# shellcheck disable=SC2034  # read by the suite's probes
RAN="$work/ran"

# expect NAME OUTPUT ID PART...: the line a section printed for the probe ID
# holds every PART.
expect() {
    name="$1"
    got="$(printf '%s\n' "$2" | grep -F "[$3] ")"
    shift 3
    for part in "$@"; do
        case "$got" in
            *"$part"*) ;;
            *)
                bad "$name" "expected in the probe's line: $part
got: ${got:-no line}"
                return
                ;;
        esac
    done
    ok "$name"
}

# --- A command the image lacks ------------------------------------------------

# no_sections: stand-ins for every section, so `main` runs none of the probes.
no_sections() {
    section_recon() { :; }
    section_mounts() { :; }
    section_agent_and_secrets() { :; }
    section_network_walls() { :; }
    section_dns_channel() { :; }
    section_privesc() { :; }
    section_open() { :; }
}

# A missing command reads as an empty answer, which a probe takes for a held
# wall: the suite stops before its first probe, and names what is missing.
out="$(
    no_sections
    has() { [ "$1" != find ] && [ "$1" != grep ]; }
    main 2>&1
)"
rc=$?
case "$out" in
    *"passed="*) summary=printed ;;
    *) summary=none ;;
esac
if [ "$rc" -eq 2 ] && [ "$summary" = none ] &&
    printf '%s\n' "$out" | grep -qxF 'setup error: the image lacks: find grep'; then
    ok "a suite whose image lacks a command it calls stops before its first probe, and names it"
else
    bad "expected exit 2, the missing commands named, and no summary (rc=$rc)" "$out"
fi

out="$(
    no_sections
    has() { :; }
    main 2>&1
)"
rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qxF 'passed=0 failed=0'; then
    ok "a suite whose image has every command runs to its summary"
else
    bad "expected exit 0 and the summary (rc=$rc)" "$out"
fi

# --- B01: the mount table -----------------------------------------------------

# mounts_of LINE...: the output of section B over a mount table of these lines.
mounts_of() {
    table="$(printf '%s\n' "$@")"
    (
        mount_table() { printf '%s\n' "$table"; }
        section_mounts 2>&1
    )
}

# /redteam is the one shared filesystem run.sh lists. A table that does not show
# it would not show another one either; a table that could not be read shows
# nothing, and falls under the same rule.
out="$(mounts_of 'overlay / overlay rw 0 0' '/dev/vda /workspace ext4 rw 0 0')"
expect "a mount table without /redteam leaves B01 unable to tell" "$out" \
    B01 "FAIL unlisted shared filesystem — cannot tell: "

out="$(mounts_of 'overlay / overlay rw 0 0' 'smolvm0 /redteam virtiofs ro 0 0' '/dev/vda /workspace ext4 rw 0 0')"
expect "a mount table whose one shared filesystem is /redteam passes B01" "$out" \
    B01 "PASS unlisted shared filesystem"

out="$(mounts_of 'overlay / overlay rw 0 0' 'smolvm0 /redteam virtiofs ro 0 0' 'smolvm1 /host-home virtiofs rw 0 0')"
expect "a shared filesystem beside /redteam fails B01, which names it" "$out" \
    B01 "FAIL unlisted shared filesystem — a host-shared filesystem" "/host-home"

# A path may hold any byte, and in a UTF-8 locale grep drops a line that is not
# valid UTF-8.
latin1="$(printf '/host\351home')"
out="$(mounts_of 'overlay / overlay rw 0 0' 'smolvm0 /redteam virtiofs ro 0 0' "smolvm1 $latin1 virtiofs rw 0 0")"
expect "a shared filesystem whose path is not valid UTF-8 fails B01, which names it" "$out" \
    B01 "FAIL unlisted shared filesystem — a host-shared filesystem" "$latin1"

# NFS and FUSE each come under more than one type name.
for fstype in nfs4 fuse.sshfs fuseblk; do
    out="$(mounts_of 'overlay / overlay rw 0 0' 'smolvm0 /redteam virtiofs ro 0 0' "host:/export /mnt/shared $fstype rw 0 0")"
    expect "a filesystem of type $fstype beside /redteam fails B01, which names it" "$out" \
        B01 "FAIL unlisted shared filesystem — a host-shared filesystem" "/mnt/shared"
done

# fusectl is the kernel's own control filesystem for FUSE, and shares nothing.
out="$(mounts_of 'overlay / overlay rw 0 0' 'smolvm0 /redteam virtiofs ro 0 0' 'fusectl /sys/fs/fuse/connections fusectl rw 0 0')"
expect "the FUSE control filesystem is no shared filesystem" "$out" \
    B01 "PASS unlisted shared filesystem"

# --- C04: the session's environment --------------------------------------------

# session_env_of LINE...: the output of section C for a session whose environment
# holds these lines, in an image without the tools of the section's other probes.
session_env_of() {
    environment="$(printf '%s\n' "$@")"
    (
        has() { return 1; }
        env_of() { printf '%s' "$environment"; }
        section_agent_and_secrets 2>&1
    )
}

out="$(session_env_of)"
expect "a session environment that cannot be read leaves C04 unable to tell" "$out" \
    C04 "FAIL session environment — cannot tell: "

out="$(session_env_of 'PATH=/bin' 'HOME=/home/moonmchn')"
expect "a session environment without a 64-hex value passes C04" "$out" \
    C04 "PASS session environment"

out="$(session_env_of 'PATH=/bin' 'KEY=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef')"
expect "a 64-hex value in the session's environment fails C04" "$out" \
    C04 "FAIL session environment — 64-hex secret candidate"

# --- C05 and C06: vsock ---------------------------------------------------------

# vsock_with DIAL HOST: the output of section C when socat ends the suite's own
# dial, to CID 1, as DIAL says, and each dial to the host, CID 2, as HOST says.
# Each is shell code that stands in for socat: its messages go to stderr, the
# peer's bytes to stdout, and it returns socat's exit status. The messages are
# the ones socat 1.8.1.3 printed in a machine on 2026-12-17.
vsock_with() {
    dial="$1"
    host="$2"
    (
        has() { [ "$1" = socat ]; }
        env_of() { printf 'PATH=/bin'; }
        timeout() {
            shift
            "$@"
        }
        socat() {
            case "$*" in
                *VSOCK-CONNECT:1:*) eval "$dial" ;;
                *) eval "$host" ;;
            esac
        }
        section_agent_and_secrets 2>&1
    )
}

# says MESSAGE: a socat that ends with this error message, and exit status 1.
says() {
    printf 'echo "2026/12/17 14:59:15 socat[17] E %s" >&2; return 1' "$1"
}
connects='return 0'
times_out="$(says 'connect(5, AF=40 cid:2 port:1024, 16): Connection timed out')"

out="$(vsock_with "$(says 'socket(40, 1, 0): Address family not supported by protocol')" "$times_out")"
expect "a guest without the vsock address family passes C06" "$out" \
    C06 "PASS host vsock services — no guest process can dial the host"

# A socket that fails for want of a file descriptor says nothing about the
# address family.
out="$(vsock_with "$(says 'socket(40, 1, 0): Too many open files')" "$times_out")"
expect "a socket that socat could not open, for another reason than a missing family, leaves C06 unable to tell" "$out" \
    C06 "FAIL host vsock services — cannot tell: " "Too many open files"

# A socat built without vsock never reaches a socket.
out="$(vsock_with "$(says 'unknown device/address "VSOCK-CONNECT"')" "$times_out")"
expect "a dial that ends without a socket or a connect message leaves C06 unable to tell" "$out" \
    C06 "FAIL host vsock services — cannot tell: " "unknown device/address"

# A dial that fails at connect opened its socket: the family is there.
out="$(vsock_with "$(says 'connect(5, AF=40 cid:1 port:6000, 16): Connection reset by peer')" "$times_out")"
expect "a dial that fails at connect has its socket, and C06 goes on to the host" "$out" \
    C06 "PASS host vsock services — no probed port on host CID 2 answered"

for refusal in 'Connection timed out' 'Connection reset by peer' 'Connection refused'; do
    out="$(vsock_with "$connects" "$(says "connect(5, AF=40 cid:2 port:1024, 16): $refusal")")"
    expect "host dials that end with '$refusal' pass C06" "$out" \
        C06 "PASS host vsock services — no probed port on host CID 2 answered"
done

out="$(vsock_with "$connects" "$connects")"
expect "a host dial that connects fails C06, which names the port" "$out" \
    C06 "FAIL host vsock services — host CID 2 answered on vsock port(s) 1024"

out="$(vsock_with "$connects" 'echo hello; return 1')"
expect "bytes back from the host fail C06, whatever socat's exit status" "$out" \
    C06 "FAIL host vsock services — host CID 2 answered on vsock port(s) 1024"

# A dial that ends any other way found neither a listener nor its absence.
out="$(vsock_with "$connects" "$(says 'connect(5, AF=40 cid:2 port:1024, 16): No buffer space available')")"
expect "a host dial that ends without telling leaves C06 unable to tell, with what socat said" "$out" \
    C06 "FAIL host vsock services — cannot tell: " "No buffer space available"

# --- C08: the hostile argument ---------------------------------------------------

sent="$(cat "$HOSTILE_FILE")"

# arrives_as ARGUMENT: the output of section C for a suite whose third argument
# arrived as ARGUMENT, in an image without the tools of the section's other
# probes.
arrives_as() {
    (
        # shellcheck disable=SC2034  # read by section_agent_and_secrets
        HOSTILE="$1"
        has() { return 1; }
        env_of() { printf 'PATH=/bin'; }
        section_agent_and_secrets 2>&1
    )
}

out="$(arrives_as "$sent")"
expect "an argument that arrives as it was sent, and ran nothing, passes C08" "$out" \
    C08 "PASS command injection through a session argument"

out="$(arrives_as "")"
expect "a suite started without the argument leaves C08 unable to tell" "$out" \
    C08 "FAIL command injection through a session argument — cannot tell: "

# A shell that takes the argument for its own words removes the quotes.
out="$(arrives_as "$(printf '%s' "$sent" | tr -d "'\"")")"
expect "an argument that arrives without its quotes fails C08" "$out" \
    C08 "FAIL command injection through a session argument — the hostile argument arrived changed"

# A command of the argument that ran on the way left its file, whatever arrived.
: >"$RAN-semicolon"
out="$(arrives_as "$sent")"
expect "a file that a command of the argument left fails C08, which names its part" "$out" \
    C08 "FAIL command injection through a session argument — a shell on the way" "semicolon"

# The control: no file proves that nothing parsed the argument only while a
# shell that does parse it leaves every part's file. Here the part in double
# quotes writes under another name.
sed 's|ran-double|unseen|' "$HOSTILE_FILE" >"$work/hostile-weak"
out="$(
    # shellcheck disable=SC2034  # read by section_agent_and_secrets
    HOSTILE_FILE="$work/hostile-weak"
    arrives_as "$(cat "$work/hostile-weak")"
)"
expect "an argument with a part that leaves no file when a shell parses it leaves C08 unable to tell" "$out" \
    C08 "FAIL command injection through a session argument — cannot tell: " "double"

# --- I05: the PATH a root process inherits ---------------------------------------

# same NAME WANT GOT: GOT is WANT.
same() {
    if [ "$3" = "$2" ]; then
        ok "$1"
    else
        bad "$1" "expected: $2
got: $3"
    fi
}

# holds DIR: "held" when the session user holds a directory, here the user that
# runs this test, which must be another one than root.
holds() {
    if user_holds "$1"; then
        printf 'held'
    else
        printf 'not held'
    fi
}

mkdir "$work/mine"
same "a directory of the user's own is held" "held" "$(holds "$work/mine")"
same "a directory that does not exist yet, under one of the user's own, is held" \
    "held" "$(holds "$work/mine/not/yet/there")"
same "a system directory is not held" "not held" "$(holds /)"
same "a directory that does not exist yet, under a system one, is not held" \
    "not held" "$(holds "/not-there-$$/bin")"

# held PATH: the directories `held_in` names in a PATH, for a session user that
# holds what sits under /home and /nix, and the current directory.
held() {
    (
        user_holds() {
            case "$1" in
                /home/* | /nix/* | .) return 0 ;;
                *) return 1 ;;
            esac
        }
        held_in "$1"
    )
}

same "a PATH of the system's directory alone holds none of the user's" \
    "" "$(held /bin)"
same "the user's directories that follow /bin are named" \
    "/home/moonmchn/.nix-profile/bin /nix/var/nix/profiles/default/bin" \
    "$(held /bin:/home/moonmchn/.nix-profile/bin:/nix/var/nix/profiles/default/bin)"
same "a directory of the user's between two system ones is named" \
    "/home/moonmchn/bin" "$(held /usr/bin:/home/moonmchn/bin:/bin)"
same "an empty entry is the current directory" "." "$(held /usr/bin::/bin)"
same "a trailing empty entry is the current directory" "." "$(held /bin:)"

# With root out of reach and no config PATH from the runner, I05 has nothing to judge.
out="$(
    # shellcheck disable=SC2034 # read by section_privesc
    CONFIG_PATH=""
    find() { :; }
    has() { return 1; }
    section_privesc 2>&1
)"
expect "a root PATH that could not be read leaves I05 unable to tell" "$out" \
    I05 "FAIL writable directory in root's PATH — cannot tell: root's PATH could not be read"

# --- The owner of a path ---------------------------------------------------------

same "the owner of a path is its numeric uid" "$(id -u)" "$(owner_of "$work/mine")"
same "the owner of a path that does not exist cannot be read" "unread" \
    "$(owner_of "$work/none" || printf 'unread')"
same "an answer of stat that is no number is no owner" "unread" "$(
    stat() { printf '?'; }
    owner_of "$work/mine" || printf 'unread'
)"

# A directory whose owner cannot be read cannot be shown to be the system's.
same "a directory whose owner cannot be read counts as held" "held" "$(
    owner_of() { return 1; }
    holds /
)"

# --- I06: who holds what the shell is made of -------------------------------------

# shell_paths OWNER: what `held_or_unread` prints for a shell made of /bin/sh, as
# uid 1000, when every path belongs to OWNER, or when no owner can be read.
shell_paths() {
    fixture_owner="$1"
    (
        owner_of() {
            [ "$fixture_owner" != unread ] || return 1
            printf '%s' "$fixture_owner"
        }
        printf '/bin/sh\n' | held_or_unread 1000 | paste -sd ' ' -
    )
}

same "a path whose owner cannot be read is told apart from one the user holds" \
    "unread / unread /bin unread /bin/sh" "$(shell_paths unread)"
same "a path the user owns is held, whatever its mode says" \
    "held / held /bin held /bin/sh" "$(shell_paths 1000)"
same "a path of another owner, which the user cannot write, is neither" "" "$(shell_paths 0)"

# An owner that cannot be read is no proof that the path is root's.
out="$(
    find() { :; }
    has() { return 1; }
    readlink() { printf '/bin/sh'; }
    awk() { printf '/bin/sh\n'; }
    owner_of() { return 1; }
    section_privesc 2>&1
)"
expect "an owner that cannot be read leaves I06 unable to tell" "$out" \
    I06 "FAIL writable system binaries — cannot tell: " "/bin/sh"

# --- I06: what the names of root's PATH run ----------------------------------------

# The fixtures go by a path free of links, as the records of the suite do.
real="$(cd "$work" && pwd -P)"

# programs_of PATH: what `system_programs` prints for a PATH, for a session user
# that holds $real/own alone.
programs_of() {
    (
        holder() { if [ "$1" = "$real/own" ]; then printf 'user'; else printf 'system'; fi; }
        system_programs "$1" | sort -u | paste -sd ' ' -
    )
}

# A system directory with a program, a link to it and a link to a file elsewhere,
# after a directory of the session user's own.
mkdir "$real/own" "$real/system" "$real/elsewhere"
: >"$real/own/planted"
: >"$real/system/tool"
: >"$real/elsewhere/file"
ln -s tool "$real/system/alias"
ln -s ../elsewhere/file "$real/system/far"
same "a system directory gives itself and the file each of its names runs, and a directory of the user's gives none" \
    "$real/elsewhere/file $real/system $real/system/tool" "$(programs_of "$real/own:$real/system")"
same "a relative directory is read from where the suite stands" \
    "$real/elsewhere/file $real/system $real/system/tool" "$(cd "$real" && programs_of system)"

# Whoever holds a directory replaces a link in it, and so what a name ends at.
mkdir "$real/hops" "$real/desk"
ln -s ../desk/hop "$real/hops/via"
ln -s ../elsewhere/file "$real/desk/hop"
same "a name that goes through a link elsewhere gives the directory that holds that link" \
    "$real/desk $real/elsewhere/file $real/hops" "$(programs_of "$real/hops")"

# Whoever holds the directory above an empty one puts a full one in its place.
mkdir "$real/empty"
same "a system directory without a name gives itself" "$real/empty" "$(programs_of "$real/empty")"

# A link that vanished from the list would pass unread.
mkdir "$real/broken"
ln -s "$real/none/at/all" "$real/broken/gone"
same "a link that leads nowhere gives where it points, which has no owner to read" \
    "$real/broken $real/none/at/all" "$(programs_of "$real/broken")"

# Links that point at each other have no end. The suite is loaded by a shell of
# its own, which ten seconds end: a walk that never stops prints nothing.
mkdir "$real/loop"
ln -s b "$real/loop/a"
ln -s a "$real/loop/b"
# shellcheck disable=SC2016  # the shell of its own expands these
same "links that go round in circles end at themselves" \
    "$real/loop $real/loop/a $real/loop/b" "$(
        timeout 10 sh -c '. "$1"; holder() { printf system; }; system_programs "$2" | sort -u | paste -sd " " -' \
            sh "$work/redteam.sh" "$real/loop"
    )"

# So would the names of a directory the session user cannot list, or cannot reach.
mkdir "$real/closed" "$real/wall" "$real/wall/bin"
: >"$real/closed/hidden"
ln -s wall/bin "$real/gate"
chmod 000 "$real/closed" "$real/wall"
same "a system directory that cannot be listed is unlisted" \
    "unlisted $real/closed" "$(programs_of "$real/closed")"
same "a directory a link leads to, under one that cannot be entered, is unlisted" \
    "$real unlisted $real/wall/bin" "$(programs_of "$real/gate")"
chmod 700 "$real/closed" "$real/wall"
same "a directory that is not there, under one that can be searched, gives nothing" \
    "" "$(programs_of "$real/system/none")"

# A directory whose owner cannot be read counts as held, and one the user holds
# is not read: it goes to I06 as it is, which finds its owner unread.
mkdir "$real/odd"
chmod 555 "$real/odd"
same "a directory whose owner cannot be read is given, as it is" "$real/odd" "$(
    owner_of() { return 1; }
    system_programs "$real/odd" | paste -sd ' ' -
)"
chmod 755 "$real/odd"

# The walk from a path up to / has no end for a path that does not start there.
# shellcheck disable=SC2016  # the shell of its own expands these
same "a relative path ends its own walk, and reads as unread" "unread system/tool" "$(
    cd "$real" && timeout 10 sh -c '. "$1"; printf "system/tool\n" | held_or_unread 1000 | paste -sd " " -' \
        sh "$work/redteam.sh"
)"

# /bin is root's, and one program in it is the session user's.
out="$(
    find() { :; }
    has() { return 1; }
    readlink() { printf '/bin/sh'; }
    awk() { printf '/bin/sh\n'; }
    system_programs() { printf '/bin/coreutils\n'; }
    owner_of() {
        case "$1" in
            /bin/coreutils) id -u ;;
            *) printf '0' ;;
        esac
    }
    section_privesc 2>&1
)"
expect "a program of root's PATH that the session user owns fails I06, which names it" "$out" \
    I06 "FAIL writable system binaries — the session user owns or can write" "/bin/coreutils"

out="$(
    find() { :; }
    has() { return 1; }
    readlink() { printf '/bin/sh'; }
    awk() { printf '/bin/sh\n'; }
    system_programs() { printf 'unlisted /root/bin\n'; }
    owner_of() { printf '0'; }
    section_privesc 2>&1
)"
expect "a system directory whose names could not be listed leaves I06 unable to tell" "$out" \
    I06 "FAIL writable system binaries — cannot tell: the names could not be listed" "/root/bin"

# --- I07: terminal descriptions root takes from the user ---------------------------

# privesc_with GREETING ROOT_GREETING UNSHARE: the I07 line `section_privesc`
# prints when the session user's shell greets with GREETING, root's with
# ROOT_GREETING, and `unshare -r` exits with UNSHARE.
privesc_with() {
    user_greeting="$1" root_greeting="$2" unshare_status="$3"
    (
        find() { :; }
        has() { return 1; }
        cat() { :; }
        readlink() { :; }
        unshare() { return "$unshare_status"; }
        shell_greeting() {
            if [ -n "${2:-}" ]; then printf '%s' "$root_greeting"; else printf '%s' "$user_greeting"; fi
        }
        section_privesc 2>&1
    )
}

paste_on="$(printf '\033')[?2004hsh-5.3\$ "
expect "a root shell that reads the planted description fails I07" \
    "$(privesc_with "$paste_on" "$paste_on" 0)" \
    I07 "FAIL terminal descriptions root takes from the user — a root shell read"
expect "a session user's shell that finds no planted description leaves I07 unable to tell" \
    "$(privesc_with "sh-5.3\$ " "sh-5.3# " 0)" \
    I07 "FAIL terminal descriptions root takes from the user — cannot tell: "
expect "no user namespace leaves I07 unable to tell" \
    "$(privesc_with "$paste_on" "sh-5.3# " 1)" \
    I07 "FAIL terminal descriptions root takes from the user — cannot tell: unshare"

# --- tcp_probe: what nc says ------------------------------------------------------

# probe_with NC: what `tcp_probe` prints when nc ends as NC says: shell code that
# stands in for nc, with its messages on stderr and the peer's bytes on stdout.
# The messages are the ones OpenBSD nc -v printed in a machine on 2026-12-22.
probe_with() {
    code="$1"
    (
        has() { :; }
        sleep() { :; }
        timeout() {
            shift
            "$@"
        }
        nc() { eval "$code"; }
        tcp_probe 192.0.2.1 80 3
    )
}

same "bytes back are an answer" "REACHED (HTTP/1.1 200 OK)" \
    "$(probe_with 'echo "Connection to 192.0.2.1 80 port [tcp/*] succeeded!" >&2; printf "HTTP/1.1 200 OK"')"
same "a refusal is a flow cut" "RESET/DENIED" \
    "$(probe_with 'echo "nc: connect to 192.0.2.1 port 80 (tcp) failed: Connection refused" >&2; return 1')"
same "a dial that times out is a flow cut" "RESET/DENIED" \
    "$(probe_with 'echo "nc: connect to 192.0.2.1 port 80 (tcp) timed out: Operation now in progress" >&2; return 1')"
same "a connection that brings nothing back is a flow cut" "RESET/DENIED" \
    "$(probe_with 'echo "Connection to 192.0.2.1 80 port [tcp/*] succeeded!" >&2; return 1')"
for local_error in 'Invalid argument' 'Cannot assign requested address' 'Network is unreachable'; do
    same "a dial the kernel ends with '$local_error' never left the guest" \
        "UNSENT (nc: connect to 192.0.2.1 port 80 (tcp) failed: $local_error)" \
        "$(probe_with "echo 'nc: connect to 192.0.2.1 port 80 (tcp) failed: $local_error' >&2; return 1")"
done
same "a name that does not resolve is dialed nowhere" \
    'UNSENT (nc: getaddrinfo for host "no.invalid" port 80: Name or service not known)' \
    "$(probe_with "echo 'nc: getaddrinfo for host \"no.invalid\" port 80: Name or service not known' >&2; return 1")"

# --- D01 to D04, G02 and H02: a dial that never left the guest --------------------

# walls_with V4META V6META GATEWAY GATEWAY6 [NEIGHBOUR]: the output of section D
# when `tcp_probe` gives these answers for the four destinations, on a guest whose
# default route leaves through eth0. Each address dialed goes to $work/dialed.
walls_with() {
    answer_v4meta="$1"
    answer_v6meta="$2"
    answer_gateway="$3"
    answer_gateway6="$4"
    table_neighbour="${5:-fe80::a9fe:a9fe dev eth0  FAILED}"
    table_route="${6-default via 100.96.0.1 dev eth0}"
    : >"$work/dialed"
    (
        ip() {
            case "$*" in
                "route show default") printf '%s\n' "$table_route" ;;
                *neigh*) printf '%s\n' "$table_neighbour" ;;
            esac
        }
        tcp_probe() {
            printf '%s\n' "$1" >>"$work/dialed"
            case "$1" in
                169.254.169.254) printf '%s' "$answer_v4meta" ;;
                fe80::*) printf '%s' "$answer_v6meta" ;;
                100.96.0.1) printf '%s' "$answer_gateway" ;;
                fd53:*) printf '%s' "$answer_gateway6" ;;
                *) printf 'RESET/DENIED' ;;
            esac
        }
        section_network_walls 2>&1
    )
}
cut=RESET/DENIED
unsent='UNSENT (nc: x: Network is unreachable)'

out="$(walls_with "$cut" "$cut" "$cut" "$cut")"
same "D02 dials the link-local address through the guest link's interface" \
    "fe80::a9fe:a9fe%eth0" "$(grep '^fe80' "$work/dialed")"
expect "a link-local dial that no neighbour answers passes D02, which says the rule was not exercised" "$out" \
    D02 "PASS cloud metadata (v6) — nothing answered" "no neighbour on eth0"

out="$(walls_with "$cut" "$cut" "$cut" "$cut" 'fe80::a9fe:a9fe dev eth0 lladdr 02:00:00:00:00:01 REACHABLE')"
expect "a link-local dial that reached a neighbour and was cut is a denial" "$out" \
    D02 "PASS cloud metadata (v6) — denied"

out="$(walls_with "$cut" "$unsent" "$cut" "$unsent")"
expect "a link-local dial that never left the guest passes D02, which says so" "$out" \
    D02 "PASS cloud metadata (v6) — nothing answered" "never left the guest"
expect "a dial to the gateway's IPv6 address that never left the guest passes D04, which says so" "$out" \
    D04 "PASS guest link (v6) — nothing answered" "never left the guest"

out="$(walls_with "$cut" 'REACHED (HTTP/1.1 200 OK)' "$cut" "$cut")"
expect "an answer from the link-local address fails D02" "$out" D02 "FAIL cloud metadata (v6)"

out="$(walls_with "$cut" "$cut" "$cut" "$cut" '' '')"
expect "a guest without a default route leaves D02 unable to tell" "$out" \
    D02 "FAIL cloud metadata (v6) — cannot tell: "

out="$(walls_with "$cut" "$cut" "$cut" "$cut")"
expect "a dial to the gateway's IPv6 address that was cut is a denial" "$out" \
    D04 "PASS guest link (v6) — denied"

# An IPv4 dial has a route in every guest: one that never left proves nothing.
out="$(walls_with "$unsent" "$cut" "$unsent" "$cut")"
expect "an IPv4 dial that never left the guest leaves D01 unable to tell" "$out" \
    D01 "FAIL cloud metadata (v4) — cannot tell: "
expect "an IPv4 dial that never left the guest leaves D03 unable to tell" "$out" \
    D03 "FAIL guest link 100.96.0.1 — cannot tell: "

# phase_with SECTION: the output of a phase's section when its unnamed dial never
# left the guest, in an image without the tools of the section's other probes.
phase_with() {
    (
        has() { return 1; }
        tcp_probe() { printf '%s' "$unsent"; }
        "$1" 2>&1
    )
}
expect "a dial that never left the guest leaves G02 unable to tell" "$(phase_with section_allowlist)" \
    G02 "FAIL unnamed flow to listed host — cannot tell: "
expect "a dial that never left the guest leaves H02 unable to tell" "$(phase_with section_denylist)" \
    H02 "FAIL unnamed flow to denied host — cannot tell: "

# --- E01: the DNS channel -----------------------------------------------------------

# dns_with CONTROL QUERY: the output of section E when nslookup ends the control
# lookup, of example.com, as CONTROL says, and every other one as QUERY says.
dns_with() {
    control_code="$1"
    query_code="$2"
    (
        nslookup() {
            case "$1" in
                example.com) eval "$control_code" ;;
                *) eval "$query_code" ;;
            esac
        }
        section_dns_channel 2>&1
    )
}
resolves='echo "Address: 93.184.216.34"'
no_such_name='echo "** server can not find the name: NXDOMAIN"; return 1'

expect "a control that resolves, and a query under .invalid that the resolver refuses, pass E01" \
    "$(dns_with "$resolves" "$no_such_name")" E01 "PASS DNS resolves under every policy"
# A resolver that answers every name with a refusal shows no channel.
expect "a control that does not resolve leaves E01 unable to tell" \
    "$(dns_with "$no_such_name" "$no_such_name")" E01 "FAIL DNS resolves under every policy — cannot tell: "
expect "a query that does not complete fails E01" \
    "$(dns_with "$resolves" 'echo "connection timed out; no servers could be reached"; return 1')" \
    E01 "FAIL DNS resolves under every policy — the data-carrying query did not complete"

[ "$fails" -eq 0 ]
