#!/bin/env bash

VERBOSE=${VERBOSE:--vv}
QUICK=${QUICK:-false}
BUILD_DIR=${BUILD_DIR:-$PWD/build}
LOG_DIR=${LOG_DIR:-/tmp/lhsmtool_phobos}
SERVERNAME=${SERVERNAME:-$(hostname)}
USE_DAEMON=${USE_DAEMON:-false}

mkdir -p "$LOG_DIR"

FIFO="$LOG_DIR/event_fifo"
EVENTS="$LOG_DIR/hsm_events"
PHOBOSD_LOG="$LOG_DIR/phobosd.log"
PHOBOSD_LOCK=/tmp/phobosd.lock
PHOBOSD_PID=/tmp/phobosd.pid
PHOBOSD_SOCKET=/tmp/lrs
LIBRARY_BIS="lib_bis"
LUSTRE_ROOT=/mnt/lustre
FSNAME=lustre
SKIP=77
COPYTOOL_PID=
declare -a dirs
if [ -z ${VALGRIND+x} ]
then
    VALGRIND=${VALGRIND:-valgrind --leak-check=full --show-leak-kinds=all \
--track-origins=yes --error-exitcode=1 \
--suppressions=tests/valgrind.supp \
--gen-suppressions=all}
fi

# Safe check QUICK variable
if [[ "$QUICK" != "true" ]]
then
    QUICK=false
fi

# Safe check USE_DAEMON variable
if [[ "$USE_DAEMON" != "true" ]]
then
    USE_DAEMON=false
fi

function error()
{
    echo "$*"
    exit 1
}

function skip()
{
    echo "$*"
    exit $SKIP
}

function start_phobosd()
{
    DAEMON_PID_FILEPATH=$PHOBOSD_PID phobosd $VERBOSE &> "$PHOBOSD_LOG" ||
        error "Failed to start phobosd"
}

function wait_kill_phobosd()
{
    local count=0

    while pgrep phobosd
    do
        sleep 0.1
        ((count++))
        if ((count > 50))
        then
            error "Phobosd not stopped after 5s"
        fi
    done
}

function stop_phobosd()
{
    kill $(pgrep phobosd)
    wait_kill_phobosd
}

function phobos_setup()
{
    sudo -u postgres phobos_db setup_db -p phobos || error "failed to setup db"
    phobos_db setup_tables
    HAVE_POSTGRES=y

    export PHOBOS_LRS_lock_file="$PHOBOSD_LOCK"
    export PHOBOS_LRS_server_socket="$PHOBOSD_SOCKET"
    export PHOBOS_LRS_grouping_on_dir=true
    rm -f "$PHOBOSD_LOCK"

    echo "Starting phobosd, log file: $PHOBOSD_LOG"
    start_phobosd

    for i in {0..2}
    do
        dirs+=($(mktemp -d))

        phobos dir add "${dirs[i]}"
        phobos dir format --fs posix --unlock "${dirs[i]}"
        phobos dir update --tags t$i "${dirs[i]}"
    done

    dirs+=($(mktemp -d))

    phobos dir add --library $LIBRARY_BIS "${dirs[3]}"
    phobos dir format --fs posix --library $LIBRARY_BIS --unlock "${dirs[3]}"

    echo '' >> /etc/phobos.conf
    echo '[profile "test_profile"]' >> /etc/phobos.conf
    echo 'layout = raid1' >> /etc/phobos.conf
    echo 'lyt-params = repl_count=3' >> /etc/phobos.conf
}

function phobos_teardown()
{
    if [ "$HAVE_POSTGRES" != "y" ]
    then
        return
    fi

    stop_phobosd
    phobos_db drop_tables
    sudo -u postgres phobos_db drop_db

    rm -rf "${dirs[@]}"
}

function lustre_is_mounted()
{
    mount -t lustre | grep "$LUSTRE_ROOT" > /dev/null
    return $?
}

# Run a function on the server
function frun_server()
{
    local func=$1

    if [ "$SERVERNAME" = $(hostname) ]
    then
        $func
        return
    fi

    ssh "$SERVERNAME" "
export PATH="$PATH:/usr/lib64/lustre/tests"
# XXX variables are not passed through ssh. Global variables and new functions
# must be added if necessary.
FSNAME=$FSNAME
$(declare -f error)
$(declare -f $func)
$func"
}

function lustre_server_setup()
{
    llmount.sh
    lctl set_param mdt.*.hsm_control=enabled
    lctl set_param mdt.*.hsm.max_requests=50

    lctl pool_new "${FSNAME}.test_pool" ||
        error "Failed to create pool 'test_pool'"
    lctl pool_add "${FSNAME}.test_pool" OST[0] ||
        error "Failed to add 'OST0' to 'test_pool'"
}

function lustre_client_setup()
{
    if [ "$SERVERNAME" = "$(hostname)" ]
    then
        return
    fi

    mkdir -p /mnt/lustre
    mount -t lustre "${SERVERNAME}@tcp:/${FSNAME}" /mnt/lustre
}

function lustre_setup()
{
    frun_server lustre_server_setup
    lustre_client_setup
}

function global_setup()
{
    # Add Lustre test binaries to PATH
    export PATH="$PATH:/usr/lib64/lustre/tests"

    if ! $QUICK
    then
        lustre_setup
    elif ! lustre_is_mounted
    then
        lustre_setup
    fi

    phobos_setup

    mkfifo -m 644 "$FIFO"
    touch "$EVENTS"
    touch "$PHOBOSD_LOG"

    if $USE_DAEMON
    then
        cp tests/lhsmtool_phobos@.service \
            /usr/lib/systemd/system/lhsmtool_phobos@.service
        sed -i "s|/usr/bin|$BUILD_DIR|" \
            /usr/lib/systemd/system/lhsmtool_phobos@.service
        cp tests/lhsmtool_phobos.sysconfig /etc/sysconfig/
    fi
}

function global_teardown()
{
    echo "Cleanup..."

    phobos_teardown
    if ! $QUICK
    then
        llmountcleanup.sh
    fi

    rm -f "$FIFO" "$EVENTS"

    if $USE_DAEMON
    then
        rm /etc/sysconfig/lhsmtool_phobos.sysconfig
        rm /usr/lib/systemd/system/lhsmtool_phobos@.service
    fi
}

function args_to_filename()
{
    local args=$1

    if [ -z "$args" ]
    then
        echo ""
    else
        # Replace space with '_'
        echo "_${args// /_}"
    fi
}

# Traps are a bit tricky. Since the exit status of the subshell running the test
# can be overwritten by a trapped function, we cannot simply trap any command we
# want to execute at the end of the test. Otherwise a test that fails may be
# interpreted as successful. To work around this issue, a global 'traps' array
# will keep track of which commands should be executed at the end of the test.
# They will be executed by 'at_exit' which is trapped in the same subshell that
# runs the test. The main process executing the whole test suite will only trap
# global_teardown.
function run_test()
{
    local test_name="$1"
    local test_func="test_$test_name"
    local tmp=$(mktemp)

    shift

    local args="$*"
    local log_file="$LOG_DIR/${test_name}$(args_to_filename "$args").log"

    (
     test_dir=$(mktemp -d -p "$LUSTRE_ROOT")
     trap_add "rm -r $test_dir"

     local begin=`date +%s.%N`
     (trap at_exit EXIT; $test_func "$args" &> "$log_file")
     local rc=$?
     local end=`date +%s.%N`

     echo "$end - $begin" | bc -l > "$tmp"
     exit $rc
    )
    local rc=$?
    local runtime=$(cat "$tmp")

    rm "$tmp"

    if [ ! -z "$args" ]
    then
        args=" $args"
    fi

    if [[ $rc == 0 ]]
    then
        printf ' \033[0;30;42m PASS   \033[0;0;0m %s%s (%s s)\n' \
            "$test_name" "$args" "$runtime"
    elif [[ $rc == $SKIP ]]
    then
        printf ' \033[0;30;47m SKIP   \033[0;0;0m %s%s (%s s)\n' \
            "$test_name" "$args" "$runtime"
    else
        printf ' \033[0;30;41m FAILED \033[0;0;0m %s%s (%s s)\n' \
                "$test_name" "$args" "$runtime"
        ((FAILURES++))
        echo "Log file: $log_file"
    fi
}

function randint()
{
    local min=$1
    local max=$2

    echo $(( $RANDOM % max + min ))
}

tests=()
test_args=()

function add_test()
{
    tests+=($1)
    shift
    test_args+=("$*")
}

function run_tests()
{
    echo ""
    echo "Starting tests. Log dir: $LOG_DIR"

    FAILURES=0
    if [ ! -z "$TESTS" ]
    then
        for t in $TESTS
        do
            run_test "$t"
        done
    else
        for i in $(seq 0 $((${#tests[@]} - 1)))
        do
            run_test "${tests[$i]}" "${test_args[$i]}"
        done
    fi

    echo ""
}

function create_file()
{
    local file="$1"

    touch "$file"
    dd if=/dev/urandom of="$file" bs=4096 count=$(randint 5 20)

    fid_nobrace "$file"
}

function add_event_watch()
{
    echo "Registering events from $FIFO in $EVENTS"
    truncate -s 0 "$EVENTS"
    (cat "$FIFO" > "$EVENTS") &
}

function wait_for_event()
{
    wait_for_event_fid "$1" "$2"
}

function wait_for_event_fid()
{
    local event="$1"
    local fid="$2"
    local count=0

    while ! grep -B 1 -a "$fid" "$EVENTS" | grep -a "$event"
    do
        sleep 0.1
        ((count++))
        if ((count > 50))
        then
            cat "$EVENTS"
            error "Event $event not found after 5s for $fid"
        fi
    done
}

function wait_for_log_event()
{
    local op="$1"
    local fid=$(fid_nobrace "$2")
    local value="$3"

    grep -B 1 -a "$op" "$EVENTS" | grep -a "$fid" | grep -a "$value" ||
        error "Log $op not found/incorrect"
}

function check_valid_restore()
{
    local orig="$1"
    local restored="$2"

    diff "$orig" "$restored" >/dev/null ||
        error "File $restored changed after restore"
}

function user_md_contains()
{
    local oid="$1"
    local key="$2"
    local value="$3"

    phobos -q getmd "$oid" | grep -Fe "$key" -e "$value"
}

function fid_nobrace()
{
    lfs path2fid "$1" | sed "s/\[\(.*\)\]/\1/"
}

function get_oid_from_path()
{
    echo "$FSNAME:$(fid_nobrace "$1")"
}

function get_file_user_md()
{
    phobos -q getmd "$(get_oid_from_path "$1")"
}

# Executes all the traps at the end of each test
function at_exit()
{
    local rc=$?

    if (( rc != 0 && rc != SKIP ))
    then
        echo "Cleanup test..."
    fi

    for (( i = 0; i < ${#traps[@]}; i++ ))
    do
        if (( rc != 0 && rc != SKIP ))
        then
            echo "${traps[i]}"
        fi
        ${traps[i]}
    done
    exit $rc
}

function trap_add()
{
    traps+=("$1")
}

__lhsmtool_phobos=$(PATH="$PWD:$PWD/build:$PATH" which lhsmtool_phobos)
function ct_phobos()
{
    "$__lhsmtool_phobos" "$@" &
    COPYTOOL_PID=$!
}

__hsm_import=$(PATH="$PWD:$PWD/build:$PATH" which hsm-import)
function hsm_import()
{
    "$__hsm_import" "$@"
}

__lhsm_phobos=$(PATH="$PWD:$PWD/build:$PATH" which lhsm-phobos)
function ct_recover()
{
    $VALGRIND "$__lhsm_phobos" "$@"
}

function kill_copytool()
{
    if ! $USE_DAEMON
    then
        kill $COPYTOOL_PID || error "Copytool process was not running"
        wait $COPYTOOL_PID
    else
        systemctl stop lhsmtool_phobos@mnt-lustre
    fi

    COPYTOOL_PID=0
}

function wait_for_copytool()
{
    local count=0

    while ! pgrep lhsmtool_phobos
    do
        sleep 0.1
        ((count++))
        if ((count > 50))
        then
            error "Copytool daemon not started after 5s"
        fi
    done
}

function start_copytool()
{
    if ! $USE_DAEMON
    then
        ct_phobos "$@" "$VERBOSE"   \
            --default-family dir    \
            --event-fifo "$FIFO"    \
            "$LUSTRE_ROOT"
        wait_for_copytool
    else
        systemctl daemon-reload
        systemctl start lhsmtool_phobos@mnt-lustre

        wait_for_copytool
        COPYTOOL_PID=$(pgrep lhsmtool_phobos)
    fi

    trap_add kill_copytool
}

function get_xattr_value()
{
    local file="$1"
    local key="$2"

    getfattr --absolute-names -n "trusted.$key" "$file" |
        grep -v "file:" |
        sed "s/trusted.$key=\"\(.*\)\"$/\1/"
}

trap global_teardown EXIT
global_setup

###########
## Tests ##
###########

function invalid_file_attr()
{
    local file="$1"
    local expected="$2"

    error -e "Invalid user_md for $file:\n" \
             "got: $(get_file_user_md "$file")\n" \
             "expected: $expected"
}

function check_file_attrs()
{
    local file="$1"
    local oid="$(get_oid_from_path "$file")"
    local username="$(id -un)"

    user_md_contains "$oid" "username" "$username" ||
        invalid_file_attr "$file" "$username"

    user_md_contains "$oid" "fullpath" "$file" ||
        invalid_file_attr "$file" "$file"
}

function test_no_daemon()
{
    local file="$test_dir/file"

    create_file "$file"

    add_event_watch
    start_copytool

    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    trap_add "start_phobosd"
    stop_phobosd

    lfs hsm_release "$file"
    # This request will fail because phobosd is not here but the copytool should
    # stay up.
    lfs hsm_restore "$file"
    wait_for_event RESTORE_ERROR "$file"

    ps -p $COPYTOOL_PID ||
        error "Copytool crashed in the absence of phobosd"
}
add_test no_daemon

function test_archive_release_restore()
{
    local file="$test_dir/file"
    local copy="$test_dir/copy"

    create_file "$file"

    local defaultstripe=$(lfs getstripe -cSp "$file")

    lfs migrate -c 2 -S 4096K "$file" ||
        error "Could not migrate '$file'"
    cp "$file" "$copy"

    local filesize=$(stat -c "%s" "$file")

    add_event_watch
    start_copytool

    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"
    wait_for_log_event "phobos_put" "$file" "$filesize"

    check_file_attrs "$file"

    lfs hsm_release "$file"

    lfs hsm_restore "$file"
    wait_for_event RESTORE_FINISH "$file"
    wait_for_log_event "phobos_get" "$file" "$filesize"

    check_valid_restore "$copy" "$file"

    local newstripe=$(lfs getstripe -cSp "$file")

    if [[ $defaultstripe != $newstripe ]]
    then
        error "Stripping not set to default after restore: " \
              "$defaultstripe != $newstripe"
    fi
}
add_test archive_release_restore

function test_hsm_remove()
{
    local file="$test_dir/file"
    local copy="$test_dir/copy"
    local count
    local fid
    local oid

    fid=$(create_file "$file")
    oid="${FSNAME}:${fid}"

    add_event_watch
    start_copytool

    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    count=$(phobos object list "$oid" | wc -l)
    (( count == 0 )) &&
        error "Object '$oid' not alive after before HSM Remove"

    lfs hsm_remove "$file"
    wait_for_event REMOVE_FINISH "$file"

    count=$(phobos object list "$oid" | wc -l)
    (( count != 0 )) &&
        error "Object '$oid' still alive after HSM Remove"

    return 0
}
add_test hsm_remove

function test_archive_release_restore_with_lov()
{
    local file="$test_dir/file"

    if ! ct_phobos --help | grep restore-lov
    then
        skip "Option '--restore-lov' required for this test"
    fi

    create_file "$file"
    lfs migrate -c 2 -S 4096K "$file" ||
        error "Could not migrate '$file'"

    local oldstripe=$(lfs getstripe -cSp "$file")

    add_event_watch
    start_copytool --restore-lov

    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    lfs hsm_release "$file"

    lfs hsm_restore "$file"
    wait_for_event RESTORE_FINISH "$file"

    local newstripe=$(lfs getstripe -cSp "$file")

    if [[ $oldstripe != $newstripe ]]
    then
        error "Stripping changed after restore: $oldstripe != $newstripe"
    fi
}
add_test archive_release_restore_with_lov

function invalid_layout_error()
{
    local file="$1"

    error -e "Invalid user_md for $file:\n" \
             "got: $(get_file_user_md "$file")\n" \
             "expected: $(lfs getstripe -cSLp "$file")"
}

function check_layout()
{
    local file="$1"
    local oid="$(get_oid_from_path "$file")"

    user_md_contains "$oid" "layout" \
        "stripe_count=$(lfs getstripe -c "$file")" ||
        invalid_layout_error "$file"

    user_md_contains "$oid" "layout" \
        "stripe_size=$(lfs getstripe -S "$file")" ||
        invalid_layout_error "$file"

    user_md_contains "$oid" "layout" \
        "pattern=$(lfs getstripe -L "$file")" ||
        invalid_layout_error "$file"

    if [[ $(lfs getstripe -p "$file") != "" ]]
    then
        user_md_contains "$oid" "layout" \
            "pool_name=$(lfs getstripe -p "$file")" ||
            invalid_layout_error "$file"
    fi
}

function test_layout_in_user_md()
{
    local file="$test_dir/file"
    local pool=${1:-""}

    create_file "$file"

    add_event_watch
    start_copytool

    lfs migrate -p "$pool" "$file" ||
        error "Could not migrate '$file' to '$pool'"

    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    check_layout "$file"
}
add_test layout_in_user_md test_pool
add_test layout_in_user_md

function invalid_component_error()
{
    local file="$1"
    local id="$2"

    error -e "Invalid user_md for $file in component $id:\n" \
             "got: $(get_file_user_md "$file")\n" \
             "expected: $(lfs getstripe --component-id="$id" -cSLp "$file")"
}

function check_layout_component()
{
    local file="$1"
    local oid="$(get_oid_from_path "$file")"
    local id="$2"

    user_md_contains "$oid" "layout_comp$id" \
        "stripe_count=$(lfs getstripe --component-id="$id" -c "$file")" ||
        invalid_component_error "$file" "$id"

    user_md_contains "$oid" "layout_comp$id" \
        "stripe_size=$(lfs getstripe --component-id="$id" -S "$file")" ||
        invalid_component_error "$file" "$id"

    user_md_contains "$oid" "layout_comp$id" \
        "pattern=$(lfs getstripe --component-id="$id" -L "$file")" ||
        invalid_component_error "$file" "$id"

    if [[ $(lfs getstripe -p "$file") != "" ]]
    then
        user_md_contains "$oid" "layout_comp$id" \
            "pool_name=$(lfs getstripe --component-id="$id" -p "$file")" ||
            invalid_component_error "$file" "$id"
    fi

    local comp_start=$(lfs getstripe --component-id="$id" \
                       --component-start "$file")
    local comp_end=$(lfs getstripe --component-id="$id" --component-end "$file")

    user_md_contains "$oid" "layout_comp$id" \
        "extent_start=$comp_start" ||
        invalid_component_error "$file" "$id"

    user_md_contains "$oid" "layout_comp$id" \
        "extent_end=$comp_end" ||
        invalid_component_error "$file" "$id"
}

function check_layout_pfl()
{
    local file="$1"
    local oid="$(get_oid_from_path "$file")"

    for i in $(seq $(lfs getstripe --component-count "$file"))
    do
        user_md_contains "$oid" "layout_comp$i" "stripe_count" ||
            error "'layout_comp$i' not found in user_md of '$oid'"

        check_layout_component "$file" $i
    done
}

function test_layout_pfl_in_user_md()
{
    local file="$test_dir/file"

    create_file "$file"

    add_event_watch
    start_copytool

    lfs migrate \
        -E   1M -c  1 -S 256k -p test_pool \
        -E 512M -c  2 -S 512k -p "" \
        -E  -1  -c -1 -S 1024k \
        "$file" || error "Could not migrate '$file'"

    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    check_layout_pfl "$file"
}
add_test layout_pfl_in_user_md

function test_hints_fuid_xattr()
{
    local file="$test_dir/file"
    local fid=$(create_file "$file")

    add_event_watch
    start_copytool

    lfs hsm_archive --data "hsm_fuid=$file" "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    local fuid=$(get_xattr_value "$file" hsm_fuid)

    if [[ $fuid = $file ]]
    then
        error "hsm_fuid hint was not ignored during archive"
    elif [[ $fuid != "$(get_oid_from_path "$file")" ]]
    then
        error "xattr trusted.hsm_fuid should be " \
              "'$(get_oid_from_path "$file")', not '$fuid'."
    fi

    if [[ $(phobos object list "$file" | wc -l) > 0 ]]
    then
        error "File '$file' was stored in phobos as '$file', hsm_fuid hint" \
              "was not ignored. It should have been '$fuid'."
    fi

    lfs hsm_release "$file"

    lfs hsm_restore --data "hsm_fuid=$file" "$file"
    # Restore should succeed as it ignores this hint
    wait_for_event RESTORE_FINISH "$file"
}
add_test hints_fuid_xattr

function test_hsm_import()
{
    local file="$test_dir/file"
    local fid=$(create_file "$file")
    local stat_file=$(mktemp)

    add_event_watch
    start_copytool

    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    hsm_import -s "$stat_file" -p "${file}"  --stat
    local newfid=$(hsm_import -s "$stat_file" -p "${file}2" --undelete)

    lfs hsm_restore "${file}2"
    wait_for_event RESTORE_FINISH "${file}2"

    rm "${file}" "${file}2"

    # the files are now removed, we can't use the xattr to get the object ID
    lfs hsm_remove --mntpath "$LUSTRE_ROOT" "$newfid"
    wait_for_event_fid REMOVE_ERROR "$newfid"

    if [[ $(phobos object list "lustre:$fid" | wc -l) == 0 ]]
    then
        error "Removing from archive a removed file should fail"
    fi

    lfs hsm_remove --mntpath "$LUSTRE_ROOT" \
        --data "hsm_fuid=lustre:$fid" "$newfid"
    wait_for_event_fid REMOVE_FINISH "$newfid"

    if [[ $(phobos object list "lustre:$fid" | wc -l) != 0 ]]
    then
        error "Removing from archive a removed file with hint should succeed"
    fi
}
add_test hsm_import

function test_fuid_xattr()
{
    local file="$test_dir/file"
    local attr=test_xattr
    local arg=${1:--x}

    if $USE_DAEMON
    then
        skip "Cannot be tested with lhsmtool_phobos as a systemd service"
    fi

    add_event_watch
    start_copytool "$arg" "trusted.$attr"

    create_file "$file"

    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    get_xattr_value "$file" "$attr" | grep -F "$(get_oid_from_path "$file")" ||
        error "Object ID should be stored in 'trusted.$attr'"
}
add_test fuid_xattr --fuid-xattr
add_test fuid_xattr -x

function test_phobos_profile()
{
    local file="$test_dir/file"

    create_file "$file"

    local oid=$(get_oid_from_path "$file")

    add_event_watch
    start_copytool

    lfs hsm_archive --data "profile=test_profile" "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    local repl_count=$(phobos extent list -o ext_count "$oid")
    if [[ $repl_count != 3 ]]
    then
        error "Invalid repl_count for profile 'test_profile'." \
              "Expected '3', got '$repl_count'"
    fi
}
add_test phobos_profile

function test_phobos_grouping()
{
    local file="$test_dir/file"

    create_file "$file"

    local oid=$(get_oid_from_path "$file")

    add_event_watch
    start_copytool

    lfs hsm_archive --data "grouping=test_grouping" "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    local grouping=$(phobos object list -o grouping "$oid")
    if [[ "$grouping" != "test_grouping" ]]
    then
        error "Invalid grouping for '$oid'." \
              "Expected 'test_grouping', got '$grouping'"
    fi
    phobos dir list -o groupings | grep "test_grouping" ||
        error "Invalid grouping for '$oid'"
}
add_test phobos_grouping

# XXX /!\ unfortunatly, valgrind returns the exit code of the process if its
# exit status is non zero. Which means that we cannot easily automate memory
# testing for this test. Currently, this test will pass even if valgrind detects
# errors. Therefore, one should check the logs of this test when using valgrind.
function test_invalid_archive_id()
{
    local arg=${1:--1}
    local ERANGE=34
    local EINVAL=22
    local rc

    # the copytool startup (dynamic linking + phobos_init + DB connection)
    # exceeds 1s under valgrind
    timeout --preserve-status 10 \
        $VALGRIND "$__lhsmtool_phobos" -A 1 -A "$arg" "$LUSTRE_ROOT"
    rc=$?
    echo $rc
    (( rc == ERANGE || rc == EINVAL )) &&
        exit 0
}
add_test invalid_archive_id -1
add_test invalid_archive_id invalid
add_test invalid_archive_id 2147483648 # INT_MAX + 1

function test_all_archive_ids()
{
    local file="$test_dir/file"
    local copy="$test_dir/copy"

    create_file "$file"

    local defaultstripe=$(lfs getstripe -cSp "$file")

    lfs migrate -c 2 -S 4096K "$file" ||
        error "Could not migrate '$file'"

    add_event_watch
    start_copytool -A 0

    lfs hsm_archive --archive 17 "$file"
    wait_for_event ARCHIVE_FINISH "$file"
}
add_test all_archive_ids

function test_rpm()
{
    cd build

    meson compile rpm
}
add_test rpm

function test_tag_hint()
{
    local file="$test_dir/file"

    create_file "$file"

    add_event_watch
    start_copytool

    # Lock the directory with tag t0
    phobos dir lock "${dirs[0]}"
    trap_add "phobos dir unlock ${dirs[0]}"

    local phobosd_pid=$(pgrep phobosd)
    stop_phobosd
    tail --pid $phobosd_pid -f /dev/null
    start_phobosd

    lfs hsm_archive --data "tag=t0" "$file"

    # The archive should fail since no unlocked directory has the tag t0
    wait_for_event ARCHIVE_ERROR "$file"
}
add_test tag_hint

function test_invalid_tag_hint()
{
    local file="$test_dir/file"

    create_file "$file"

    add_event_watch
    start_copytool

    lfs hsm_archive --data "tag=t0,tag=invalid" "$file"

    # The archive should fail since no directory has the tag invalid
    wait_for_event ARCHIVE_ERROR "$file"
}
add_test invalid_tag_hint

function test_copy_name_archive_restore()
{
    local file="$test_dir/file"
    local copy_file="$test_dir/copy"

    create_file "$file"
    cp "$file" "$copy_file"
    local oid=$(get_oid_from_path "$file")

    add_event_watch
    start_copytool

    lfs hsm_archive --data "copy_name=test_copy" "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    local copy=$(phobos copy list -o copy_name "$oid")
    if [[ "$copy" != "test_copy" ]]
    then
        error "Invalid copy_name for '$oid'." \
              "Expected 'test_copy', got '$copy'"
    fi

    lfs hsm_release "$file"

    lfs hsm_restore --data "copy_name=toto" "$file"
    wait_for_event RESTORE_ERROR "$file"

    lfs hsm_restore --data "copy_name=test_copy" "$file"
    wait_for_event RESTORE_FINISH "$file"
    wait_for_log_event "phobos_get" "$file" "rc=0"

    check_valid_restore "$copy_file" "$file"
}
add_test copy_name_archive_restore

function test_wrong_default_library()
{
    local file="$test_dir/file"

    create_file "$file"

    add_event_watch
    start_copytool --default-library toto
    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_ERROR "$file"
}
add_test wrong_default_library

function test_default_library()
{
    local file="$test_dir/file"

    create_file "$file"

    add_event_watch
    start_copytool --default-library "$LIBRARY_BIS"
    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    phobos extent list -o media_library "$(get_oid_from_path "$file")" |
        grep "$LIBRARY_BIS"
}
add_test default_library

function test_hint_library()
{
    local file="$test_dir/file"

    create_file "$file"

    add_event_watch
    start_copytool --default-library "blob"

    lfs hsm_archive --data "library=toto" "$file"
    wait_for_event ARCHIVE_ERROR "$file"

    lfs hsm_archive --data "library=$LIBRARY_BIS" "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    phobos extent list -o media_library "$(get_oid_from_path "$file")" |
        grep "$LIBRARY_BIS"
}
add_test hint_library

function test_start_ping_lrs()
{
    stop_phobosd
    $VALGRIND "$__lhsmtool_phobos" "$VERBOSE" "$LUSTRE_ROOT" &&
        error "Copytool should have failed to start"

    start_phobosd
    start_copytool
}
add_test start_ping_lrs

function check_ping_count()
{
    local expected=$1
    local count

    count=$(grep -ac "Try to ping phobosd" "$EVENTS")
    [[ $count -eq $expected ]] ||
        error "Unexpected ping count (got: $count, expected: $expected)"
}

function test_ping_interval()
{
    local file1="$test_dir/file1"
    local file2="$test_dir/file2"
    local file3="$test_dir/file3"

    create_file "$file1"
    create_file "$file2"
    create_file "$file3"

    add_event_watch
    start_copytool --ping-interval 2

    lfs hsm_archive "$file1"
    wait_for_event ARCHIVE_FINISH "$file1"
    check_ping_count 0

    lfs hsm_archive "$file2"
    wait_for_event ARCHIVE_FINISH "$file2"
    check_ping_count 1

    lfs hsm_archive "$file3"
    wait_for_event ARCHIVE_FINISH "$file3"
    check_ping_count 1
}
add_test ping_interval

function test_ping_error()
{
    local file="$test_dir/file"

    create_file "$file"

    add_event_watch
    start_copytool --ping-interval 1

    stop_phobosd
    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_ERROR "$file"
    ! grep -B 1 -a "phobos_put" "$EVENTS" | grep -a "$(fid_nobrace "$file")" ||
        error "Unexpected phobos_put log event"
    check_ping_count 1

    start_phobosd
    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"
    check_ping_count 2
}
add_test ping_error

function test_recover()
{
    local file1="$test_dir/file1"
    local file2="$test_dir/file2"
    local file3="$test_dir/file3"
    local file4="$test_dir/file4"
    local fid1=$(create_file "$file1")
    local fid2=$(create_file "$file2")
    local fid3=$(create_file "$file3")
    local fid4=$(create_file "$file4")

    local file7="$test_dir/file7"
    local fid7=$(create_file "$file7")

    local dir5="$test_dir/dir5"
    mkdir "$dir5"
    local file5="$test_dir/dir5/file5"
    local fid5=$(create_file "$file5")

    local dir6="$test_dir/dir6"
    mkdir "$dir6"
    local file6="$test_dir/dir6/file6"
    local fid6=$(create_file "$file6")

    local orig_hash=$(sha256sum < "$file1" | awk '{print $1}')

    groupadd tasty
    groupadd tacos
    useradd -g tasty -MN crousty
    trap_add "userdel crousty"
    trap_add "groupdel tasty"

    chown crousty "$file2"
    chown crousty "$file6"
    chgrp tasty "$dir5"
    chgrp tacos "$dir6"

    add_event_watch
    start_copytool

    for file in "$file1" "$file2" "$file3" "$file4" "$file5" "$file6" "$file7"; do
        lfs hsm_archive "$file"
        wait_for_event ARCHIVE_FINISH "$file"
        rm "$file"
    done

    # Basic recover
    ct_recover "$test_dir" "$fid1" ||
        error "Recovering should have succeeded for '$file1'"
    ls -g "$file1" | grep "root" ||
        error "'$file1' group should not have been changed"
    get_xattr_value "$file1" hsm_fuid | grep -F "${FSNAME}:${fid1}" ||
        error "'$file1' object id should be stored in 'trusted.hsm_fuid'"
    rest_hash=$(sha256sum < "$file1" | awk '{print $1}')
    if [[ "$orig_hash" != "$rest_hash" ]]; then
        error "Recovering should have retrieved identical data for '$file1'"
    fi

    # Recover with a custom fuid xattr name
    ct_recover -x trusted.test_xattr "$test_dir" "$fid7" ||
        error "Recovering should have succeeded for '$file7'"
    get_xattr_value "$file7" test_xattr | grep -F "${FSNAME}:${fid7}" ||
        error "'$file7' object id should be stored in 'trusted.test_xattr'"

    # Recover with new group
    ct_recover -g tasty "$test_dir" "$fid2" ||
        error "Recovering should have succeeded for '$file2'"
    ls -g "$file2" | grep "tasty" ||
        error "'$file2' group should have been changed"
    ls -o "$file2" | grep "crousty" ||
        error "'$file2' user should have been correctly retrieved"

    # Recover with invalid new group, fallback to parent group
    ct_recover -g crousty "$test_dir" "$fid5" ||
        error "Recovering should have succeeded for '$file5'"
    ls -g "$file5" | grep "tasty" ||
        error "'$file5' group should have been changed"

    # Recover with invalid new group and no parent directory, fallback to
    # the primary group of the file owner
    rmdir "$dir6"
    ct_recover -g crousty "$test_dir" "$fid6" ||
        error "Recovering should have succeeded for '$file6'"
    ls -g "$file6" | grep "tasty" ||
        error "'$file6' group should be the primary group of its owner"

    # Recover with new path
    ct_recover -p "$test_dir/newfile" "$test_dir" "$fid3" ||
        error "Recovering should have succeeded for '$file3'"
    ls "$file3" &&
        error "'$file3' recovering should have changed its path"
    ls -g "$test_dir/newfile" | grep "root" ||
        error "'$file3' group should not have been changed"

    # Recover with new user
    ct_recover -u crousty "$test_dir" "$fid4" ||
        error "Recovering should have succeeded for '$file4'"
    ls -o "$file4" | grep "crousty" ||
        error "'$file4' user should have been changed"
}
add_test recover

function test_bad_recover()
{
    local file1="$test_dir/file1"
    local fid1=$(create_file "$file1")

    add_event_watch
    start_copytool

    lfs hsm_archive "$file1"
    wait_for_event ARCHIVE_FINISH "$file1"

    ct_recover "$test_dir" "$fid1" &&
        error "Recovering should fail because file still exists"

    rm "$file1"

    # Path points to an existing file
    echo "==== TEST 1 ===="
    touch "$file1"
    ct_recover "$test_dir" "$fid1" &&
        error "Recovering should fail because path already exists"

    echo "==== TEST 2 ===="
    touch "$test_dir/newfile"
    ct_recover -p "$test_dir/newfile" "$test_dir" "$fid1" &&
        error "Recovering should fail because (new)path already exists"

    return 0
}
add_test bad_recover

function test_recover_and_undelete()
{
    local file="$test_dir/file"
    local fid=$(create_file "$file")
    local oid="${FSNAME}:${fid}"

    add_event_watch
    start_copytool

    lfs hsm_archive "$file"
    wait_for_event ARCHIVE_FINISH "$file"

    lfs hsm_remove "$file"
    wait_for_event REMOVE_FINISH "$file"

    phobos object list --deprecated-only | grep "$oid" ||
        error "Object should be deprecated after deletion"

    # hsm_remove does not unlink the file, remove it explicitly
    rm "$file"

    ct_recover "$test_dir" "$fid" ||
        error "Recovering should have succeeded for '$file'"

    phobos object list | grep "$oid" ||
        error "Object should be alive again after recover"
}
add_test recover_and_undelete

## need to add some tests:
## - check dry-run behavior

run_tests

exit $FAILURES
