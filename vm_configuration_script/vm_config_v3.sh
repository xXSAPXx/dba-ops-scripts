#!/bin/bash
set -uo pipefail


# Colors for output:
GREEN="\e[32m"
LGREEN="\e[92m"
BLUE="\e[34m"
CYAN="\e[36m"
LBLUE="\e[94m"
RED="\e[31m"
YELLOW="\e[33m"
RESET="\e[0m"

# List of DNF Packages to check for and then install:
package_list=("htop" "btop" "iotop" "sysstat" "lsof" "curl" "bind-utils" "iproute" "iperf3" "telnet" "tcpdump" "traceroute" "vim-enhanced" "bat" "bash-completion" "tmux" "zstd" "chrony" "audit" "python3-dnf-plugin-versionlock" "policycoreutils-python-utils")

# HOW TO ADD A NEW SETTING:
#   1. Write 2 functions: <name>_check (changes nothing) and <name>_config (fixes it), then add them to the 2 lists below.
#   2. Return 0 = OK, return 1 = NOT OK. The summary counts the functions that return 1 and the script exits with 1.
#   3. If bash can NOT choose the value safely: call manual_step "what the DBA must do" -- It is printed at the end of the run.
#   4. A setting that ONLY the DBA can fix needs just a <name>_check in (func_list_dba_checks) -- It runs in both modes.
#   5. For settings that depend on the database use: $DB_TYPE / $SERVICE_NAME / $DATA_DIR

# List of functions for system checks and system configurations to be performed:
func_list_sys_checks=("bash_profile_check" "bash_history_check" "time_format_check" "time_sync_check" "swappiness_check" "dnf_check" "dnf_automatic_check" "db_version_lock_check" "selinux_check" "thp_mhp_check" "network_performance_check" "kernel_io_check" "vm_memory_check" "udev_rules_check" "sar_check" "journald_check" "ssh_timeout_check" "audit_check" "db_mount_check" "db_limits_check" "db_oom_check" "jemalloc_check")
func_list_sys_config=("bash_profile_config" "bash_history_config" "time_format_config" "time_sync_config" "swappiness_config" "dnf_config" "dnf_automatic_config" "db_version_lock_config" "selinux_config" "thp_mhp_config" "network_performance_config" "kernel_io_config" "vm_memory_config" "udev_rules_config" "sar_config" "journald_config" "ssh_timeout_config" "audit_config" "db_mount_config" "db_limits_config" "db_oom_config" "jemalloc_config")

# List of checks for settings that the script does NOT change (The DBA has to decide):
func_list_dba_checks=("data_disk_check" "overcommit_check" "swap_check" "numa_check" "tuned_check" "percona_telemetry_check")

# Filled during the run and printed in the summary:
MANUAL_STEPS=()
NOT_OK_FUNCS=()

# Filled from the arguments:
DB_TYPE=""         # mysql / postgresql
DATA_DIR=""        # Default: /var/lib/mysql or /var/lib/pgsql
SERVICE_NAME=""    # Found by set_db_variables



# Function to display help:
function show_help() {
    echo "===================================================================================================================="
    echo
    echo -e "${GREEN}Possible Options For Execution:${RESET} 🔧"
    echo
    echo -e "  ${CYAN}--report${RESET}                                  | Show VM details / Check installed packages / Check for OS Updates."
    echo -e "  ${CYAN}--fix${RESET}                                     | Configure DNF / Check if required packages and repositories are installed - if not, install them."
    echo -e "  ${CYAN}--mysql_versions${RESET}                          | Show the available MySQL (Percona 8.4) versions and the install commands. (adds the repository)"
    echo -e "  ${CYAN}--postgresql_versions${RESET}                     | Show the available PostgreSQL (16 / 17 / 18) versions and the install commands. (adds the repository)"
    echo -e "  ${CYAN}--system_report --db mysql|postgresql${RESET}     | Show VM System Configuration -- Prompt / History / Time / etc... (changes nothing)"
    echo -e "  ${CYAN}--system_configure --db mysql|postgresql${RESET}  | Configure Prompt / History / Time / etc..."
    echo -e "  ${CYAN}--update${RESET}                                  | Check If System Packages are updated - if not, update the system. (NOT the DB packages)"
    echo -e "  ${CYAN}--help${RESET}                                    | Display this help message."
    echo
    echo -e "  ${CYAN}--data_dir PATH${RESET}                           | Only for a custom data folder - Default: /var/lib/mysql or /var/lib/pgsql --- Example: --system_configure --db mysql --data_dir /data/mysql"
    echo
    echo -e "${GREEN}Order on a new VM:${RESET} mount the data disk --> --fix --> --mysql_versions / --postgresql_versions --> install the DB --> --system_configure --> --update --> reboot --> --system_report"
    echo
    echo "===================================================================================================================="

}



########################################################## HELPER FUNCTIONS ##########################################################
########################################################## HELPER FUNCTIONS ##########################################################
# Function to remember a step that the DBA must do by hand (printed in the summary):
function manual_step() {
    local step
    for step in "${MANUAL_STEPS[@]}"; do
        [[ "$step" == "$1" ]] && return 0
    done
    MANUAL_STEPS+=("$1")
}


# Function to print what is not OK and what the DBA must do by hand. Returns 1 if something is not OK:
function print_summary() {
    local item
    echo
    echo -e "_________________________________________________________________________________"
    echo

    if [[ ${#MANUAL_STEPS[@]} -gt 0 ]]; then
        echo -e "${LBLUE}DBA TO DO (the script does NOT do these):${RESET}"
        for item in "${MANUAL_STEPS[@]}"; do
            echo
            echo -e "⛔  ${YELLOW}${item}${RESET}"
        done
        echo
    fi

    if [[ ${#NOT_OK_FUNCS[@]} -gt 0 ]]; then
        echo -e "❌  ${RED}Not OK: ${#NOT_OK_FUNCS[@]} (see the ❌ lines above)${RESET}"
        echo
        return 1
    fi

    echo -e "✅  ${GREEN}No failed functions.${RESET}"
    echo
    return 0
}


# Function to stop if the user is not root:
function require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo
        echo -e "❌  ${RED}Must Be ROOT to $1!${RESET}"
        echo
        return 1
    fi
}


# Function to set the variables that depend on the database (--db):
function set_db_variables() {
    local units unit state

    if [[ "$DB_TYPE" == "mysql" ]]; then
        SERVICE_NAME="mysqld"
        DATA_DIR="${DATA_DIR:-/var/lib/mysql}"
        return
    fi

    DATA_DIR="${DATA_DIR:-/var/lib/pgsql}"

    # The PostgreSQL service has the version in its name (postgresql-17). With more than one: take the running one, then the enabled one:
    units=$(systemctl list-unit-files --type=service --no-legend 'postgresql*' 2>/dev/null | awk '{print $1}' | grep -E '^postgresql(-[0-9]+)?\.service$')
    if [[ $(grep -c . <<< "$units") -gt 1 ]]; then
        for state in is-active is-enabled; do
            for unit in $units; do
                if systemctl "$state" "$unit" &>/dev/null; then
                    SERVICE_NAME="${unit%.service}"
                    manual_step "More than one PostgreSQL service is installed. The script used only: ${SERVICE_NAME}"
                    return
                fi
            done
        done
        manual_step "More than one PostgreSQL service is installed and none is running or enabled. Enable the right one, then run the script again."
        return
    fi
    SERVICE_NAME="${units%.service}"
}


# Function to check if the DB service is installed (running or stopped):
function db_service_found() {
    [[ -n "$SERVICE_NAME" ]] && systemctl cat "$SERVICE_NAME" &>/dev/null
}


# Function to print the message for a missing DB service. $1 = the setting:
function db_service_missing() {
    echo
    echo -e "❌  ${RED}($1) No $DB_TYPE service found.${RESET}"
    manual_step "Install $DB_TYPE, then run --system_configure again (version lock / data disk protection / OS limits / OOM / memory allocator need the service)."
}


# Function to print a big warning. $1 = the text:
function print_warning() {
    echo -e "⛔  ${YELLOW}====================================================================${RESET}"
    echo -e "⛔  ${YELLOW}WARNING: $1${RESET}"
    echo -e "⛔  ${YELLOW}====================================================================${RESET}"
}


# Function to warn at the start if the DB is not installed. Returns 1 if it is not:
function db_not_installed_warning() {
    db_service_found && return 0

    print_warning "NO ${DB_TYPE} SERVICE FOUND ON THIS VM!"
    echo -e "╰┈➤   ${YELLOW}Skipped without the DB: version lock / data disk protection / OS limits / OOM protection / memory allocator${RESET}"
    if [[ "$DB_TYPE" == "postgresql" ]]; then
        echo -e "╰┈➤   ${YELLOW}(Also when more than one PostgreSQL version is installed and none is running or enabled)${RESET}"
    fi
    echo -e "╰┈➤   ${YELLOW}Better: install the DB first (see --${DB_TYPE}_versions), then run this again.${RESET}"
    echo
    return 1
}


# Function to warn at the start if the DB data is not on its own disk. Returns 1 if it is not:
function data_disk_warning() {
    data_dir_is_mounted && return 0

    print_warning "$DATA_DIR IS NOT ON A SEPARATE DISK!"
    echo -e "╰┈➤   ${YELLOW}Skipped without the data disk: disk tuning / data disk protection${RESET}"
    if [[ -n "$(ls -A "$DATA_DIR" 2>/dev/null)" ]]; then
        echo -e "╰┈➤   ${YELLOW}$DATA_DIR already has files on the OS disk. Stop the DB and copy them to the new disk, or they are hidden after the mount.${RESET}"
    fi
    echo -e "╰┈➤   ${YELLOW}Better: mount the data disk first, then run this again. (Is the data in another folder? Use --data_dir PATH)${RESET}"
    echo
    return 1
}


# Function to ask before the script continues after a warning (no answer = stop):
function ask_to_continue() {
    local answer=""

    read -r -p "╰┈➤   Continue anyway? (Y/N): " answer
    echo
    if [[ ! "$answer" =~ ^[Yy]$ ]]; then
        echo
        echo -e "╰┈➤   ${YELLOW}Stopped. Nothing was changed.${RESET}"
        echo
        return 1
    fi
}


# Function to tell the DBA to put the data on its own disk (the same text everywhere = printed once):
function data_disk_manual_step() {
    manual_step "Put $DATA_DIR on its own disk: XFS / mounted by UUID in /etc/fstab / noatime. (Is the data in another folder? Use --data_dir PATH)
      Then run --system_configure again: it tunes the disk and stops the DB from starting without it."
}


# Function to get the PID of the running DB (0 = not running):
function db_pid() {
    local pid
    pid=$(systemctl show "$SERVICE_NAME" -p MainPID --value 2>/dev/null)
    echo "${pid:-0}"
}


# Function to list the installed DB packages (with the backup tool: pgBackRest needs the same version on every server that shares a repository):
function installed_db_packages() {
    rpm -qa --queryformat '%{NAME}\n' | grep -E '^(percona-(server|icu|xtrabackup|postgresql)|mysql-(community|server)|mysql[0-9.]+-server|mariadb|postgresql[0-9]*(-|$)|pgbackrest$)' | sort -u
}


# Function to print kB as GB with one decimal:
function kb_to_gb() {
    awk -v kb="$1" 'BEGIN {printf "%.1f", kb / 1048576}'
}


# Function to check that all values in a sysctl file are live in the kernel:
function sysctl_file_is_live() {
    local file="$1" key value live count=0 result=0

    [[ -f "$file" ]] || return 1

    while IFS='=' read -r key value; do
        key="${key//[[:space:]]/}"
        [[ -z "$key" || "$key" == \#* ]] && continue
        count=$((count + 1))
        # Remove a comment after the value, then make tabs and spaces the same:
        value=$(awk '{$1=$1; print}' <<< "${value%%#*}")
        live=$(sysctl -n "$key" 2>/dev/null | awk '{$1=$1; print}')
        if [[ "$live" != "$value" ]]; then
            echo
            echo -e "╰┈➤   ⛔  ${YELLOW}$key is '${live}' but $file says '${value}'${RESET}"
            result=1
        fi
    done < "$file"

    # An empty file is not a configuration:
    [[ $count -gt 0 && $result -eq 0 ]]
}


# Function to apply a sysctl file and confirm the values in the kernel:
function sysctl_file_apply() {
    sysctl -p "$1" &>/dev/null
    sysctl_file_is_live "$1"
}


# Function to list the disks under a path (works with partitions and LVM):
function disks_under_path() {
    local source
    source=$(findmnt -n -o SOURCE -T "$1" 2>/dev/null | head -1)
    source="${source%%\[*}"
    [[ -b "$source" ]] || return 1
    lsblk -s -r -n -o NAME,TYPE "$source" 2>/dev/null | awk '$2 == "disk" {print $1}' | sort -u
}


# Function to get the serial of a disk:
function disk_serial() {
    udevadm info --query=property --name="/dev/$1" 2>/dev/null | awk -F= '$1 == "ID_SERIAL_SHORT" {print $2}'
}


# Function to list the DB data disks (never the OS disk):
function db_data_disks() {
    local disks root_disks disk path

    root_disks=$(disks_under_path /)
    disks=$(disks_under_path "$DATA_DIR")

    # Not mounted yet: look for a disk with the DB name as serial (GCP: the device name of the disk)
    if [[ -z "$disks" || "$disks" == "$root_disks" ]]; then
        disks=""
        for path in /sys/block/sd* /sys/block/nvme*; do
            [[ -e "$path" ]] || continue
            disk=$(basename "$path")
            [[ "$(disk_serial "$disk")" == "$DB_TYPE" ]] && disks+="$disk"$'\n'
        done
    fi

    for disk in $disks; do
        grep -qx "$disk" <<< "$root_disks" || echo "$disk"
    done
}



# Function to print VM details
function print_vm_details() {
    echo -e "_________________________________________________________________________________"
    echo
    echo -e ${LBLUE}"System Information:"${RESET}
    echo -e "---------------------"
    echo -e "${CYAN}Static Hostname:${RESET}        $(hostnamectl --static)"
    echo -e "${CYAN}Operating System:${RESET}       $(uname -o)"
    echo -e "${CYAN}Distribution:${RESET}           $(grep PRETTY_NAME /etc/os-release | cut -d '=' -f 2 | tr -d '\"')"
    echo -e "${CYAN}Kernel Version:${RESET}         $(uname -r)"
    echo -e "${CYAN}Architecture:${RESET}           $(uname -m)"
    echo -e "${CYAN}Virtualization Type:${RESET}    $(systemd-detect-virt)"
    echo -e "${CYAN}Product Name:${RESET}           $(cat /sys/class/dmi/id/product_name 2>/dev/null)"
    echo
    echo
    echo -e ${LBLUE}"Hardware Information:"${RESET}
    echo -e "---------------------"
    echo -e "${CYAN}CPU:${RESET}                   $(lscpu | awk -F: '/^Model name/ {print $2}' | xargs)"
    echo -e "${CYAN}CPU Cores:${RESET}             $(nproc)"
    echo -e "${CYAN}Hardware Vendor:${RESET}       $(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)"
    echo -e "${CYAN}Firmware Version:${RESET}      $(cat /sys/class/dmi/id/bios_version 2>/dev/null)"
    echo -e "${CYAN}Storage Device Type:${RESET}   $(lsblk -d -o NAME,ROTA,TRAN --noheadings | awk '{printf "NAME:%s | ROTA:%s | TRAN:%s  ", $1,$2,$3}')"
    echo
    echo
    echo -e ${LBLUE}"Additional Details:"${RESET}
    echo -e "---------------------"
    echo -e "${CYAN}Support End Date:${RESET}      $(grep SUPPORT_END /etc/os-release | cut -d '=' -f 2 | tr -d '\"')"
    echo -e "${CYAN}Bug Report URL:${RESET}        $(grep BUG_REPORT_URL /etc/os-release | cut -d '=' -f 2 | tr -d '\"')"
    echo
}



# Function to check for system updates
function check_system_updates() {
    echo -e "_________________________________________________________________________________"
    echo
    echo -e "Checking for System Updates:"

    if command -v dnf &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}dnf package manager is available.${RESET}"
        echo

        # Run check-update and store the exit code immediately
        dnf check-update &>/dev/null
        CHECK_UPDATE_EXIT_CODE=$?

        if [ $CHECK_UPDATE_EXIT_CODE -eq 100 ]; then
            echo
            echo -e "╰┈➤   ${YELLOW}Updates are available.${RESET}"
            echo
            echo

        elif [ $CHECK_UPDATE_EXIT_CODE -eq 0 ]; then
            echo -e "✅  ${GREEN}No updates available. Your system is up to date.${RESET}"
            echo

        else
            echo -e "❌  ${RED}Failed to check for updates. Please check your connection or configuration.${RESET}"
            echo
            return 1
        fi

        return 0
    else
        echo
        printf '\u274c  ' && echo -e "${RED}dnf package manager is not installed or not available.${RESET}"
        echo
        return 1
    fi
}



# Function to update system packages (the DB packages are never updated here):
function update_system() {
    local db_packages exclude_args=()

    echo -e "_________________________________________________________________________________"
    echo
    
    # Check if the user is root
    require_root "run System Update" || return 1
    
    echo -e "Checking for System Updates:"

    if command -v dnf &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}dnf package manager is available.${RESET}"
        echo

        # Keep the DB packages out of the OS update (an update can restart the DB):
        db_packages=$(installed_db_packages | paste -sd, -)
        if [[ -n "$db_packages" ]]; then
            exclude_args=("--exclude=$db_packages")
            echo -e "⛔  ${YELLOW}DB packages are NOT updated here: ${db_packages}${RESET}"
            echo
        fi

        # Run check-update and store the exit code immediately
        dnf check-update "${exclude_args[@]}" &>/dev/null
        CHECK_UPDATE_EXIT_CODE=$?

        if [ $CHECK_UPDATE_EXIT_CODE -eq 100 ]; then
            echo
            echo -e "╰┈➤   ${YELLOW}Updates are available. Installing Updates.... ${RESET}"
            echo
            echo
            if ! dnf upgrade -y "${exclude_args[@]}"; then
                echo
                echo -e "❌  ${RED}System update FAILED. Please check the dnf output above.${RESET}"
                echo
                return 1
            fi
            echo
            echo
            echo -e "╰┈➤   ${GREEN}System updated successfully.${RESET}"
            echo
            echo -e "╰┈➤   ${YELLOW}Reboot is a good practice after OS Update (it also stops the DB if it is running!)${RESET}"
            echo
            read -r -p "╰┈➤   Would you like to reboot now? (Y/N): " REBOOT_ANSWER
            if [[ "$REBOOT_ANSWER" =~ ^[Yy]$ ]]; then
                echo
                echo -e "🔄  ${YELLOW}Rebooting now...${RESET}"
                echo
                reboot
            else
                echo
                echo -e "╰┈➤   ${YELLOW}Reboot skipped. Please remember to reboot later if required.${RESET}"
                echo
            fi
        elif [ $CHECK_UPDATE_EXIT_CODE -eq 0 ]; then
            echo -e "✅  ${GREEN}No updates available. Your system is up to date.${RESET}"
            echo
        else
            echo -e "❌  ${RED}Failed to check for updates. Please check your connection or configuration.${RESET}"
            echo
            return 1
        fi

        return 0
    else
        echo
        printf '\u274c  ' && echo -e "${RED}dnf package manager is not installed or not available.${RESET}"
        echo
        return 1
    fi
}



#  Function to check if EPEL Repo is installed
function check_epel_repo() {
    echo -e "_________________________________________________________________________________"
    echo
    echo -e "Checking Installed Repositories:"
    echo
    if rpm -q epel-release &>/dev/null; then
        echo -e "✅  ${GREEN}EPEL repository is installed.${RESET}"
        echo
        return 0
    else
        printf '\u274c  ' && echo -e "${RED}EPEL repository is not installed.${RESET}"
        echo
        return 1
    fi
}



#  Function to install EPEL Repo
function install_epel_repo() {

    EPEL_VERSION=$(rpm -E %rhel)

    echo -e "_________________________________________________________________________________"
    echo
    echo -e "Checking Installed Repositories:"
    echo
    if rpm -q epel-release &>/dev/null; then
        echo -e "${GREEN}EPEL repository is already installed.${RESET}"
        echo
        return 0
    else
        echo -e "${YELLOW}Installing EPEL repository...${RESET}"
        dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-${EPEL_VERSION}.noarch.rpm &>/dev/null
        if [ $? -eq 0 ]; then
            echo -e "${GREEN}EPEL repository version: ${EPEL_VERSION} successfully installed.${RESET}"
            echo
            return 0
        else
            echo -e "${RED}Failed to install EPEL repository version: ${EPEL_VERSION}.${RESET}"
            echo
            return 1
        fi
    fi
}



# Function to check installed packages:
function check_installed_packages() {
    local result=0
    echo -e "_________________________________________________________________________________"
    echo
    echo -e "Checking Installed Packages:"
    echo
    for package in "${package_list[@]}"; do
        # --whatprovides: "curl" is also provided by curl-minimal
        if rpm -q --whatprovides "$package" &>/dev/null; then
            echo
            echo -e "✅  ${GREEN}$package is installed.${RESET}"
        else
            echo
            echo -e "❌  ${RED}$package is not installed.${RESET}"
            echo
            result=1
        fi
    done
    return $result
}



# Function to install missing packages:
function install_missing_packages() {
    local result=0
    echo -e "_________________________________________________________________________________"
    echo
    echo -e "Installing Missing Packages:"
    for package in "${package_list[@]}"; do
        if rpm -q --whatprovides "$package" &>/dev/null; then
            echo
            echo -e "✅  ${GREEN}$package is installed.${RESET}"
        else
            echo
            echo "Installing $package..."
            if dnf install -y "$package" &>/dev/null; then
                echo
                echo -e "${GREEN}$package has been successfully installed.${RESET}"
                echo
            else
                echo
                echo -e "${RED}Failed to install $package.${RESET}"
                echo
                result=1
            fi
        fi
    done
    return $result
}



########################################################## AVAILABLE DB VERSIONS ##########################################################
########################################################## AVAILABLE DB VERSIONS ##########################################################
# Function to install a repository package. $1 = package name / $2 = URL:
function install_db_repo() {
    if rpm -q "$1" &>/dev/null; then
        echo -e "✅  ${GREEN}Repository $1 is installed.${RESET}"
        return 0
    fi

    echo -e "${YELLOW}Installing repository $1...${RESET}"
    if dnf install -y "$2" &>/dev/null; then
        echo -e "╰┈➤   ✅  ${GREEN}Repository $1 successfully installed.${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed to install the repository: $2${RESET}"
        return 1
    fi
}


# Function to disable the DB module of the OS (RHEL / Rocky 8 and 9). It hides the packages of the official repositories:
function disable_os_db_module() {
    if dnf -q module list "$1" &>/dev/null; then
        dnf -y -q module disable "$1" &>/dev/null
        echo -e "✅  ${GREEN}The OS module '$1' is disabled (it hides the official packages).${RESET}"
    fi
}


# Function to choose the versions to show (input: all versions, newest first). Percona: every version.
# PGDG has one build per Rocky minor release (17.6-1PGDG.rhel10.1 / rhel10.2): show only the best build for this VM:
function choose_versions() {
    local os_minor
    os_minor=$(. /etc/os-release && echo "$VERSION_ID" | awk -F. '{print $2 + 0}')

    awk -v os_minor="$os_minor" '
        {
            key = $1
            build_minor = 0
            if ($1 ~ /PGDG/) {
                sub(/-.*/, "", key)
                if (match($1, /rhel[0-9]+\.[0-9]+/)) { build_minor = substr($1, RSTART, RLENGTH); sub(/.*\./, "", build_minor) }
            }
            if (!(key in best)) { order[++count] = key }
            # The newest build that is not made for a newer Rocky than ours. If there is none: the oldest build
            if (!(key in found)) { best[key] = $1; if (build_minor + 0 <= os_minor + 0) found[key] = 1 }
        }
        END { for (i = 1; i <= count && i <= 5; i++) print best[order[i]] }'
}


# Function to print one install command per available version, newest first.
# $1 = the package that has the versions, all arguments = the packages in the command:
function print_install_commands() {
    local versions version package command

    # Only PGDG for PostgreSQL: Rocky / EPEL have packages with the same names but other paths and service names
    versions=$(dnf -y -q list --available --showduplicates "$1" 2>/dev/null \
        | awk -v name="$1." 'index($1, name) == 1 && (name !~ /^(postgresql|pgbackrest|pg_activity)/ || $2 ~ /PGDG/) {print $2}' \
        | sort -V -r -u | choose_versions)

    echo
    if [[ -z "$versions" ]]; then
        echo -e "❌  ${RED}No available versions found for $1.${RESET}"
        return 1
    fi

    echo -e "${LBLUE}$1${RESET} (newest first, max 5):"
    if rpm -q "$1" &>/dev/null; then
        echo -e "⛔  ${YELLOW}Already installed: $(rpm -q "$1")${RESET}"
    fi
    for version in $versions; do
        command="dnf install"
        for package in "$@"; do
            command+=" ${package}-${version}"
        done
        echo "  $command"
    done
}


# Function to warn if the data disk is not mounted before the DB is installed:
function data_disk_before_install() {
    data_dir_is_mounted && return 0
    echo
    print_warning "$DATA_DIR IS NOT ON A SEPARATE DISK! Mount the data disk there BEFORE you install the DB."
}


# Function to print the available MySQL (Percona Server) versions:
function mysql_versions() {
    local result=0 repo

    echo -e "_________________________________________________________________________________"
    echo
    require_root "prepare the MySQL repository" || return 1
    DATA_DIR="${DATA_DIR:-/var/lib/mysql}"

    echo -e "Available MySQL Versions (Percona Server 8.4 LTS):"
    echo
    install_db_repo percona-release https://repo.percona.com/yum/percona-release-latest.noarch.rpm || return 1
    disable_os_db_module mysql
    for repo in ps-84-lts pxb-84-lts pt; do
        if ! percona-release enable "$repo" release &>/dev/null; then
            echo -e "❌  ${RED}Failed to enable the Percona repository $repo.${RESET}"
            return 1
        fi
    done

    print_install_commands percona-server-server percona-server-client percona-server-shared percona-icu-data-files || result=1
    print_install_commands percona-xtrabackup-84 || result=1
    # Slow query reports / schema changes without blocking / replication checks:
    print_install_commands percona-toolkit || result=1
    data_disk_before_install

    echo
    echo -e "${GREEN}After the install:${RESET}"
    echo "  1. Check /etc/my.cnf BEFORE the first start (lower_case_table_names is fixed after it: keep the default 0, unless the app needs 1)"
    echo "  2. systemctl enable --now mysqld"
    echo "  3. grep 'temporary password' /var/log/mysqld.log"
    echo "  4. Run this script with: --system_configure --db mysql"
    echo
    return $result
}


# Function to print the available PostgreSQL versions (PGDG = the official PostgreSQL repository):
function postgresql_versions() {
    local result=0 major

    echo -e "_________________________________________________________________________________"
    echo
    require_root "prepare the PostgreSQL repository" || return 1
    DATA_DIR="${DATA_DIR:-/var/lib/pgsql}"

    echo -e "Available PostgreSQL Versions (PGDG 16 / 17 / 18):"
    echo
    install_db_repo pgdg-redhat-repo "https://download.postgresql.org/pub/repos/yum/reporpms/EL-$(rpm -E %rhel)-$(uname -m)/pgdg-redhat-repo-latest.noarch.rpm" || return 1
    disable_os_db_module postgresql

    for major in 18 17 16; do
        # contrib has pg_stat_statements
        print_install_commands "postgresql${major}-server" "postgresql${major}" "postgresql${major}-libs" "postgresql${major}-contrib" || result=1
    done
    print_install_commands pgbackrest || result=1
    # Live view of the sessions / queries / locks:
    print_install_commands pg_activity || result=1
    data_disk_before_install

    echo
    echo -e "${GREEN}After the install (example for 17):${RESET}"
    echo "  (Always install with the full version: 'dnf install postgresql18-server' can take the package of Rocky, not PGDG)"
    echo "  1. PGSETUP_INITDB_OPTIONS='--data-checksums' /usr/pgsql-17/bin/postgresql-17-setup initdb"
    echo "  2. systemctl enable --now postgresql-17"
    echo "  3. Run this script with: --system_configure --db postgresql"
    echo
    return $result
}



# Function to initiate all functions in a list and remember the ones that return 1:
function run_functions() {
    for func in "$@"; do
        if declare -f "$func" > /dev/null; then

            "$func" || NOT_OK_FUNCS+=("$func")   # Call the function

        else
            echo -e "${RED}Function $func NOT FOUND!${RESET}"
            NOT_OK_FUNCS+=("$func")
        fi
    done
}

# Function to initiate all check functions in (func_list_sys_checks):
function check_system_config() {
    echo -e "_________________________________________________________________________________"
    echo

    # Root is needed to read the limits / memory maps of the DB process and the boot arguments:
    require_root "check System Configuration" || return 1

    set_db_variables
    echo -e "Checking System Configuration: (DB: ${DB_TYPE} | Service: ${SERVICE_NAME:-not found} | Data: ${DATA_DIR})"
    echo
    db_not_installed_warning
    data_disk_warning
    run_functions "${func_list_sys_checks[@]}" "${func_list_dba_checks[@]}"
    print_summary
}

# Function to initiate all system configure functions in (func_list_sys_config):
function fix_system_config() {
    local warnings=0

    echo -e "_________________________________________________________________________________"
    echo
    
    # Check if the user is root: 
    require_root "alter System Configuration" || return 1

    set_db_variables
    echo -e "Checking System Configuration: (DB: ${DB_TYPE} | Service: ${SERVICE_NAME:-not found} | Data: ${DATA_DIR})"
    echo
    db_not_installed_warning || warnings=1
    data_disk_warning || warnings=1
    if [[ "$warnings" -eq 1 ]]; then
        ask_to_continue || return 1
    fi
    run_functions "${func_list_sys_config[@]}" "${func_list_dba_checks[@]}"
    print_summary
}



########################################################## SYSTEM CHECK / CONFIG FUNCTIONS ##########################################################
########################################################## SYSTEM CHECK / CONFIG FUNCTIONS ##########################################################
# Function to check if the profile file has everything (The hostname must be read at login: a VM cloned from DEV must not keep the DEV color):
function bash_profile_is_ok() {
    grep -qsF 'case "$(hostname -s' "$1" && grep -qsF "alias vi='vim'" "$1"
}


# Function for checking prompt_configuration:
function bash_profile_check() {

    BASH_PROMPT_SH_FILE=/etc/profile.d/bash_profile.sh

    # Check if prompt is already configured:
    if bash_profile_is_ok "$BASH_PROMPT_SH_FILE"; then
        echo
        echo -e "✅  ${GREEN}Bash profile is already configured.${RESET}"
    else
        echo
        echo -e "❌  ${RED}Bash profile is not configured.${RESET}"
        return 1
    fi
}


# Function for installing prompt_configuration:
function bash_profile_config() {

    BASH_PROMPT_SH_FILE=/etc/profile.d/bash_profile.sh

    # Check if the prompt is already configured:
    if bash_profile_is_ok "$BASH_PROMPT_SH_FILE"; then
        echo
        echo -e "✅  ${GREEN}Bash profile is already configured.${RESET}"
    else
        echo -e "${YELLOW}Bash profile is not configured. Setting it now...${RESET}"

        # Append the prompt configuration to file:
        cat <<'EOF' > "$BASH_PROMPT_SH_FILE"
# Custom Bash Profile Settings:

# All users: vi opens vim (On Rocky vi is a small version without colors):
command -v vim >/dev/null 2>&1 && { alias vi='vim'; }

# If user ID = 0(ROOT) then set red color for the prompt:
if [ "$(id -u)" -eq 0 ]; then

    # Aliases: 
    command -v bat >/dev/null 2>&1 && { alias cat='bat -pp'; }

 case "$(hostname -s | tr '[:upper:]' '[:lower:]')" in
   *prod*rpl*)
     PS1="\[\e[0;33m\][\[\e[0;31m\]\u\[\e[0;33m\]@\h:\[\e[0;39m\] \w\[\e[0;33m\]]#\[\e[0m\] "
     ;;
   *prod*)
     PS1="\[\e[0;31m\][\[\e[1;31m\]\u\[\e[1;31m\]@\h:\[\e[0;39m\] \w\[\e[0;31m\]]#\[\e[0m\] "
     ;;
   *stg*)
     PS1="\[\e[1;96m\][\[\e[1;31m\]\u\[\e[1;96m\]@\h:\[\e[0;39m\] \w\[\e[1;96m\]]#\[\e[0m\] "
     ;;
   *test*)
     PS1="\[\e[1;34m\][\[\e[1;31m\]\u\[\e[1;34m\]@\h:\[\e[0;39m\] \w\[\e[1;34m\]]#\[\e[0m\] "
     ;;
   *dev*)
     PS1="\[\e[1;32m\][\[\e[1;31m\]\u\[\e[1;32m\]@\h:\[\e[0;39m\] \w\[\e[1;32m\]]#\[\e[0m\] "
     ;;
   *)
    PS1="\[\e[1;32m\][\[\e[1;31m\]\u\[\e[1;32m\]@\h:\[\e[0;39m\] \w\[\e[1;32m\]]#\[\e[0m\] "
     ;;
 esac
fi
EOF

        echo -e "╰┈➤   ✅  ${GREEN}Bash profile successfully configured!${RESET}"
    fi
}



# Function to check if bash history is configured:
function bash_history_check() {

    BASH_HISTORY_SH_FILE=/etc/profile.d/bash_history.sh

    if [[ -f "$BASH_HISTORY_SH_FILE" ]]; then 
    if grep -qE '^\s*# ROOT User Bash History Configuration:' "$BASH_HISTORY_SH_FILE"; then
        echo
        echo -e "✅  ${GREEN}Bash history is already configured.${RESET}"
    else
        echo
        echo -e "❌  ${RED}Bash history is not configured.${RESET}"
        return 1
    fi
    else
        echo
        echo -e "❌  ${RED}Bash history is not configured.${RESET}"
        return 1
    fi
}



# Function to configure bash history:
function bash_history_config() {

    BASH_HISTORY_SH_FILE=/etc/profile.d/bash_history.sh

    if grep -qsE '^\s*# ROOT User Bash History Configuration:' "$BASH_HISTORY_SH_FILE"; then
        echo
        echo -e "✅  ${GREEN}Bash history is already configured.${RESET}"
    else
        echo
        echo -e "${YELLOW}Configuring Bash history settings...${RESET}"

        # Add history config settings:
        cat <<'EOF' > "$BASH_HISTORY_SH_FILE"
# ROOT User Bash History Configuration:

# RAM History Buffer and Disk file size: 
HISTSIZE=10000
HISTFILESIZE=20000

# No bash commands are gonna be ignored (Only duplicate commands executed consecutively) 
HISTIGNORE=''
HISTCONTROL='ignoredups'

# Persist command history immediately:
PROMPT_COMMAND='history -a'

# Command Timestamps (with the time zone of the VM):
HISTTIMEFORMAT=$'\e[32m[\e[0m%F %T \e[33m%Z\e[0m\e[32m] \e[0m'
EOF

        echo -e "╰┈➤   ✅  ${GREEN}Bash history settings added successfully!${RESET}"
    fi
}



# Function to check VM time format:
function time_format_check() {

    TIME_FORMAT_CONFIG_FILE="/etc/locale.conf"

    if grep -qE '^\s*LC_TIME=' "$TIME_FORMAT_CONFIG_FILE" 2>/dev/null; then
        echo
        echo -e "✅  ${GREEN}Time Format is already configured.${RESET}"
    else
        echo
        echo -e "❌  ${RED}Time Format is not configured.${RESET}"
        return 1
    fi
}



# Function to configure VM time format:
function time_format_config() {

    TIME_FORMAT_CONFIG_FILE="/etc/locale.conf"

    if grep -qE '^\s*LC_TIME=' "$TIME_FORMAT_CONFIG_FILE" 2>/dev/null; then
        echo
        echo -e "✅  ${GREEN}Time Format is already configured.${RESET}"
    else
        echo
        echo -e "${YELLOW}Time Format is not configured. Setting it now...${RESET}"

        # Apply the changes using localectl
        echo "LC_TIME=C.UTF-8" | tee -a "$TIME_FORMAT_CONFIG_FILE" > /dev/null

        echo -e "╰┈➤   ✅  ${GREEN}Time Format set successfully!${RESET}"
    fi  
}



# Function to check if the VM clock is synchronized:
function time_sync_check() {

    if ! systemctl is-active chronyd &>/dev/null; then
        echo
        echo -e "❌  ${RED}Time Sync (chronyd) is NOT running.${RESET}"
        return 1
    fi

    if [[ -n "$(chronyc tracking 2>/dev/null | grep -E '^Leap status\s*:\s*Normal')" ]]; then
        echo
        echo -e "✅  ${GREEN}Time Sync (chronyd) is running and synchronized.${RESET}"
    else
        echo
        echo -e "❌  ${RED}Time Sync (chronyd) is running but NOT synchronized. Check $ chronyc sources${RESET}"
        return 1
    fi
}



# Function to configure time synchronization:
function time_sync_config() {

    if systemctl is-active chronyd &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}Time Sync (chronyd) is already running.${RESET}"
        return 0
    fi

    echo
    echo -e "${YELLOW}Time Sync (chronyd) is not running. Setting it now...${RESET}"

    rpm -q chrony &>/dev/null || dnf install -y chrony &>/dev/null
    if systemctl enable --now chronyd &>/dev/null; then
        echo -e "╰┈➤   ✅  ${GREEN}Time Sync (chronyd) enabled and started. Check it in a minute with $ chronyc tracking${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed to start chronyd.${RESET}"
        return 1
    fi
}



# Function to check VM swappiness:
function swappiness_check() {

    SWAPPINESS_VALUE=$(cat /proc/sys/vm/swappiness)
    SWAPPINESS_CONFIG_FILE="/etc/sysctl.d/70-swappiness.conf"

    if [[ "$SWAPPINESS_VALUE" -ne 1 ]]; then
        echo
        echo -e "❌  ${YELLOW}Swappiness is set to $SWAPPINESS_VALUE.${RESET}"
        return 1
    elif ! grep -qsE '^\s*vm\.swappiness\s*=\s*1\s*$' "$SWAPPINESS_CONFIG_FILE"; then
        echo
        echo -e "❌  ${YELLOW}Swappiness is set to 1 but NOT saved in $SWAPPINESS_CONFIG_FILE.${RESET}"
        return 1
    else
        echo
        echo -e "✅  ${GREEN}Swappiness is set to 1.${RESET}"
    fi
}



# Function to configure VM swappiness:
function swappiness_config() {

    SWAPPINESS_VALUE=$(cat /proc/sys/vm/swappiness)
    SWAPPINESS_CONFIG_FILE="/etc/sysctl.d/70-swappiness.conf"
    
    if [[ "$SWAPPINESS_VALUE" -eq 1 ]] && grep -qsE '^\s*vm\.swappiness\s*=\s*1\s*$' "$SWAPPINESS_CONFIG_FILE"; then
        echo
        echo -e "✅  ${GREEN}Swappiness is already configured to ${SWAPPINESS_VALUE}.${RESET}"
    else 
        echo
        echo -e "${YELLOW}VM Swappiness is set to ${SWAPPINESS_VALUE}. Fixing it now...${RESET}"

        # SWAPPINESS_CONFIG_FILE to persist on reboot / Apply it for the current session:
        echo "vm.swappiness=1" > "$SWAPPINESS_CONFIG_FILE"
        
        if sysctl_file_apply "$SWAPPINESS_CONFIG_FILE"; then
            echo -e "╰┈➤   ✅  ${GREEN}Swappiness has been configured to 1.${RESET}"
        else
            echo -e "╰┈➤   ❌  ${RED}Failed to configure Swappiness.${RESET}"
            return 1
        fi
    fi    
}



# Function to set the wanted DNF settings (used by dnf_check and dnf_config):
function dnf_settings_list() {

    # install_weak_deps=False: do not install the optional ("recommended") packages
    # fastestmirror=False: it picks the mirror with the lowest ping, not the one with the fastest download
    DNF_SETTINGS=("gpgcheck=1" "fastestmirror=False" "best=True" "clean_requirements_on_remove=True" "installonly_limit=3" "install_weak_deps=False" "skip_if_unavailable=False" "max_parallel_downloads=5")
}


# Function to read one setting from the [main] section of dnf.conf:
function dnf_setting_value() {
    awk -F= -v key="$1" '
        /^\[/ { in_main = ($0 ~ /^\[main\]/); next }
        in_main { k = $1; gsub(/[ \t]/, "", k); if (k == key) { v = $2; gsub(/[ \t]/, "", v); value = v } }
        END { print value }' "$DNF_CONF_FILE"
}


# Function to check DNF settings:
function dnf_check() {

    DNF_CONF_FILE="/etc/dnf/dnf.conf"
    local setting missing=()

    if [[ ! -f "$DNF_CONF_FILE" ]]; then
        echo
        echo -e "❌  ${RED}DNF configuration file not found.${RESET}"
        return 1
    fi

    dnf_settings_list
    for setting in "${DNF_SETTINGS[@]}"; do
        [[ "$(dnf_setting_value "${setting%%=*}")" == "${setting#*=}" ]] || missing+=("$setting")
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        echo
        echo -e "✅  ${GREEN}DNF settings are already configured. ${RESET}"
    else
        echo
        echo -e "❌  ${RED}DNF settings are not configured: ${missing[*]}${RESET}"
        return 1
    fi
}



# Function to configure DNF settings (only our settings are changed -- proxy / exclude / etc. stay as they are):
function dnf_config() {

    DNF_CONF_FILE="/etc/dnf/dnf.conf"
    local setting key

    if dnf_check &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}DNF settings are already configured.${RESET}"
        return 0
    fi

    if [[ ! -f "$DNF_CONF_FILE" ]]; then
        echo
        echo -e "❌  ${RED}DNF configuration file not found.${RESET}"
        return 1
    fi

    echo
    echo -e "${YELLOW}Configuring DNF settings...${RESET}"
    
    # Backup existing dnf.conf file:
    cp "$DNF_CONF_FILE" "${DNF_CONF_FILE}_original_backup_$(date +%F_%T)"

    grep -q '^\[main\]' "$DNF_CONF_FILE" || sed -i '1i [main]' "$DNF_CONF_FILE"
    [[ -s "$DNF_CONF_FILE" ]] || echo "[main]" > "$DNF_CONF_FILE"

    # Remove the old value from [main] (if any), then add the new one under [main]:
    dnf_settings_list
    for setting in "${DNF_SETTINGS[@]}"; do
        key="${setting%%=*}"
        sed -i -E "/^\[main\]/,/^\[/{/^\s*${key}\s*=/d}" "$DNF_CONF_FILE"
        sed -i "/^\[main\]/a ${setting}" "$DNF_CONF_FILE"
    done

    if dnf_check &>/dev/null; then
        echo -e "╰┈➤   ✅  ${GREEN}DNF settings configured successfully!${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed to configure DNF settings.${RESET}"
        return 1
    fi
}



# Function to list the DNF timers that are active or start at boot:
# 1. dnf-makecache.timer (Updates metadata in background - causes IO)
# 2. dnf-automatic*.timer (Download / install updates automatically - dangerous for DBs)
function dnf_timers_enabled() {
    local timer
    for timer in dnf-makecache dnf-automatic dnf-automatic-download dnf-automatic-install dnf-automatic-notifyonly; do
        if systemctl is-active "${timer}.timer" &>/dev/null || systemctl is-enabled "${timer}.timer" &>/dev/null; then
            echo "${timer}.timer"
        fi
    done
}


# Function to check if Automatic DNF Updates or Metadata Refresh are enabled:
function dnf_automatic_check() {
    
    if [[ -n "$(dnf_timers_enabled)" ]]; then
        echo
        echo -e "❌  ${RED}Automatic DNF updates (or metadata refresh) are ENABLED.${RESET}"
        return 1
    else
        echo
        echo -e "✅  ${GREEN}Automatic DNF updates are disabled.${RESET}"
    fi
}



# Function to disable Automatic DNF Updates or Metadata Refresh:
function dnf_automatic_config() {
    local timer
    
    if [[ -n "$(dnf_timers_enabled)" ]]; then
        echo
        echo -e "${YELLOW}Disabling Automatic DNF updates...${RESET}"

        # Stop / Disable and MASK the timers: 
        for timer in $(dnf_timers_enabled); do
            systemctl disable --now "$timer" &>/dev/null
            systemctl mask "$timer" &>/dev/null
        done
        
        # Verification: 
        if [[ -n "$(dnf_timers_enabled)" ]]; then
            echo -e "╰┈➤   ❌  ${RED}Attempted to disable, but a DNF timer is still active!${RESET}"
            return 1
        else
            echo -e "╰┈➤   ✅  ${GREEN}Automatic DNF updates disabled successfully.${RESET}"
        fi
    else
        echo
        echo -e "✅  ${GREEN}Automatic DNF updates are already disabled.${RESET}"
    fi
}



# Function to list the installed DB packages without a version lock:
function db_packages_not_locked() {
    local locks package
    locks=$(dnf -q versionlock list 2>/dev/null)
    for package in $(installed_db_packages); do
        grep -qE "^${package}-[0-9]+:" <<< "$locks" || echo "$package"
    done
}


# Function to check if the DB packages are locked (no accidental upgrade):
function db_version_lock_check() {

    if [[ -z "$(installed_db_packages)" ]]; then
        echo
        echo -e "⛔  ${YELLOW}No DB packages installed yet - nothing to lock.${RESET}"
    elif [[ -z "$(db_packages_not_locked)" ]]; then
        echo
        echo -e "✅  ${GREEN}DB packages are locked (dnf versionlock).${RESET}"
    else
        echo
        echo -e "❌  ${RED}DB packages are NOT locked: $(db_packages_not_locked | paste -sd' ' -)${RESET}"
        return 1
    fi
}



# Function to lock the DB packages on the installed version:
function db_version_lock_config() {
    local packages

    if [[ -z "$(installed_db_packages)" ]]; then
        echo
        echo -e "⛔  ${YELLOW}No DB packages installed yet - nothing to lock.${RESET}"
        return 0
    fi

    if ! rpm -q python3-dnf-plugin-versionlock &>/dev/null; then
        echo
        echo -e "❌  ${RED}python3-dnf-plugin-versionlock is NOT installed. Run --fix first.${RESET}"
        return 1
    fi

    packages=$(db_packages_not_locked)
    if [[ -z "$packages" ]]; then
        echo
        echo -e "✅  ${GREEN}DB packages are already locked (dnf versionlock).${RESET}"
        return 0
    fi

    echo
    echo -e "${YELLOW}Locking the DB packages on the installed version...${RESET}"
    # shellcheck disable=SC2086  # one argument per package
    dnf -q versionlock add $packages &>/dev/null

    if [[ -z "$(db_packages_not_locked)" ]]; then
        echo -e "╰┈➤   ✅  ${GREEN}DB packages locked. Before a planned upgrade: $ dnf versionlock delete <PACKAGE>${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed to lock: $(db_packages_not_locked | paste -sd' ' -)${RESET}"
        return 1
    fi
}



# Function to check SELinux status (must be Enforcing now and after a reboot):
function selinux_check() {

    SELINUX_CONF_FILE="/etc/selinux/config"
    CURRENT_STATUS=$(getenforce 2>/dev/null)

    if [[ "$CURRENT_STATUS" != "Enforcing" ]]; then
        echo
        echo -e "❌  ${RED}SELinux is NOT enforcing (Status: ${CURRENT_STATUS:-not installed}).${RESET}"
        return 1
    elif ! grep -qsE '^SELINUX=enforcing\s*$' "$SELINUX_CONF_FILE" || selinux_off_at_boot; then
        echo
        echo -e "❌  ${RED}SELinux is enforcing now but NOT after a reboot (check $SELINUX_CONF_FILE and the kernel arguments).${RESET}"
        return 1
    else
        echo
        echo -e "✅  ${GREEN}SELinux is enforcing.${RESET}"
        selinux_db_domain_note
    fi
}


# Function to tell when SELinux is enforcing but does not limit the running DB. (The SELinux policy has no label for /usr/pgsql-*/bin,
# the path of the PGDG packages, so PostgreSQL runs in the domain unconfined_service_t):
function selinux_db_domain_note() {
    local pid
    pid=$(db_pid)
    [[ "$pid" -gt 0 && "$(ps -o label= -p "$pid" 2>/dev/null)" == *:unconfined_service_t:* ]] || return 0
    echo -e "╰┈➤   ⛔  ${YELLOW}SELinux does not limit ${SERVICE_NAME}: it runs as unconfined_service_t (normal for the PGDG packages).${RESET}"
}


# Function to check if a kernel argument switches SELinux off at boot:
function selinux_off_at_boot() {
    [[ -n "$(grubby --info=ALL 2>/dev/null | grep -E '^args=.*(selinux|enforcing)=0')" ]]
}



# Function to configure SELinux (enforcing):
function selinux_config() {

    SELINUX_CONF_FILE="/etc/selinux/config"
    CURRENT_STATUS=$(getenforce 2>/dev/null)

    if selinux_check &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}SELinux is already enforcing.${RESET}"
        return 0
    fi

    echo
    echo -e "${YELLOW}SELinux is not enforcing. Setting it now...${RESET}"

    # From Disabled: the files have no labels, so enforcing right away can stop the VM from booting:
    if [[ "$CURRENT_STATUS" != "Enforcing" && "$CURRENT_STATUS" != "Permissive" ]] || selinux_off_at_boot; then
        echo -e "╰┈➤   ⛔  ${YELLOW}SELinux is disabled (now or by a kernel argument). No changes made - see DBA TO DO.${RESET}"
        manual_step "SELinux from disabled to enforcing (2 reboots):
      1. grubby --update-kernel=ALL --remove-args=\"selinux=0 enforcing=0\"
      2. Set SELINUX=permissive in $SELINUX_CONF_FILE, then: touch /.autorelabel && reboot
      3. Use the DB, then check for denials: ausearch -m AVC -ts boot
      4. No denials: set SELINUX=enforcing in $SELINUX_CONF_FILE, then: setenforce 1"
        return 0
    fi

    # A running DB was never tested with enforcing: do not surprise it
    if [[ "$CURRENT_STATUS" == "Permissive" ]] && db_service_found && [[ "$(db_pid)" -ne 0 ]]; then
        echo -e "╰┈➤   ⛔  ${YELLOW}The DB is running with SELinux permissive. No changes made - see DBA TO DO.${RESET}"
        manual_step "SELinux is permissive with a running DB. Check for denials: ausearch -m AVC -ts boot
      No denials: set SELINUX=enforcing in $SELINUX_CONF_FILE, then: setenforce 1"
        return 0
    fi

    # Backup existing selinux config file:
    cp "$SELINUX_CONF_FILE" "${SELINUX_CONF_FILE}_original_backup_$(date +%F_%T)"

    # We use sed here to ensure we don't overwrite SELINUXTYPE settings
    sed -i 's/^SELINUX=.*/SELINUX=enforcing/' "$SELINUX_CONF_FILE"
    setenforce 1 2>/dev/null

    if selinux_check &>/dev/null; then
        echo -e "╰┈➤   ✅  ${GREEN}SELinux configured to enforcing.${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed to configure SELinux to enforcing.${RESET}"
        return 1
    fi
}



# Function to check if THP is disabled at boot for ALL kernels:
function thp_disabled_at_boot() {
    grubby --info=ALL 2>/dev/null | awk '/^args=/ { total++; if (/transparent_hugepage=never/) off++ } END { exit !(total > 0 && total == off) }'
}


# Function to tell the DBA how to size the Huge Pages (the script never reserves them):
function mhp_manual_step() {
    if [[ "$DB_TYPE" == "mysql" ]]; then
        manual_step "Huge Pages for MySQL (optional, for a big buffer pool). A wrong number takes RAM from the OS, so size it by hand:
      1. Pages of 2 MB: innodb_buffer_pool_size in GB x 512, plus about 5% (NEVER all the RAM)
      2. echo 'vm.nr_hugepages=<PAGES>' > /etc/sysctl.d/60-hugepages.conf, then reboot
      3. large_pages=ON in my.cnf, restart MySQL, check: grep HugePages /proc/meminfo"
    else
        manual_step "Huge Pages for PostgreSQL (recommended for big shared_buffers). A wrong number takes RAM from the OS, so size it by hand:
      1. Set shared_buffers first, then (PG 15+): SHOW shared_memory_size_in_huge_pages;
      2. echo 'vm.nr_hugepages=<PAGES>' > /etc/sysctl.d/60-hugepages.conf (the number above + a few pages), then reboot
      3. huge_pages=on in postgresql.conf, restart PostgreSQL, check: grep HugePages /proc/meminfo"
    fi
}


# Function to check if the Huge Pages are reserved and if the DB really uses them (asks the kernel: the DB can fall back to normal memory with the setting still ON):
function mhp_check() {
    local total free page_kb pid used_kb
    total=$(awk '/^HugePages_Total/ {print $2}' /proc/meminfo)
    # (Rsvd = free pages that already belong to a process)
    free=$(awk '/^HugePages_Free/ {f=$2} /^HugePages_Rsvd/ {r=$2} END {print f - r}' /proc/meminfo)
    page_kb=$(awk '/^Hugepagesize/ {print $2}' /proc/meminfo)

    echo
    if [[ "${total:-0}" -eq 0 ]]; then
        echo -e "⛔  ${YELLOW}MHP (Manual Huge Pages) count is 0.${RESET}"
        mhp_manual_step
        return 0
    fi

    pid=0
    db_service_found && pid=$(db_pid)
    if [[ "$pid" -eq 0 ]]; then
        echo -e "⛔  ${YELLOW}MHP (Manual Huge Pages): ${total} reserved. Can not check if the DB uses them: it is not running.${RESET}"
        return 0
    fi

    used_kb=$(awk '/^HugetlbPages/ {print $2}' "/proc/$pid/status")
    if [[ "${used_kb:-0}" -gt 0 ]]; then
        echo -e "✅  ${GREEN}MHP (Manual Huge Pages): $SERVICE_NAME uses them. (Reserved: ${total} | Free: ${free})${RESET}"
        return 0
    fi

    echo -e "⛔  ${YELLOW}MHP (Manual Huge Pages): ${total} ($((total * page_kb / 1024)) MB) reserved but $SERVICE_NAME does NOT use them.${RESET}"
    if [[ "$DB_TYPE" == "mysql" ]]; then
        manual_step "Huge Pages: ${total} are reserved but MySQL does not use them, so this RAM is lost. The usual reasons:
      1. large_pages=ON is not in my.cnf or MySQL was not restarted after the change
      2. Too few pages (needed: innodb_buffer_pool_size in GB x 512, plus about 5%). Check: grep large_page /var/log/mysqld.log"
    else
        manual_step "Huge Pages: ${total} are reserved but PostgreSQL does not use them, so this RAM is lost. The usual reasons:
      1. huge_pages=off in postgresql.conf or PostgreSQL was not restarted after the change
      2. Too few pages (needed: SHOW shared_memory_size_in_huge_pages;). With huge_pages=try there is no error, with huge_pages=on it does not start"
    fi
}


# Function to check THP / MHP:
function thp_mhp_check() {
    
    # Variables: 
    THP_ENABLED_FILE="/sys/kernel/mm/transparent_hugepage/enabled"
    local result=0

    # Check THP (Transparent Huge Pages)
    # We look for "[never]" which indicates it is disabled
    if ! grep -q "\[never\]" "$THP_ENABLED_FILE"; then
        echo
        echo -e "❌  ${RED}THP is active (Standard Huge Pages might be preferred).${RESET}"
        result=1
    elif ! thp_disabled_at_boot; then
        echo
        echo -e "❌  ${RED}THP is disabled now but NOT after a reboot (kernel argument transparent_hugepage=never is missing).${RESET}"
        result=1
    else
        echo
        echo -e "✅  ${GREEN}THP (Transparent Huge Pages) is disabled.${RESET}"
    fi

    # Check MHP (Manual Huge Pages)
    mhp_check

    return $result
}



# Function to disable THP / show the state of MHP:
function thp_mhp_config() {

    # Variables: 
    THP_ENABLED_FILE="/sys/kernel/mm/transparent_hugepage/enabled"
    THP_DEFRAG_FILE="/sys/kernel/mm/transparent_hugepage/defrag"
    local result=0

    if grep -q "\[never\]" "$THP_ENABLED_FILE" && thp_disabled_at_boot; then
        echo
        echo -e "✅  ${GREEN}THP (Transparent Huge Pages) are disabled.${RESET}"
    else
        echo
        echo -e "${YELLOW}Configuring THP Pages...${RESET}"

        # Runtime disable: 
        echo never > "$THP_ENABLED_FILE"
        echo never > "$THP_DEFRAG_FILE"
        
        # Persistence via GRUB (Kernel Argument): 
        if command -v grubby &>/dev/null; then
            grubby --update-kernel=ALL --args="transparent_hugepage=never" &>/dev/null
        fi

        if ! grep -q "\[never\]" "$THP_ENABLED_FILE"; then
            echo -e "╰┈➤   ❌  ${RED}Failed to disable THP.${RESET}"
            result=1
        elif ! thp_disabled_at_boot; then
            echo -e "╰┈➤   ❌  ${RED}THP is disabled now, but the kernel argument was NOT saved (grubby).${RESET}"
            result=1
        else
            echo -e "╰┈➤   ✅  ${GREEN}THP Disabled now and via Kernel Argument (Grubby).${RESET}"
        fi
    fi

    # ---------------------------------------------------------
    # MHP (Manual Huge Pages) -- The DBA has to size them
    # ---------------------------------------------------------

    mhp_check

    return $result
}



# Function to check Network Performance Settings:
function network_performance_check() {

    NETWORK_SYSCTL_FILE="/etc/sysctl.d/90-network-performance.conf"

    if sysctl_file_is_live "$NETWORK_SYSCTL_FILE"; then
        echo
        echo -e "✅  ${GREEN}Network performance settings are already configured.${RESET}"
    else
        echo
        echo -e "❌  ${RED}Network performance settings are not configured.${RESET}"
        return 1
    fi
}



# Function to configure Network Performance Settings:
function network_performance_config() {

    NETWORK_SYSCTL_FILE="/etc/sysctl.d/90-network-performance.conf"

    if sysctl_file_is_live "$NETWORK_SYSCTL_FILE"; then
        echo
        echo -e "✅  ${GREEN}Network performance settings are already configured.${RESET}"
    else
        echo
        echo -e "${YELLOW}Configuring Network Performance Settings...${RESET}"

        # Create the configuration file with the specified values (an existing file is kept and applied again): 
        [[ -s "$NETWORK_SYSCTL_FILE" ]] || cat <<EOF > "$NETWORK_SYSCTL_FILE"
# -------------------------------------------------------------------
# Network performance tuning
# Optimized for high-throughput, low-latency TCP workloads
# -------------------------------------------------------------------

# Max socket buffer sizes (16MB)
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216

# TCP read/write buffer sizes: min / default / max
# Only the max is tuned (min and default are the kernel defaults) -- Linux grows the buffers by itself up to the max
net.ipv4.tcp_rmem = 4096 131072 16777216
net.ipv4.tcp_wmem = 4096 16384 16777216

# -------------------------------------------------------------------
# Connection backlog tuning
# -------------------------------------------------------------------

net.core.netdev_max_backlog = 8192
net.ipv4.tcp_max_syn_backlog = 4096
net.core.somaxconn = 4096

# -------------------------------------------------------------------
# TCP keepalive settings
# -------------------------------------------------------------------

net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 60
net.ipv4.tcp_keepalive_probes = 5

# -------------------------------------------------------------------
# TCP congestion control & queuing
# -------------------------------------------------------------------

net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

        # Apply the changes immediately and check the live values:
        if sysctl_file_apply "$NETWORK_SYSCTL_FILE"; then
            echo -e "╰┈➤   ✅  ${GREEN}Network performance settings applied successfully.${RESET}"
        else
            echo -e "╰┈➤   ❌  ${RED}Failed to apply Network performance settings.${RESET}"
            return 1
        fi
    fi
}



# Function to check Kernel & IO Limits:
function kernel_io_check() {
    IO_SYSCTL_FILE="/etc/sysctl.d/20-kernel-io.conf"

    if sysctl_file_is_live "$IO_SYSCTL_FILE"; then
        echo
        echo -e "✅  ${GREEN}Kernel IO & Delay Accounting settings are already configured.${RESET}"
    else
        echo
        echo -e "❌  ${RED}Kernel IO & Delay Accounting settings are not configured.${RESET}"
        return 1
    fi
}



# Function to configure Kernel & IO Limits:
function kernel_io_config() {
    IO_SYSCTL_FILE="/etc/sysctl.d/20-kernel-io.conf"

    if sysctl_file_is_live "$IO_SYSCTL_FILE"; then
        echo
        echo -e "✅  ${GREEN}Kernel IO & Delay Accounting settings are already configured.${RESET}"
    else
        echo
        echo -e "${YELLOW}Configuring Kernel IO & Delay Accounting...${RESET}"

        if [[ ! -s "$IO_SYSCTL_FILE" ]]; then
            cat <<EOF > "$IO_SYSCTL_FILE"
# Async I/O limit (often required for Databases like MySQL)
fs.aio-max-nr = 1048576
EOF
            # Older kernels (RHEL 8) do not have this parameter:
            if [[ -e /proc/sys/kernel/task_delayacct ]]; then
                cat <<EOF >> "$IO_SYSCTL_FILE"

# Enable Task Delay Accounting (required for iotop to show disk I/O per process)
kernel.task_delayacct = 1
EOF
            fi
        fi

        if sysctl_file_apply "$IO_SYSCTL_FILE"; then
            echo -e "╰┈➤   ✅  ${GREEN}Kernel IO settings applied successfully.${RESET}"
        else
            echo -e "╰┈➤   ❌  ${RED}Failed to apply Kernel IO settings.${RESET}"
            return 1
        fi
    fi
}



# Function to check VM Memory & Dirty Ratios:
function vm_memory_check() {
    VM_SYSCTL_FILE="/etc/sysctl.d/30-vm-memory.conf"

    if sysctl_file_is_live "$VM_SYSCTL_FILE"; then
        echo
        echo -e "✅  ${GREEN}VM Memory & Dirty Ratio settings are already configured.${RESET}"
    else
        echo
        echo -e "❌  ${RED}VM Memory & Dirty Ratio settings are not configured.${RESET}"
        return 1
    fi
}



# Function to configure VM Memory & Dirty Ratios:
function vm_memory_config() {
    VM_SYSCTL_FILE="/etc/sysctl.d/30-vm-memory.conf"

    if sysctl_file_is_live "$VM_SYSCTL_FILE"; then
        echo
        echo -e "✅  ${GREEN}VM Memory & Dirty Ratio settings are already configured.${RESET}"
        return 0
    fi

    echo
    echo -e "${YELLOW}Configuring VM Memory & Dirty Ratios...${RESET}"

    if [[ ! -s "$VM_SYSCTL_FILE" ]]; then

        # Get Total Memory in KB:
        TOTAL_MEM_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo)

        # Calculate 1% of RAM:
        MIN_FREE_KB=$(( TOTAL_MEM_KB / 100 ))

        # Safety bounds: 
        MIN_LIMIT_KB=65536     # 64MB
        MAX_LIMIT_KB=1048576   # 1GB

        if [ "$MIN_FREE_KB" -lt "$MIN_LIMIT_KB" ]; then
            MIN_FREE_KB=$MIN_LIMIT_KB
            REASON="(Minimum clamp applied)"
        elif [ "$MIN_FREE_KB" -gt "$MAX_LIMIT_KB" ]; then
            MIN_FREE_KB=$MAX_LIMIT_KB
            REASON="(Maximum clamp applied)"
        else
            REASON="(1% of total RAM)"
        fi

        echo -e "╰┈➤   ⛔  ${YELLOW}Total RAM: $((TOTAL_MEM_KB / 1024)) MB${RESET}"
        echo -e "╰┈➤   ⛔  ${YELLOW}vm.min_free_kbytes set to $((MIN_FREE_KB / 1024)) MB $REASON ${RESET}"

        cat <<EOF > "$VM_SYSCTL_FILE"
# -------------------------------------------------------------------
# VM Memory Reserve (calculated dynamically)
# Approximately 1% of total RAM, clamped between 64MB and 1GB
# -------------------------------------------------------------------
vm.min_free_kbytes = $MIN_FREE_KB
EOF

        # PostgreSQL writes its data files through the OS cache. MySQL (O_DIRECT) does not, so the defaults stay there:
        if [[ "$DB_TYPE" == "postgresql" ]]; then
            cat <<EOF >> "$VM_SYSCTL_FILE"

# -------------------------------------------------------------------
# Dirty Memory Settings (PostgreSQL)
# -------------------------------------------------------------------

# Start writing dirty data to disk in the background at 256MB (Default: 10% of RAM = a big write burst at the checkpoint fsync)
vm.dirty_background_bytes = 268435456

# The hard limit (vm.dirty_bytes / vm.dirty_ratio) stays on the default: a low value blocks the backends that write
EOF
        fi
    fi

    if sysctl_file_apply "$VM_SYSCTL_FILE"; then
        echo -e "╰┈➤   ✅  ${GREEN}VM Memory settings applied successfully.${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed to apply VM Memory settings.${RESET}"
        return 1
    fi
}



# Function to check if a disk has the desired settings right now:
function disk_is_tuned() {
    local queue="/sys/block/$1/queue"
    grep -q "\[mq-deadline\]" "$queue/scheduler" \
        && [[ "$(cat "$queue/read_ahead_kb")" -eq 4096 ]]
}


# Function to check the DB disk (Udev Tag rules / live values / service at boot):
function udev_rules_check() {

    UDEV_RULE_FILE="/etc/udev/rules.d/90-udev-tag.rules"
    local disk disks result=0
    disks=$(db_data_disks)

    if [[ -z "$disks" ]]; then
        echo
        echo -e "❌  ${RED}Disk tuning: no separate DB disk found for $DATA_DIR.${RESET}"
        return 1
    fi

    for disk in $disks; do
        if disk_is_tuned "$disk" \
            && grep -qsF "\"$(disk_serial "$disk")\"" "$UDEV_RULE_FILE" \
            && systemctl is-enabled udev-disk-tuning.service &>/dev/null
        then
            echo
            echo -e "✅  ${GREEN}DB disk $disk is tuned (Udev tag + systemd service).${RESET}"
        else
            echo
            echo -e "❌  ${RED}DB disk $disk is not tuned (or not after a reboot).${RESET}"
            result=1
        fi
    done
    return $result
}



# Function to configure Udev tuning rules:
function udev_rules_config() {

    UDEV_RULE_FILE="/etc/udev/rules.d/90-udev-tag.rules"
    SYSTEMD_SERVICE_FILE="/etc/systemd/system/udev-disk-tuning.service"
    local disk disks serial
    disks=$(db_data_disks)

    if [[ -z "$disks" ]]; then
        echo
        echo -e "⛔  ${YELLOW}Disk tuning: no separate DB disk found for $DATA_DIR. No changes made - see DBA TO DO.${RESET}"
        data_disk_manual_step
        return 0
    fi

    if udev_rules_check &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}DB disk is already tuned: $(paste -sd' ' - <<< "$disks")${RESET}"
        return 0
    fi

    echo
    echo -e "${YELLOW}Configuring Udev tag rules and systemd service for: $(paste -sd' ' - <<< "$disks")${RESET}"

    # Create the Udev tag rules file -- One rule per DB disk, found by its serial:
    echo "# Custom Udev Tag for the DB disks ($DATA_DIR):" > "$UDEV_RULE_FILE"
    for disk in $disks; do
        serial=$(disk_serial "$disk")
        if [[ -z "$serial" ]]; then
            echo -e "╰┈➤   ❌  ${RED}Disk $disk has no serial (ID_SERIAL_SHORT). It can NOT be tagged.${RESET}"
            return 1
        fi
        echo "SUBSYSTEM==\"block\", ENV{DEVTYPE}==\"disk\", ENV{ID_SERIAL_SHORT}==\"${serial}\", TAG+=\"db_disk\"" >> "$UDEV_RULE_FILE"
    done

    # Reload Udev rules immediately to tag the desired devices: 
    udevadm control --reload-rules && udevadm trigger --subsystem-match=block && udevadm settle --timeout=30
    
    # Create a systemd service to apply the desired settings for the tagged disks on boot:
    # (The 30 seconds of waiting are needed only right after a boot)
    cat <<'EOF' > "$SYSTEMD_SERVICE_FILE"
[Unit]
Description=Tune Desired Block Devices via UDEV Tag | for both (SD + NVME)
After=local-fs.target systemd-udev-trigger.service tuned.service

[Service]
Type=oneshot
ExecStart=/bin/bash -c '\
set -euo pipefail; \
if [ "$(cut -d. -f1 /proc/uptime)" -lt 300 ]; then sleep 30; fi; \
echo "[disk-tuning] Starting DB Disk Tuning"; \
for device_path in /sys/block/sd* /sys/block/nvme*; do \
  [ -e "$device_path" ] || continue; \
  d=$(basename "$device_path"); \
  device_name="/dev/$d"; \
  if udevadm info --query=property --name="$device_name" | grep "^TAGS=.*:db_disk:" >/dev/null; then \
    echo "[disk-tuning] Tuning device $device_name"; \
    echo mq-deadline > "$device_path/queue/scheduler"; \
    /usr/sbin/blockdev --setra 8192 "$device_name"; \
    echo "[disk-tuning] Finished tuning $device_name"; \
  else \
    echo "[disk-tuning] Skipping $device_name (db_disk tag not present)"; \
  fi; \
done; \
echo "[disk-tuning] DB disk tuning completed"'

[Install]
WantedBy=multi-user.target
EOF
    # Enable the systemd service to run at boot and start it now:
    systemctl daemon-reload
    systemctl enable udev-disk-tuning.service &>/dev/null
    systemctl restart udev-disk-tuning.service &>/dev/null

    # Check the live values of the disks:
    if udev_rules_check &>/dev/null; then 
        echo -e "╰┈➤   ✅  ${GREEN}Udev tag and systemd tune service configured successfully.${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}The DB disk is NOT tuned. Check $ journalctl -u udev-disk-tuning.service${RESET}"
        return 1
    fi    
}



# Function to check SAR (sysstat) status and interval:
function sar_check() {

    # Check if sysstat is installed: 
    if ! rpm -q sysstat &>/dev/null; then
        echo
        echo -e "❌  ${RED}Sysstat (SAR) is NOT installed.${RESET}"
        return 1
    fi

    # VARIABLES: 
    # Check if timer is active || # Check specific interval configuration # We look for our custom override file
    IS_ACTIVE=$(systemctl is-active sysstat-collect.timer 2>/dev/null)
    SYSSTAT_CONFIG="/etc/sysconfig/sysstat"
    SAR_COLLECTION_HISTORY=$(grep -E '^\s*HISTORY=' "$SYSSTAT_CONFIG" | awk -F'=' '{print $2}' | tr -d '"')
    OVERRIDE_FILE="/etc/systemd/system/sysstat-collect.timer.d/override.conf"

    if [[ "$IS_ACTIVE" == "active" ]]; then
        if [[ -f "$OVERRIDE_FILE" ]] && grep -Fq "OnCalendar=*:00/1" "$OVERRIDE_FILE"; then
            echo
            echo -e "✅  ${GREEN}SAR is active and running every 1 minute with ${SAR_COLLECTION_HISTORY} days retention.${RESET}"
        else
            echo
            echo -e "❌  ${YELLOW}SAR is active but likely running on default (10min) interval with ${SAR_COLLECTION_HISTORY} days retention.${RESET}"
            return 1
        fi
    else
        echo
        echo -e "❌  ${RED}SAR timer is NOT active.${RESET}"
        return 1
    fi
}



# Function to configure SAR (1 min interval and check retention period):
function sar_config() {

    # Check if sysstat is installed: 
    if ! rpm -q sysstat &>/dev/null; then
        echo
        echo -e "❌  ${RED}Sysstat (SAR) is NOT installed. Run --fix first.${RESET}"
        return 1
    fi

    # VARIABLES: 
    OVERRIDE_DIR="/etc/systemd/system/sysstat-collect.timer.d"
    OVERRIDE_FILE="$OVERRIDE_DIR/override.conf"

    if sar_check &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}SAR is already active and running every 1 minute with ${SAR_COLLECTION_HISTORY} days retention.${RESET}"
    else
        echo
        echo -e "${YELLOW}Configuring SAR to run every 1 minute...${RESET}"
        
        # Create override directory if it doesn't exist: 
        mkdir -p "$OVERRIDE_DIR"

        # Important: The first 'OnCalendar=' (empty) clears the default 10min timer. || The second 'OnCalendar=*:00/1' sets the new 1min timer.
        cat <<EOF > "$OVERRIDE_FILE"
[Unit]
Description=Run system activity accounting tool every 1 minute

[Timer]
OnCalendar=
OnCalendar=*:00/1
EOF

        # Reload systemd to recognize the new file || Enable (a new sysstat package is not started) || Restart the timer to apply the new config immediately
        systemctl daemon-reload
        systemctl enable --now sysstat.service sysstat-collect.timer sysstat-summary.timer &>/dev/null
        systemctl restart sysstat-collect.timer

        if sar_check &>/dev/null; then 
            echo -e "╰┈➤   ✅  ${GREEN}SAR timer configured to 1 minute successfully.${RESET}"
        else
            echo -e "╰┈➤   ❌  ${RED}Failed to configure SAR timer to 1 minute. Check $ systemctl status sysstat-collect.timer${RESET}"
            return 1
        fi
    fi
}



# Function to check that the systemd journal survives a reboot:
function journald_check() {

    JOURNALD_CONF_FILE="/etc/systemd/journald.conf.d/10-persistent.conf"

    if grep -qsx 'Storage=persistent' "$JOURNALD_CONF_FILE" && [[ -n "$(find /var/log/journal -name 'system*.journal' 2>/dev/null)" ]]; then
        echo
        echo -e "✅  ${GREEN}System logs (journald) survive a reboot.${RESET}"
    else
        echo
        echo -e "❌  ${RED}System logs (journald) are not configured to survive a reboot.${RESET}"
        return 1
    fi
}



# Function to configure a persistent systemd journal with a size limit:
function journald_config() {

    JOURNALD_CONF_FILE="/etc/systemd/journald.conf.d/10-persistent.conf"

    if journald_check &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}System logs (journald) already survive a reboot.${RESET}"
        return 0
    fi

    echo
    echo -e "${YELLOW}Configuring persistent system logs (journald)...${RESET}"

    mkdir -p "$(dirname "$JOURNALD_CONF_FILE")" /var/log/journal
    cat <<EOF > "$JOURNALD_CONF_FILE"
[Journal]
# Keep the logs on disk (/var/log/journal), not only in memory
Storage=persistent

# Never use more than 1GB of the OS disk
SystemMaxUse=1G
EOF

    # Set the right permissions / Restart journald / Move the logs from memory to disk:
    systemd-tmpfiles --create --prefix /var/log/journal &>/dev/null
    systemctl restart systemd-journald
    journalctl --flush &>/dev/null

    if journald_check &>/dev/null; then
        echo -e "╰┈➤   ✅  ${GREEN}System logs are now saved in /var/log/journal (max 1GB).${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed to configure persistent system logs.${RESET}"
        return 1
    fi
}



# Function to check the SSH idle timeout:
function ssh_timeout_check() {

    SHELL_TIMEOUT_FILE="/etc/profile.d/shell_timeout.sh"

    if grep -qsE '^\s*TMOUT=[1-9]' "$SHELL_TIMEOUT_FILE" && [[ -n "$(sshd -T 2>/dev/null | grep -E '^clientaliveinterval [1-9]')" ]]; then
        echo
        echo -e "✅  ${GREEN}SSH idle timeout is configured.${RESET}"
    else
        echo
        echo -e "❌  ${RED}SSH idle timeout is not configured.${RESET}"
        return 1
    fi
}



# Function to configure the SSH idle timeout:
function ssh_timeout_config() {

    SHELL_TIMEOUT_FILE="/etc/profile.d/shell_timeout.sh"
    SSHD_TIMEOUT_FILE="/etc/ssh/sshd_config.d/10-idle-timeout.conf"

    if ssh_timeout_check &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}SSH idle timeout is already configured.${RESET}"
        return 0
    fi

    echo
    echo -e "${YELLOW}Configuring SSH idle timeout...${RESET}"

    # 1. Idle user: bash closes a prompt with no input. A running command (backup / mysql / psql / vim) is NOT stopped:
    cat <<'EOF' > "$SHELL_TIMEOUT_FILE"
# Close an idle shell after 30 minutes (not inside tmux / screen: the output of a long job must stay there):
if [ -z "${TMUX:-}" ] && [ -z "${STY:-}" ]; then
    TMOUT=1800
fi
EOF

    # 2. Dead connection (closed laptop / lost network): sshd drops it after 5 checks x 60 seconds without an answer:
    mkdir -p "$(dirname "$SSHD_TIMEOUT_FILE")"
    cat <<EOF > "$SSHD_TIMEOUT_FILE"
ClientAliveInterval 60
ClientAliveCountMax 5
EOF
    chmod 600 "$SSHD_TIMEOUT_FILE"

    # Never reload sshd with a broken configuration (we can lose the access to the VM):
    if ! sshd -t &>/dev/null; then
        rm -f "$SSHD_TIMEOUT_FILE"
        echo -e "╰┈➤   ❌  ${RED}sshd -t reports an error. The sshd change was removed and sshd was NOT reloaded.${RESET}"
        return 1
    fi
    systemctl reload sshd &>/dev/null

    if ssh_timeout_check &>/dev/null; then
        echo -e "╰┈➤   ✅  ${GREEN}SSH idle timeout configured: 30 minutes (new logins only).${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed. $SSHD_TIMEOUT_FILE is not used - check $ sshd -T${RESET}"
        return 1
    fi
}



# Function to print the audit rules for this VM (only for files that exist now).
# "-i" at the top: without it, one path that is missing at boot (the PostgreSQL configuration, when the data disk is not mounted)
# stops the loading, and all rules after it are lost.
# Logins and sudo commands are recorded by the system without rules:
function audit_rules_wanted() {
    local path pg_conf db_paths=()

    if [[ "$DB_TYPE" == "mysql" ]]; then
        db_paths=(/etc/my.cnf /etc/my.cnf.d /etc/sysconfig/mysql)
    else
        # The PostgreSQL configuration is inside the data directory:
        while read -r pg_conf; do
            [[ -n "$pg_conf" ]] || continue
            pg_conf=$(dirname "$pg_conf")
            db_paths+=("$pg_conf/postgresql.conf" "$pg_conf/postgresql.auto.conf" "$pg_conf/pg_hba.conf" "$pg_conf/pg_ident.conf" "$pg_conf/conf.d")
        done <<< "$(find "$DATA_DIR" -maxdepth 3 -name postgresql.conf 2>/dev/null | sort)"
    fi

    echo "# Created by the VM configuration script. Search: ausearch -k <KEY> -i"
    echo
    echo "# Continue after a rule that can not be loaded:"
    echo "-i"
    echo
    echo "# Changes to users / sudo / SSH:"
    for path in /etc/passwd /etc/shadow /etc/group /etc/gshadow /etc/sudoers /etc/sudoers.d /etc/ssh/sshd_config /etc/ssh/sshd_config.d; do
        audit_rule_for_path "$path" vm_access
    done
    echo
    echo "# Changes to the OS configuration (sysctl / services / fstab / audit):"
    for path in /etc/sysctl.conf /etc/sysctl.d /etc/systemd/system /etc/fstab /etc/audit; do
        audit_rule_for_path "$path" vm_config
    done
    echo
    echo "# Changes to the DB configuration:"
    for path in "${db_paths[@]}"; do
        audit_rule_for_path "$path" vm_db_config
    done
    echo
    echo "# Commands that a logged-in person runs as root (cron and the DB itself are not recorded):"
    echo "-a always,exit -F arch=b64 -S execve -F euid=0 -F auid>=1000 -F auid!=unset -F key=vm_root_cmd"
}


# Function to print the audit rule for one file or directory (writes + attribute changes):
function audit_rule_for_path() {
    local type="path"
    [[ -e "$1" ]] || return 0
    [[ -d "$1" ]] && type="dir"
    echo "-a always,exit -F arch=b64 -F ${type}=$1 -F perm=wa -F key=$2"
}


# Function to check the VM audit (auditd is running / the rules are up to date / the kernel has loaded them):
function audit_check() {

    AUDIT_RULES_FILE="/etc/audit/rules.d/50-db-server.rules"
    local loaded wanted

    if ! systemctl is-active auditd &>/dev/null; then
        echo
        echo -e "❌  ${RED}VM Audit (auditd) is NOT running.${RESET}"
        return 1
    fi

    loaded=$(auditctl -l 2>/dev/null | grep -cE '(key=|-k )vm_(access|config|db_config|root_cmd)')
    wanted=$(audit_rules_wanted | grep -c '^-a')

    if [[ "$(audit_rules_wanted)" == "$(cat "$AUDIT_RULES_FILE" 2>/dev/null)" && "$loaded" -eq "$wanted" ]]; then
        echo
        echo -e "✅  ${GREEN}VM Audit (auditd) is running with ${loaded} rules.${RESET}"
    else
        echo
        echo -e "❌  ${RED}VM Audit (auditd) is running but our rules are not loaded (${loaded} of ${wanted}) or not up to date.${RESET}"
        return 1
    fi
}



# Function to configure the VM audit:
function audit_config() {

    AUDIT_RULES_FILE="/etc/audit/rules.d/50-db-server.rules"
    AUDIT_CONF_FILE="/etc/audit/auditd.conf"

    manual_step "Send the audit log (/var/log/audit/audit.log) to a central place: root can delete the local one."

    if [[ "$DB_TYPE" == "postgresql" && -z "$(find "$DATA_DIR" -maxdepth 3 -name postgresql.conf 2>/dev/null)" ]]; then
        manual_step "No postgresql.conf found in $DATA_DIR. After initdb run --system_configure again, so that the audit covers the DB configuration."
    fi

    if audit_check &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}VM Audit (auditd) is already configured.${RESET}"
        return 0
    fi

    echo
    echo -e "${YELLOW}Configuring VM Audit (auditd)...${RESET}"

    rpm -q audit &>/dev/null || dnf install -y audit &>/dev/null
    if [[ ! -f "$AUDIT_CONF_FILE" ]]; then
        echo -e "╰┈➤   ❌  ${RED}The audit package is not installed. Check $ dnf install audit${RESET}"
        return 1
    fi

    # Keep more history: 10 files x 50MB (Default: 5 x 8MB)
    sed -i -E 's/^max_log_file\s*=.*/max_log_file = 50/; s/^num_logs\s*=.*/num_logs = 10/' "$AUDIT_CONF_FILE"

    mkdir -p "$(dirname "$AUDIT_RULES_FILE")"
    audit_rules_wanted > "$AUDIT_RULES_FILE"
    chmod 600 "$AUDIT_RULES_FILE"

    systemctl enable --now auditd &>/dev/null
    systemctl reload auditd &>/dev/null

    # Locked rules (-e 2) can be changed only with a reboot:
    if [[ -n "$(auditctl -s 2>/dev/null | grep -E '^enabled 2')" ]]; then
        echo -e "╰┈➤   ⛔  ${YELLOW}The audit rules are locked (-e 2). The new rules are loaded after a reboot.${RESET}"
        manual_step "Reboot the VM: the audit rules are locked (-e 2) and the new ones are loaded only at boot."
        return 0
    fi
    augenrules --load &>/dev/null

    if audit_check &>/dev/null; then
        echo -e "╰┈➤   ✅  ${GREEN}VM Audit configured. Search with $ ausearch -k vm_db_config -i (or vm_access / vm_config / vm_root_cmd)${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed to load the audit rules. Check $ augenrules --load / systemctl status auditd${RESET}"
        return 1
    fi
}



# Function to check if the data directory is on its own mount:
function data_dir_is_mounted() {
    local disks
    disks=$(disks_under_path "$DATA_DIR")
    [[ -n "$disks" && "$disks" != "$(disks_under_path /)" ]]
}


# Function to check the unit: the DB must not start without its data disk
function db_mount_unit_ok() {
    local target="$1"
    [[ " $(systemctl show "$SERVICE_NAME" -p After --value) " == *" $(systemd-escape -p --suffix=mount "$target") "* ]] \
        && [[ -n "$(systemctl cat "$SERVICE_NAME" 2>/dev/null | grep -Fx "AssertPathIsMountPoint=$target")" ]]
}


# Function to check that the DB does not start when the data disk is not mounted:
function db_mount_check() {
    local target

    if ! db_service_found; then
        db_service_missing "Data disk protection"
        return 1
    fi

    if ! data_dir_is_mounted; then
        echo
        echo -e "❌  ${RED}Data disk protection: $DATA_DIR is not on a separate disk.${RESET}"
        return 1
    fi

    target=$(findmnt -n -o TARGET -T "$DATA_DIR" | head -1)
    if db_mount_unit_ok "$target"; then
        echo
        echo -e "✅  ${GREEN}$SERVICE_NAME does not start if $target is not mounted.${RESET}"
    else
        echo
        echo -e "❌  ${RED}$SERVICE_NAME can start WITHOUT its data disk ($target).${RESET}"
        return 1
    fi
}



# Function to stop the DB from starting without its data disk:
function db_mount_config() {

    OVERRIDE_DIR="/etc/systemd/system/${SERVICE_NAME}.service.d"
    OVERRIDE_FILE="$OVERRIDE_DIR/data-disk.conf"
    local target mount_unit

    if ! db_service_found; then
        db_service_missing "Data disk protection"
        return 0
    fi

    if ! data_dir_is_mounted; then
        echo
        echo -e "⛔  ${YELLOW}Data disk protection: $DATA_DIR is not on a separate disk. No changes made - see DBA TO DO.${RESET}"
        data_disk_manual_step
        return 0
    fi

    target=$(findmnt -n -o TARGET -T "$DATA_DIR" | head -1)
    if db_mount_unit_ok "$target"; then
        echo
        echo -e "✅  ${GREEN}$SERVICE_NAME already does not start if $target is not mounted.${RESET}"
        return 0
    fi

    echo
    echo -e "${YELLOW}Configuring $SERVICE_NAME to start only with its data disk ($target)...${RESET}"
    mount_unit=$(systemd-escape -p --suffix=mount "$target")
    mkdir -p "$OVERRIDE_DIR"
    cat <<EOF > "$OVERRIDE_FILE"
[Unit]
# 1. Mount the data disk (from /etc/fstab) before the DB:
Wants=$mount_unit
After=$mount_unit

# 2. No mounted disk = the DB does not start. (We do not use RequiresMountsFor: it also stops the start,
#    but then "systemctl status" of the DB does not say that the disk is the problem)
AssertPathIsMountPoint=$target
EOF
    systemctl daemon-reload

    if db_mount_unit_ok "$target"; then
        echo -e "╰┈➤   ✅  ${GREEN}$SERVICE_NAME does not start any more without $target.${RESET}"
    else
        echo -e "╰┈➤   ❌  ${RED}Failed. Check $ systemctl cat $SERVICE_NAME${RESET}"
        return 1
    fi
}



# Function to compare a limit with the minimum value (infinity / unlimited is always OK):
function limit_is_ok() {
    [[ "$1" == "infinity" || "$1" == "unlimited" ]] && return 0
    [[ "$1" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ && "$1" -ge "$2" ]]
}


# Function to check the limits in the systemd unit (used at the next start of the DB):
function db_limits_unit_ok() {
    # The Soft value is the one that the process gets:
    limit_is_ok "$(systemctl show "$SERVICE_NAME" -p LimitNOFILESoft --value)" 40960 \
        && limit_is_ok "$(systemctl show "$SERVICE_NAME" -p LimitMEMLOCKSoft --value)" infinity
}


# Function to check the limits of the running DB process:
function db_limits_live_ok() {
    local limits
    limits="/proc/$(db_pid)/limits"
    limit_is_ok "$(awk '/^Max open files/ {print $4}' "$limits")" 40960 \
        && limit_is_ok "$(awk '/^Max locked memory/ {print $4}' "$limits")" infinity
}


# Function to tell that the DB needs a restart (the script never restarts it):
function db_restart_needed() {
    echo -e "╰┈➤   ⛔  ${YELLOW}A restart of the $SERVICE_NAME service is required for changes to take effect.${RESET}"
    manual_step "Restart $SERVICE_NAME in a quiet moment (new OS limits / OOM / memory allocator), then run --system_report."
}


# Function to check DB Service OS Limits:
function db_limits_check() {

    if ! db_service_found; then
        db_service_missing "OS limits"
        return 1
    fi

    if ! db_limits_unit_ok; then
        echo
        echo -e "❌  ${RED}OS limits for $SERVICE_NAME are not set correctly.${RESET}"
        return 1
    elif [[ "$(db_pid)" -ne 0 ]] && ! db_limits_live_ok; then
        echo
        echo -e "❌  ${RED}OS limits for $SERVICE_NAME are configured but the running process still has the old ones.${RESET}"
        db_restart_needed
        return 1
    else
        echo
        echo -e "✅  ${GREEN}OS limits for $SERVICE_NAME are set correctly.${RESET}"
    fi
}


# Function to configure DB Service OS Limits:
function db_limits_config() {
    
    # VARIABLES:
    OVERRIDE_DIR="/etc/systemd/system/${SERVICE_NAME}.service.d"    # Directory for overrides - Must end in .d
    OVERRIDE_FILE="$OVERRIDE_DIR/limits.conf"                       # Override file - Must end in *.conf

    if ! db_service_found; then
        db_service_missing "OS limits"
        return 0
    fi

    if ! db_limits_unit_ok; then
        echo
        echo -e "${YELLOW}Configuring OS limits for $SERVICE_NAME...${RESET}"
        
        # Create the Systemd Override directory if it doesn't exist:
        mkdir -p "$OVERRIDE_DIR"
        
        # Create or overwrite the limits.conf file:
        cat <<EOF > "$OVERRIDE_FILE"
[Service]
# Maximum open files (connections + tables)
# Standard production value: 65535 or infinity
LimitNOFILE=65535

# Allow locking memory (MANDATORY for HugePages in MySQL)
LimitMEMLOCK=infinity
EOF
    
        # Reload Systemd to see the file
        systemctl daemon-reload

        if ! db_limits_unit_ok; then
            echo -e "╰┈➤   ❌  ${RED}Failed. Another file overrides the limits - check $ systemctl cat $SERVICE_NAME${RESET}"
            return 1
        fi
        echo -e "╰┈➤   ✅  ${GREEN}OS limits for $SERVICE_NAME configured.${RESET}"
    else
        echo
        echo -e "✅  ${GREEN}OS limits for $SERVICE_NAME are already set correctly.${RESET}"
    fi

    # Inform that a service restart is required for limits to take effect:
    if [[ "$(db_pid)" -ne 0 ]] && ! db_limits_live_ok; then
        db_restart_needed
    fi
    return 0
}    



# Function to check the OOM protection in the systemd unit:
function db_oom_unit_ok() {
    [[ "$(systemctl show "$SERVICE_NAME" -p OOMScoreAdjust --value)" -le -800 ]] || return 1
    # PostgreSQL: without this, every backend is protected too and the kernel can not kill the one that eats the memory
    if [[ "$DB_TYPE" == "postgresql" ]]; then
        [[ "$(systemctl show "$SERVICE_NAME" -p Environment --value)" == *PG_OOM_ADJUST_FILE=* ]]
    fi
}


# Function to check if the kernel (OOM killer) will kill the DB first:
function db_oom_check() {

    if ! db_service_found; then
        db_service_missing "OOM protection"
        return 1
    fi

    if ! db_oom_unit_ok; then
        echo
        echo -e "❌  ${RED}OOM protection for $SERVICE_NAME is not configured.${RESET}"
        return 1
    elif [[ "$(db_pid)" -ne 0 && "$(cat "/proc/$(db_pid)/oom_score_adj")" -gt -800 ]]; then
        echo
        echo -e "❌  ${RED}OOM protection for $SERVICE_NAME is configured but the running process does not have it.${RESET}"
        db_restart_needed
        return 1
    else
        echo
        echo -e "✅  ${GREEN}OOM protection for $SERVICE_NAME is configured.${RESET}"
    fi
}



# Function to configure OOM protection for the DB service:
function db_oom_config() {

    OVERRIDE_DIR="/etc/systemd/system/${SERVICE_NAME}.service.d"
    OVERRIDE_FILE="$OVERRIDE_DIR/oom.conf"

    if ! db_service_found; then
        db_service_missing "OOM protection"
        return 0
    fi

    if ! db_oom_unit_ok; then
        echo
        echo -e "${YELLOW}Configuring OOM protection for $SERVICE_NAME...${RESET}"
        mkdir -p "$OVERRIDE_DIR"

        if [[ "$DB_TYPE" == "mysql" ]]; then
            cat <<EOF > "$OVERRIDE_FILE"
[Service]
# When the VM is out of memory the kernel kills other processes first
OOMScoreAdjust=-800
EOF
        else
            cat <<EOF > "$OVERRIDE_FILE"
[Service]
# When the VM is out of memory: never kill the postmaster, a single backend can be killed
OOMScoreAdjust=-1000
Environment=PG_OOM_ADJUST_FILE=/proc/self/oom_score_adj
Environment=PG_OOM_ADJUST_VALUE=0
EOF
        fi
        systemctl daemon-reload

        if ! db_oom_unit_ok; then
            echo -e "╰┈➤   ❌  ${RED}Failed. Another file overrides it - check $ systemctl cat $SERVICE_NAME${RESET}"
            return 1
        fi
        echo -e "╰┈➤   ✅  ${GREEN}OOM protection for $SERVICE_NAME configured.${RESET}"
    else
        echo
        echo -e "✅  ${GREEN}OOM protection for $SERVICE_NAME is already configured.${RESET}"
    fi

    if [[ "$(db_pid)" -ne 0 && "$(cat "/proc/$(db_pid)/oom_score_adj")" -gt -800 ]]; then
        db_restart_needed
    fi
    return 0
}



# Function to get the LD_PRELOAD that MySQL gets at the next start:
function mysql_preload_value() {
    local value
    # /etc/sysconfig/mysql (EnvironmentFile in the unit) wins over Environment= in a drop-in:
    if [[ -n "$(systemctl cat "$SERVICE_NAME" 2>/dev/null | grep -E '^EnvironmentFile=-?/etc/sysconfig/mysql$')" ]]; then
        value=$(sed -n 's/^\s*LD_PRELOAD=//p' /etc/sysconfig/mysql 2>/dev/null | tail -1 | tr -d "\"'")
    fi
    if [[ -z "${value:-}" ]]; then
        value=$(systemctl show "$SERVICE_NAME" -p Environment --value | tr ' ' '\n' | sed -n 's/^LD_PRELOAD=//p' | tail -1)
    fi
    echo "$value"
}


# Function to check if the running MySQL has loaded jemalloc (or tcmalloc):
function mysql_allocator_live() {
    grep -E 'jemalloc|tcmalloc' "/proc/$(db_pid)/maps" >/dev/null 2>&1
}


# Function to check if jemalloc is loaded but NOT used: another library is before it in LD_PRELOAD and gives the memory.
# (Only glibc and tcmalloc use the [heap] area of a process, jemalloc does not)
function jemalloc_not_used() {
    grep -q 'libjemalloc' "/proc/$(db_pid)/maps" 2>/dev/null && grep -qF '[heap]' "/proc/$(db_pid)/maps"
}


# Function to report that jemalloc is loaded but not used:
function jemalloc_not_used_report() {
    echo
    echo -e "❌  ${RED}Jemalloc is loaded but MySQL does NOT use it.${RESET}"
    manual_step "Jemalloc is loaded but MySQL gets its memory from another library that is before it in LD_PRELOAD:
      1. Leave only jemalloc in LD_PRELOAD. Check: systemctl cat $SERVICE_NAME / /etc/sysconfig/mysql
      2. Restart MySQL, then check in MySQL: SELECT * FROM performance_schema.malloc_stats;   (NMALLOC of small: thousands = used, 0-10 = not used)"
}


# Function to check the memory allocator:
function jemalloc_check() {

    # PostgreSQL: one process per connection, the default glibc malloc is fine
    if [[ "$DB_TYPE" == "postgresql" ]]; then
        echo
        echo -e "✅  ${GREEN}Memory allocator: PostgreSQL uses the default (glibc). Jemalloc is not needed.${RESET}"
        return 0
    fi

    if ! db_service_found; then
        db_service_missing "Jemalloc"
        return 1
    fi

    if [[ "$(db_pid)" -ne 0 ]] && jemalloc_not_used; then
        jemalloc_not_used_report
        return 1
    elif [[ "$(db_pid)" -ne 0 ]] && mysql_allocator_live; then
        echo
        echo -e "✅  ${GREEN}MySQL is running with $(grep -oE 'lib(jemalloc|tcmalloc)[^ ]*' "/proc/$(db_pid)/maps" | sort -u | head -1).${RESET}"
        if grep -q 'libjemalloc' "/proc/$(db_pid)/maps"; then
            echo -e "╰┈➤   To confirm in MySQL: SELECT * FROM performance_schema.malloc_stats;   (NMALLOC of small: thousands = used, 0-10 = not used)"
        fi
        # Loaded now, but will it be there after a restart?
        if [[ ! "$(mysql_preload_value)" =~ jemalloc|tcmalloc ]]; then
            echo -e "╰┈➤   ❌  ${RED}But LD_PRELOAD is not in the $SERVICE_NAME unit any more - the next restart goes back to glibc.${RESET}"
            return 1
        fi
    elif [[ "$(mysql_preload_value)" =~ jemalloc|tcmalloc ]]; then
        if [[ ! -e "$(mysql_preload_value)" ]]; then
            echo
            echo -e "❌  ${RED}Jemalloc is configured but the library is missing: $(mysql_preload_value) (MySQL starts with glibc without an error!)${RESET}"
            return 1
        elif [[ "$(db_pid)" -eq 0 ]]; then
            echo
            echo -e "✅  ${GREEN}Jemalloc is configured for MySQL (MySQL is not running).${RESET}"
        else
            echo
            echo -e "❌  ${RED}Jemalloc is configured but the running MySQL does NOT use it. (Already restarted? Check $ journalctl -u $SERVICE_NAME)${RESET}"
            db_restart_needed
            return 1
        fi
    else
        echo
        echo -e "❌  ${RED}MySQL is NOT configured to use Jemalloc (default glibc).${RESET}"
        return 1
    fi
}



# Function to configure Jemalloc for MySQL:
function jemalloc_config() {

    JEMALLOC_LIB="/usr/lib64/libjemalloc.so.2"
    OVERRIDE_DIR="/etc/systemd/system/${SERVICE_NAME}.service.d"
    OVERRIDE_FILE="$OVERRIDE_DIR/jemalloc.conf"

    if [[ "$DB_TYPE" == "postgresql" ]]; then
        jemalloc_check
        return
    fi

    if ! db_service_found; then
        db_service_missing "Jemalloc"
        return 0
    fi

    # Another library is preloaded on purpose: do not touch it
    if [[ -n "$(mysql_preload_value)" && ! "$(mysql_preload_value)" =~ jemalloc|tcmalloc ]]; then
        echo
        echo -e "⛔  ${YELLOW}MySQL already has another LD_PRELOAD. No changes made - see DBA TO DO.${RESET}"
        manual_step "MySQL has LD_PRELOAD=$(mysql_preload_value). Decide if jemalloc should be added ($ systemctl cat $SERVICE_NAME / /etc/sysconfig/mysql)."
        return 0
    fi

    # More than one library in LD_PRELOAD and jemalloc is not the first: only the DBA can say which one to remove
    if [[ "$(db_pid)" -ne 0 && ! -e "$(mysql_preload_value)" ]] && jemalloc_not_used; then
        jemalloc_not_used_report
        return 1
    fi

    if [[ -n "$(mysql_preload_value)" && -e "$(mysql_preload_value)" ]]; then
        echo
        echo -e "✅  ${GREEN}Jemalloc is already configured for MySQL: $(mysql_preload_value)${RESET}"
    else
        echo
        echo -e "${YELLOW}Configuring Jemalloc for MySQL...${RESET}"

        # Install the library (from the EPEL repository):
        [[ -e "$JEMALLOC_LIB" ]] || dnf install -y jemalloc &>/dev/null

        # Test the library with a harmless command. A library that can not be loaded prints an error:
        if [[ ! -e "$JEMALLOC_LIB" || -n "$(LD_PRELOAD="$JEMALLOC_LIB" /bin/true 2>&1)" ]]; then
            echo -e "╰┈➤   ❌  ${RED}$JEMALLOC_LIB is missing or can not be loaded. Check $ dnf install jemalloc (it needs the EPEL repository: --fix)${RESET}"
            return 1
        fi

        mkdir -p "$OVERRIDE_DIR"
        cat <<EOF > "$OVERRIDE_FILE"
[Service]
# Jemalloc instead of glibc malloc: less memory fragmentation with many threads
Environment="LD_PRELOAD=$JEMALLOC_LIB"
EOF
        systemctl daemon-reload

        if [[ "$(mysql_preload_value)" != "$JEMALLOC_LIB" ]]; then
            echo -e "╰┈➤   ❌  ${RED}Failed. Another LD_PRELOAD wins - check /etc/sysconfig/mysql and $ systemctl cat $SERVICE_NAME${RESET}"
            return 1
        fi
        echo -e "╰┈➤   ✅  ${GREEN}Jemalloc configured for MySQL.${RESET}"
    fi

    if [[ "$(db_pid)" -ne 0 ]] && { ! mysql_allocator_live || jemalloc_not_used; }; then
        db_restart_needed
    fi
    return 0
}



########################################################## CHECKS THAT ONLY THE DBA CAN FIX ##########################################################
########################################################## CHECKS THAT ONLY THE DBA CAN FIX ##########################################################
# Function to check the DB data disk (separate disk / filesystem / fstab):
function data_disk_check() {
    local target fstype options fstab_source

    if [[ -z "$(disks_under_path "$DATA_DIR")" || "$(disks_under_path "$DATA_DIR")" == "$(disks_under_path /)" ]]; then
        echo
        echo -e "⛔  ${YELLOW}$DATA_DIR is NOT on a separate disk.${RESET}"
        data_disk_manual_step
        return 0
    fi

    target=$(findmnt -n -o TARGET -T "$DATA_DIR" | head -1)
    fstype=$(findmnt -n -o FSTYPE -T "$DATA_DIR" | head -1)
    options=$(findmnt -n -o OPTIONS -T "$DATA_DIR" | head -1)
    fstab_source=$(findmnt -s -n -o SOURCE --mountpoint "$target" 2>/dev/null | head -1)

    echo
    echo -e "✅  ${GREEN}$DATA_DIR is on a separate disk: $target ($fstype)${RESET}"

    if [[ "$fstype" != "xfs" && "$fstype" != "ext4" ]]; then
        echo -e "╰┈➤   ⛔  ${YELLOW}The filesystem is $fstype.${RESET}"
        manual_step "$target is $fstype. XFS (or ext4) is the standard for a DB. It can be changed only with a new filesystem."
    fi
    if [[ -z "$fstab_source" ]]; then
        echo -e "╰┈➤   ⛔  ${YELLOW}$target is NOT in /etc/fstab.${RESET}"
        manual_step "$target is not in /etc/fstab: after a reboot the DB starts without its data disk. Add it by UUID."
    elif [[ "$fstab_source" =~ ^/dev/(sd|nvme|vd|xvd) ]]; then
        echo -e "╰┈➤   ⛔  ${YELLOW}$target is mounted by device name ($fstab_source).${RESET}"
        manual_step "$target is in /etc/fstab as $fstab_source. The name can change after a reboot: use the UUID."
    fi
    if [[ ",$options," != *,noatime,* ]]; then
        echo -e "╰┈➤   ⛔  ${YELLOW}$target is mounted without noatime.${RESET}"
        manual_step "Add noatime for $target in /etc/fstab, then: mount -o remount,noatime $target"
    fi
    return 0
}



# Function to find the most memory ever promised to programs (Committed_AS), from the SAR history and from now. Prints: <kB> <days of history>
function commit_highest() {
    local now_kb
    now_kb=$(awk '/^Committed_AS/ {print $2}' /proc/meminfo)

    # (sadf -d prints a header with the column names, so kbcommit is found in every sysstat version)
    find /var/log/sa -maxdepth 1 -name 'sa[0-9]*' ! -name '*.*' 2>/dev/null | while read -r file; do
        LC_ALL=C sadf -d "$file" -- -r 2>/dev/null
    done | awk -F';' -v max="$now_kb" -v today="$(date -u +%s)" '
        /^#/ {col = 0; for (i = 1; i <= NF; i++) if ($i == "kbcommit") col = i; next}
        col && NF >= col {
            if ($col + 0 > max + 0) max = $col
            if (first == "" || $3 < first) first = $3
        }
        END {
            days = 0
            if (first != "") {gsub(/[-:]/, " ", first); sub(/ UTC/, "", first); days = int((today - mktime(first, 1)) / 86400)}
            print max, days
        }'
}


# Function to check memory overcommit (information only, the DBA sets it):
function overcommit_check() {
    local mode ratio=80 ram_kb swap_kb limit_kb highest_kb days free_pct history step
    mode=$(cat /proc/sys/vm/overcommit_memory)

    # MySQL is one process: a refused request can stop the whole server, so it stays on 0:
    if [[ "$DB_TYPE" != "postgresql" ]]; then
        echo
        if [[ "$mode" -eq 2 ]]; then
            echo -e "⛔  ${YELLOW}vm.overcommit_memory is 2 (strict).${RESET}"
            manual_step "vm.overcommit_memory=2 on a MySQL VM: check that CommitLimit is well above Committed_AS (/proc/meminfo) or go back to 0."
        else
            echo -e "✅  ${GREEN}vm.overcommit_memory is ${mode}.${RESET}"
        fi
        return 0
    fi

    # The limit: with 2 the kernel has it, otherwise calculate what it would be || Hugetlb = the RAM in Huge Pages:
    ram_kb=$(awk '/^MemTotal/ {t=$2} /^Hugetlb:/ {h=$2} END {print t - h}' /proc/meminfo)
    swap_kb=$(awk '/^SwapTotal/ {print $2}' /proc/meminfo)
    if [[ "$mode" -eq 2 ]]; then
        limit_kb=$(awk '/^CommitLimit/ {print $2}' /proc/meminfo)
    else
        limit_kb=$((swap_kb + ram_kb * ratio / 100))
    fi

    read -r highest_kb days <<< "$(commit_highest)"
    free_pct=$(((limit_kb - highest_kb) * 100 / limit_kb))
    history="last ${days} days"
    [[ "$days" -lt 1 ]] && history="less than 1 day of history"

    echo
    if [[ "$mode" -eq 2 && "$free_pct" -ge 20 ]]; then
        echo -e "✅  ${GREEN}vm.overcommit_memory is 2. (Limit: $(kb_to_gb "$limit_kb") GB | Highest use: $(kb_to_gb "$highest_kb") GB, ${history})${RESET}"
        return 0
    fi

    if [[ "$mode" -eq 2 ]]; then
        echo -e "⛔  ${YELLOW}vm.overcommit_memory is 2 but the limit is too low.${RESET}"
        manual_step "Memory overcommit: the limit is too low, connections and queries can fail with 'out of memory' while there is free RAM.
      Limit:       $(kb_to_gb "$limit_kb") GB (vm.overcommit_ratio is $(cat /proc/sys/vm/overcommit_ratio))
      Highest use: $(kb_to_gb "$highest_kb") GB (${history}). At least 20% of the limit must stay free
      Raise vm.overcommit_ratio (90 at most), add swap or RAM, or lower work_mem / max_connections"
        return 0
    fi

    echo -e "⛔  ${YELLOW}vm.overcommit_memory is ${mode}.${RESET}"
    step="Memory overcommit for PostgreSQL: with vm.overcommit_memory=2 a query gets 'out of memory' and the OOM killer stays away.
      Limit with 2: $(kb_to_gb "$limit_kb") GB (swap $(kb_to_gb "$swap_kb") GB + ${ratio}% of $(kb_to_gb "$ram_kb") GB, the RAM without Huge Pages)
      Highest use:  $(kb_to_gb "$highest_kb") GB (${history})"

    if [[ "$free_pct" -lt 20 ]]; then
        manual_step "$step
      It does NOT fit: at least 20% of the limit must stay free. Do not set it. First add swap or RAM, or lower work_mem / max_connections"
        return 0
    fi

    step+="
      It fits: ${free_pct}% of the limit stays free."
    [[ "$days" -lt 7 ]] && step+=" But wait for a full week with the real load, then run --system_report again"
    [[ "$(awk '/^HugePages_Total/ {print $2}' /proc/meminfo)" -eq 0 ]] && step+="
      Set the Huge Pages first: they change these numbers"
    manual_step "$step
      1. echo 'vm.overcommit_ratio=${ratio}' > /etc/sysctl.d/31-overcommit.conf
      2. echo 'vm.overcommit_memory=2' >> /etc/sysctl.d/31-overcommit.conf
      3. sysctl -p /etc/sysctl.d/31-overcommit.conf"
}



# Function to check swap:
function swap_check() {
    local swap_mb
    swap_mb=$(awk '/^SwapTotal/ {print int($2 / 1024)}' /proc/meminfo)

    if [[ "$swap_mb" -gt 0 ]]; then
        echo
        echo -e "✅  ${GREEN}Swap: ${swap_mb} MB.${RESET}"
        return 0
    fi

    echo
    echo -e "⛔  ${YELLOW}There is no swap.${RESET}"
    manual_step "Swap: without it Linux kills a process at once when the memory runs out. Add a small one on the OS disk (example: 2 GB):
      1. dd if=/dev/zero of=/swapfile bs=1M count=2048 && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
      2. echo '/swapfile none swap defaults 0 0' >> /etc/fstab && systemctl daemon-reload
      (With swappiness 1 it is used only when the memory is almost full)"
}



# Function to check NUMA (big VMs have more than one memory node):
function numa_check() {
    local nodes
    nodes=$(find /sys/devices/system/node -maxdepth 1 -name 'node[0-9]*' 2>/dev/null | wc -l)

    if [[ "$nodes" -le 1 ]]; then
        echo
        echo -e "✅  ${GREEN}NUMA: 1 memory node - nothing to configure.${RESET}"
        return 0
    fi

    echo
    echo -e "⛔  ${YELLOW}NUMA: ${nodes} memory nodes.${RESET}"
    if [[ "$DB_TYPE" == "mysql" ]]; then
        manual_step "NUMA (${nodes} nodes): one node can fill up and swap while the other has free memory. Set innodb_numa_interleave=ON in my.cnf (restart). Check: numastat -p mysqld"
    else
        manual_step "NUMA (${nodes} nodes): one node can fill up while the other has free memory. Keep vm.zone_reclaim_mode=0 (now: $(cat /proc/sys/vm/zone_reclaim_mode 2>/dev/null)). Check: numastat -p postgres"
    fi
}



# Function to check TuneD (its profile can change the same settings as this script):
function tuned_check() {
    local profile

    if ! systemctl is-active tuned &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}TuneD is not running.${RESET}"
        return 0
    fi

    profile=$(tuned-adm active 2>/dev/null | sed -n 's/^Current active profile: //p')
    echo
    echo -e "⛔  ${YELLOW}TuneD is running (Profile: ${profile:-none}).${RESET}"
    manual_step "TuneD (Profile: ${profile:-none}) can change THP / swappiness / read-ahead at boot. Run --system_report after a reboot.
      If a value is different: systemctl disable --now tuned"
}



# Function to check the Percona telemetry (installed together with Percona Server):
function percona_telemetry_check() {
    if ! systemctl is-active percona-telemetry-agent &>/dev/null && ! systemctl is-enabled percona-telemetry-agent &>/dev/null; then
        echo
        echo -e "✅  ${GREEN}Percona telemetry is not running.${RESET}"
        return 0
    fi

    echo
    echo -e "⛔  ${YELLOW}Percona telemetry is running.${RESET}"
    manual_step "Percona telemetry sends usage data about this server to Percona. To turn it off:
      1. systemctl disable --now percona-telemetry-agent
      2. percona_telemetry_disable=1 under [mysqld] in my.cnf (at the next restart MySQL stops collecting the data)"
}



# TO DO LIST: 





##########################################################################################################################################################
#                     Main script logic                           Main script logic                               Main script logic                      #
##########################################################################################################################################################

# Function to stop with an error message and the help:
function argument_error() {
    echo
    echo -e "╰┈➤   ${RED}Error: $1${RESET}"
    show_help
    exit 1
}

# Main Script Logic Function:
function main() {
    local action="" result=0

    # Read the arguments (one action + options):
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --report|--fix|--mysql_versions|--postgresql_versions|--system_report|--system_configure|--update|--help)
                [[ -z "$action" ]] || argument_error "Only one action is allowed ($action or $1)."
                action="$1"
                shift
                ;;
            --db)
                DB_TYPE="${2:-}"
                [[ "$DB_TYPE" == "mysql" || "$DB_TYPE" == "postgresql" ]] || argument_error "--db must be mysql or postgresql."
                shift 2
                ;;
            --data_dir)
                DATA_DIR="${2:-}"
                [[ -d "$DATA_DIR" ]] || argument_error "--data_dir: directory '$DATA_DIR' does not exist."
                shift 2
                ;;
            *)
                argument_error "Invalid argument '$1'."
                ;;
        esac
    done

# Main Script Logic Based on the Argument Provided:
    case "$action" in
        --report)
            print_vm_details
            check_epel_repo || result=1
            check_installed_packages || result=1
            check_system_updates || result=1
            ;;
        --fix)
            require_root "install packages" || exit 1
            dnf_config || result=1    # First: the packages below (and the DB later) are installed with our DNF settings
            install_epel_repo || result=1
            install_missing_packages || result=1
            ;;
        --mysql_versions)
            mysql_versions || result=1
            ;;
        --postgresql_versions)
            postgresql_versions || result=1
            ;;
        --system_report)
            [[ -n "$DB_TYPE" ]] || argument_error "$action needs --db mysql or --db postgresql."
            check_system_config || result=1
            ;;
        --system_configure)
            [[ -n "$DB_TYPE" ]] || argument_error "$action needs --db mysql or --db postgresql."
            fix_system_config || result=1
            ;;
        --update)
            update_system || result=1
            ;;
        --help)
            show_help
            ;;
        *)
            argument_error "An action is required."
            ;;
    esac

    # Exit code: 0 = all OK / 1 = something is not OK
    exit $result
}

# Call the main function with the provided arguments:
main "$@"
