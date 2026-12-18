#!/bin/bash
# shellcheck shell=bash
# shellcheck disable=SC2155  # Allow 'local var=$(...)' style across the script

# Developed by: Dániel Némethy (nemethy@moderato.hu)
# Assisted iteratively by AI automation (Cline with Qwen 3.7-max; GitHub Copilot with Claude Sonnet) per documented prompts.
# Last Updated: 2026-11-16

# MIT licensing
# Purpose:
# This script replicates and updates repositories from installed packages
# and synchronizes it with a shared repository, handling updates and cleanup of
# local repositories. Optimized for performance with intelligent caching.

# Lightweight, production-focused version.

# Script version

VERSION="2.4.38"
# Bash version guard (requires >= 4 for associative arrays used extensively)
if [[ -z "${MYREPO_BASH_VERSION_CHECKED:-}" ]]; then
    MYREPO_BASH_VERSION_CHECKED=1
    if (( BASH_VERSINFO[0] < 4 )); then
        echo -e "\e[31m❌ Bash 4+ required (found ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}). Aborting.\e[0m" >&2
        exit 1
    fi
fi

# Default Configuration (can be overridden by myrepo.cfg)
LOCAL_REPO_PATH="${LOCAL_REPO_PATH:-/repo}"  # Allow external override for testing/isolated runs
SHARED_REPO_PATH="/mnt/hgfs/ForVMware/ol9_repos"
MANUAL_REPOS=("ol9_edge"
    "ol9_oracle_instantclient")  # Array for manually managed repositories (not downloadable via DNF)
LOCAL_RPM_SOURCES=()  # Array for local RPM source directories
CLEANUP_KEEP_PACKAGES=()  # Exact repo|name|epoch|version|release|arch exceptions
DEBUG_LEVEL=${DEBUG_LEVEL:-1}
PLAIN_MODE=${PLAIN_MODE:-0}  # 1 = disable emojis & colors in log output (plain tokens)
# Early pre-scan of arguments for plain mode so even initial configuration logs honor it
if [[ $PLAIN_MODE -eq 0 ]]; then
    for __arg in "$@"; do
        case "$__arg" in
            --plain|--no-emoji|--plain-output)
                PLAIN_MODE=1; break;;
        esac
    done
fi
# Debug level semantic constants (use in place of raw numbers when adding new log lines)
DEBUG_LVL_INFO=1        # Important high-level informational events
DEBUG_LVL_DETAIL=2      # Detailed operational messages (default verbose mode)
DEBUG_LVL_VERBOSE=3     # Very verbose diagnostic messages
# Reference debug level constants once to satisfy static analyzers (SC2034 false positives)
[[ -n "${DEBUG_LVL_INFO}" && -n "${DEBUG_LVL_DETAIL}" && -n "${DEBUG_LVL_VERBOSE}" ]] || true # refs for analyzers
# (Former DEBUG_LVL_TRACE=4 removed; deepest diagnostics now use DEBUG_LVL_VERBOSE)
DRY_RUN=${DRY_RUN:-0}
MAX_PACKAGES=${MAX_PACKAGES:-0}
MAX_CHANGED_PACKAGES=${MAX_CHANGED_PACKAGES:--1}
SYNC_ONLY=${SYNC_ONLY:-0}
NO_SYNC=${NO_SYNC:-0}
SYNC_MODE=${SYNC_MODE:-local}  # local=sync to SHARED_REPO_PATH, remote=push via built-in rsync flow
REMOTE_SYNC_HOST=${REMOTE_SYNC_HOST:-}
REMOTE_SYNC_USER=${REMOTE_SYNC_USER:-}
REMOTE_SYNC_SOURCE_BASE=${REMOTE_SYNC_SOURCE_BASE:-}
REMOTE_SYNC_TARGET_BASE=${REMOTE_SYNC_TARGET_BASE:-}
REMOTE_SYNC_MAPPING_FILE=${REMOTE_SYNC_MAPPING_FILE:-}
REMOTE_SYNC_TARGET_STYLE=${REMOTE_SYNC_TARGET_STYLE:-gitbash}  # gitbash|cygwin|unix
REMOTE_SYNC_REMOTE_OS=${REMOTE_SYNC_REMOTE_OS:-windows}  # windows|unix
REMOTE_SYNC_SSH_OPTS=${REMOTE_SYNC_SSH_OPTS:-"-o ServerAliveInterval=60 -o ServerAliveCountMax=10"}
REMOTE_SYNC_TIMEOUT=${REMOTE_SYNC_TIMEOUT:-300}  # rsync timeout in seconds (0 = no timeout)
REMOTE_SYNC_PROTOCOL=${REMOTE_SYNC_PROTOCOL:-}   # rsync protocol version (empty = auto-negotiate)
REMOTE_SYNC_MAX_RETRIES=${REMOTE_SYNC_MAX_RETRIES:-2}  # retry count for transient rsync failures
NO_METADATA_UPDATE=${NO_METADATA_UPDATE:-0}  # Skip repository metadata updates (createrepo_c)
PARALLEL=${PARALLEL:-6}
EXCLUDE_REPOS=""
REPOS=""
REPO_OS_MAJOR=${REPO_OS_MAJOR:-}
NAME_FILTER=""
FULL_REBUILD=${FULL_REBUILD:-0}
LOG_DIR=${LOG_DIR:-"/var/log/myrepo"}
SET_PERMISSIONS=${SET_PERMISSIONS:-0}
REFRESH_METADATA=${REFRESH_METADATA:-0}
MODULE_STREAMS=${MODULE_STREAMS:-}
DNF_SERIAL=${DNF_SERIAL:-0}
# Self-test mode (diagnostic JSON output)
SELF_TEST=${SELF_TEST:-0}
JSON_SUMMARY=${JSON_SUMMARY:-0}
# ELEVATE_COMMANDS is now automatically detected based on execution context:
# - When running as root (EUID=0): Uses 'dnf' directly 
# - When running under sudo (SUDO_USER set): Uses 'dnf' directly
# - When running as user: Uses 'sudo dnf' automatically
# - Manual override in config: Set to 0 to disable sudo usage (not recommended unless running as root)
# - The script intelligently detects multiple privilege escalation scenarios
ELEVATE_COMMANDS=${ELEVATE_COMMANDS:-1}  # 1=auto-detect (default), 0=never use sudo
CACHE_MAX_AGE=${CACHE_MAX_AGE:-14400}  # 4 hours cache validity (in seconds)
MIN_FREE_SPACE_MB=${MIN_FREE_SPACE_MB:-2048}  # Minimum free space required under LOCAL_REPO_PATH (MB)
CLEANUP_UNINSTALLED=${CLEANUP_UNINSTALLED:-1}  # Remove uninstalled packages and verified superseded copies
USE_PARALLEL_COMPRESSION=${USE_PARALLEL_COMPRESSION:-1}  # Enable parallel compression for createrepo
SHARED_CACHE_PATH=${SHARED_CACHE_PATH:-"/var/cache/myrepo"}  # Shared cache directory for root/user access

# DNF command array (declared early so initialization call works when sourced in tests)
declare -a DNF_CMD  # Global array holding the dnf invocation (sudo dnf | dnf)

# Helper: populate DNF_CMD array (safe, quoted usage everywhere)
function get_dnf_cmd() {
    if [[ $EUID -eq 0 ]] || [[ -n "${SUDO_USER:-}" ]] || [[ -w /root ]]; then
        DNF_CMD=(dnf)
    elif [[ ${ELEVATE_COMMANDS:-1} -eq 1 ]]; then
        DNF_CMD=(sudo dnf)
    else
        DNF_CMD=(dnf)
    fi
}

# Self-test routine: validates environment and outputs JSON summary then exits.
function run_self_test() {
    local ok=1
    local failures=()
    local json
    local required_cmds=(dnf rpm createrepo_c createrepo rsync find awk sed grep sort uniq tee xargs)

    # Collect command availability
    declare -A cmd_status=()
    for c in "${required_cmds[@]}"; do
        if command -v "$c" >/dev/null 2>&1; then
            cmd_status[$c]=1
        else
            cmd_status[$c]=0
            failures+=("missing_command:$c")
            ok=0
        fi
    done

    # Bash version
    local bash_ok=0
    if (( BASH_VERSINFO[0] >= 4 )); then
        bash_ok=1
    else
        failures+=("bash_version_too_old:${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}")
        ok=0
    fi

    # Privilege / sudo test (non-fatal unless elevation required later)
    local sudo_mode
    if [[ $EUID -eq 0 ]]; then
        sudo_mode="root"
    else
        if command -v sudo >/dev/null 2>&1; then
            if timeout "${SUDO_TEST_TIMEOUT:-5}" sudo -n true 2>/dev/null; then
                sudo_mode="sudo-nopass"
            else
                sudo_mode="sudo-pass"
            fi
        else
            sudo_mode="no-sudo"
        fi
    fi

    # Path writability checks
    local paths=("$LOCAL_REPO_PATH" "$SHARED_CACHE_PATH")
    local path_json_entries=()
    for p in "${paths[@]}"; do
        [[ -z "$p" ]] && continue
        local writable=0 exists=0
        if [[ -d "$p" ]]; then
            exists=1
            if [[ -w "$p" ]]; then writable=1; fi
        else
            exists=0
            writable=0
            failures+=("missing_dir:$p")
            ok=0
        fi
        # Attempt a touch test if supposed writable
        if [[ $exists -eq 1 && $writable -eq 1 ]]; then
            local tf="$p/.myrepo_selftest_$$"
            if ( : >"$tf" ) 2>/dev/null; then
                rm -f "$tf" || true
            else
                writable=0
                failures+=("not_writable:$p")
                ok=0
            fi
        fi
        path_json_entries+=("{\"path\":\"$p\",\"exists\":$exists,\"writable\":$writable}")
    done

    # DNF basic query test (lightweight)
    local dnf_query_ok=0
    if command -v dnf >/dev/null 2>&1; then
    if timeout "${DNF_QUERY_TIMEOUT:-10}" dnf -q repolist >/dev/null 2>&1; then
            dnf_query_ok=1
        else
            failures+=("dnf_query_failed")
            ok=0
        fi
    fi

    # Build command status JSON fragment
    local cmd_entries=()
    for k in "${!cmd_status[@]}"; do
        cmd_entries+=("{\"name\":\"$k\",\"present\":${cmd_status[$k]}}")
    done

    # Failures JSON array
    local failures_json="[]"
    if ((${#failures[@]} > 0)); then
        local f_json_parts=()
        for f in "${failures[@]}"; do
            f_json_parts+=("\"$f\"")
        done
        failures_json="[${f_json_parts[*]}]"
    fi

    json=$(printf '{"version":"%s","ok":%s,"bash_ok":%s,"dnf_query_ok":%s,"sudo_mode":"%s","commands":[%s],"paths":[%s],"failures":%s}\n' \
        "$VERSION" "$ok" "$bash_ok" "$dnf_query_ok" "$sudo_mode" \
        "${cmd_entries[*]}" "${path_json_entries[*]}" "$failures_json")

    echo "$json"
    # Exit status 0 if ok else 2 (distinct from general errors)
    if (( ok )); then
        exit 0
    else
        exit 2
    fi
}

# Initialize DNF_CMD early so later functions have a populated command array
get_dnf_cmd

# Timeout configuration (in seconds)
DNF_QUERY_TIMEOUT=${DNF_QUERY_TIMEOUT:-60}    # Timeout for basic DNF queries
DNF_CACHE_TIMEOUT=${DNF_CACHE_TIMEOUT:-120}   # Timeout for DNF cache building operations
DNF_DOWNLOAD_TIMEOUT=${DNF_DOWNLOAD_TIMEOUT:-1800}  # Timeout for DNF download operations (30 minutes)
SUDO_TEST_TIMEOUT=${SUDO_TEST_TIMEOUT:-10}    # Timeout for sudo test commands
DNF_CACHE_DIR=${DNF_CACHE_DIR:-/var/cache/dnf} # Where dnf keeps its own repo metadata cache (source of fresh module metadata)
MODULE_ARTIFACT_NEGATIVE_CACHE_TTL=${MODULE_ARTIFACT_NEGATIVE_CACHE_TTL:-604800} # Seconds to skip known-unavailable module artifacts (default: 7 days)
MODULE_ARTIFACT_NEGATIVE_CACHE_SUFFIX=${MODULE_ARTIFACT_NEGATIVE_CACHE_SUFFIX:-module-artifact-missing.cache}

# Performance and monitoring configuration
PROGRESS_REPORT_INTERVAL=${PROGRESS_REPORT_INTERVAL:-50}  # Report progress every N packages
PROGRESS_UPDATE_INTERVAL=${PROGRESS_UPDATE_INTERVAL:-30}  # Update interval for progress heartbeats (seconds)
PROGRESS_OVERLAY=${PROGRESS_OVERLAY:-1}  # 1=overwrite single line for progress/stats when TTY
CONFIG_FILE_MAX_LINES=${CONFIG_FILE_MAX_LINES:-500}       # Maximum lines to read from config file
MAX_PARALLEL_DOWNLOADS=${MAX_PARALLEL_DOWNLOADS:-8}       # DNF parallel downloads
DNF_RETRIES=${DNF_RETRIES:-2}                             # DNF retry attempts
DEBUG_FILE_LIST_THRESHOLD=${DEBUG_FILE_LIST_THRESHOLD:-10} # Show file list if repo has fewer RPMs than this
DEBUG_FILE_LIST_COUNT=${DEBUG_FILE_LIST_COUNT:-5}          # Number of files to show in debug list

# Unified batch size configuration
BATCH_SIZE=${BATCH_SIZE:-50}              # Primary batch size used for downloads, rpm metadata queries and removals
FORCE_REDOWNLOAD=${FORCE_REDOWNLOAD:-0}    # 1 = remove existing RPM before downloading; 0 = keep until new file succeeds

# Progress reporting thresholds (configurable to avoid hardcoded magic numbers)
LARGE_BATCH_THRESHOLD=${LARGE_BATCH_THRESHOLD:-200}       # Threshold for large batch progress reporting
PROGRESS_BATCH_THRESHOLD=${PROGRESS_BATCH_THRESHOLD:-50}  # Threshold for periodic progress updates
PACKAGE_LIST_THRESHOLD=${PACKAGE_LIST_THRESHOLD:-100}     # Threshold for package list display in logs
ETA_DISPLAY_THRESHOLD=${ETA_DISPLAY_THRESHOLD:-60}        # Threshold for displaying ETA in minutes vs seconds

# Directory permissions (configurable)
DEFAULT_DIR_PERMISSIONS=${DEFAULT_DIR_PERMISSIONS:-755}   # Default directory permissions (octal)
SHARED_CACHE_PERMISSIONS=${SHARED_CACHE_PERMISSIONS:-1777} # Shared cache directory permissions (sticky bit)
CACHE_FILE_PERMISSIONS=${CACHE_FILE_PERMISSIONS:-644}    # Cache file permissions (readable by all)

# Common Oracle Linux 9 repositories (for fallback repository detection)
declare -a REPOSITORIES=(
    "ol9_baseos_latest"
    "ol9_appstream"
    "ol9_codeready_builder"
    "ol9_developer_EPEL"
    "ol9_developer"
    "ol9_edge"
    "ol9_oracle_instantclient"
)

# Formatting constants (matching original script)
PADDING_LENGTH=30  # Default padding length for repository names

# Summary table formatting constants
TABLE_REPO_WIDTH=$PADDING_LENGTH  # Repository name column width
TABLE_NEW_WIDTH=6                 # New packages column width
TABLE_UPDATE_WIDTH=6              # Update packages column width  
TABLE_EXISTS_WIDTH=6              # Existing packages column width
TABLE_STATUS_WIDTH=8              # Status column width
TABLE_METADATA_WIDTH=9            # Metadata update result column width (metadata summary table)
TABLE_ARTIFACTS_WIDTH=9           # Module artifacts fetched column width (metadata summary table)

# Statistics tracking arrays
declare -A stats_new_count
declare -A stats_update_count  
declare -A stats_exists_count
declare -A GLOBAL_ENABLED_REPOS_CACHE  # Populated once; reused by is_repo_enabled
GLOBAL_ENABLED_REPOS_CACHE_POPULATED=0

# Failed downloads tracking arrays
declare -A failed_downloads
declare -A failed_download_reasons
# Unknown packages tracking arrays (packages not found in any repository)
declare -A unknown_packages
declare -A unknown_package_reasons
 # Track repositories whose RPM contents changed (new/update/download/removal) to limit metadata updates
declare -A CHANGED_REPOS  # Repos with added/updated/removed RPMs this run
# stats arrays intentionally referenced indirectly (SC2034 suppressed globally)

# Cache for repository package metadata (like original script)
declare -A available_repo_packages
declare -A repo_package_lookup  # key: package signature name|epoch|version|release|arch -> repo

# Index of RPMs stored under non-NEVRA filenames (e.g. gh_2.98.0_linux_amd64.rpm).
# Third-party repos may publish upstream artifact names, so filename matching alone
# would classify these as NEW on every run and re-download them endlessly.
declare -A NONCANONICAL_RPM_VERSION  # key: repo_path|name|arch -> version-release
declare -A NONCANONICAL_RPM_EPOCH    # key: repo_path|name|arch -> epoch
declare -A NONCANONICAL_RPM_SCANNED  # key: repo_path -> 1 once indexed

# Module metadata (modules.yaml) harvested from DNF's own repo cache while
# build_repo_cache() talks to upstream. Populated once per repo per run so
# update_repository_metadata() can refresh modular repodata from the same
# upstream sync instead of re-touching /var/cache/dnf on its own later.
declare -A REPO_MODULE_METADATA_SOURCE  # key: repo_name -> path to cached modules.yaml*

# Count of module artifact RPMs fetched via download_module_artifact_rpms().
# These keep upstream modulemd artifact NEVRAs resolvable and are reported
# separately from the package sync summary, since they are not part of the
# installed-package NEW/UPDATE/EXISTS accounting.
MODULE_ARTIFACT_DOWNLOAD_TOTAL=0

# Per-repo metadata-update phase results, populated by update_all_repository_metadata()
# and rendered as its own summary table (mirrors the package-sync summary table).
declare -A METADATA_REPO_STATUS      # key: repo_name -> "Updated" | "Failed"
declare -A METADATA_REPO_ARTIFACTS   # key: repo_name -> module artifact RPMs fetched for that repo

# Helper to reference rarely-touched associative arrays so static analyzers (SC2034) see legitimate use.
function _touch_internal_state_refs() { : "${#stats_new_count[@]}${#stats_update_count[@]}${#stats_exists_count[@]}${#failed_downloads[@]}${#failed_download_reasons[@]}${#unknown_packages[@]}${#unknown_package_reasons[@]}${#CHANGED_REPOS[@]}${#available_repo_packages[@]}${#REPO_MODULE_METADATA_SOURCE[@]}${#METADATA_REPO_STATUS[@]}${#METADATA_REPO_ARTIFACTS[@]}"; }

### Function Definitions ###
#
# Grouped by dependency layers (low-level -> mid-level -> high-level orchestration)
# 1. Core utilities & logging (no internal dependencies)
# 2. Environment / path helpers & validation
# 3. Metadata & status helpers (use core + env helpers)
# 4. Classification & batching logic (use status helpers)
# 5. Download, cache, cleanup, sync logic (use batching + helpers)
# 6. Reporting & summary (depend on collected state)
# 7. Main orchestration (glues everything; guarded for sourcing in tests)
#
# NOTE: We no longer force strict alphabetical ordering—functions live in the
#       section matching their dependency level. When adding a new function,
#       pick the lowest section that satisfies its dependencies. This reduces
#       required future movement though some relocation may still occur when
#       refactoring layers.

###############################
# 1. CORE UTILITIES & LOGGING #
###############################

# Align repository names (kept lightweight & pure)
function align_repo_name() {
    local repo_name="$1"
    printf "%-${PADDING_LENGTH}s" "$repo_name"
}

# Simple logging function with colors (moved early so all later funcs can use it)
function log() {
    local level="$1"; shift
    local message="$1"; shift || true
    local min_debug_threshold=""  # Optional numeric debug threshold
    if [[ $# -gt 0 ]]; then
        min_debug_threshold="$1"
    fi

    # Threshold gating
    if [[ -n "$min_debug_threshold" && "$level" == "D" ]]; then
        (( DEBUG_LEVEL < min_debug_threshold )) && return 0
    elif [[ -n "$min_debug_threshold" && "$level" == "I" ]]; then
        (( DEBUG_LEVEL < min_debug_threshold )) && return 0
    fi

    # Determine if message already starts with ANY emoji/symbol we consider a user-supplied indicator.
    # If so, we will NOT prepend a standardized emoji (respect custom markers).
    local has_leading_emoji=0
    local -a KNOWN_EMOJI_PREFIXES=(
        "📦" "📥" "🔄" "🧹" "📋" "🔍" "📊" "🗑️" "💡" "📁" "✅" "⏳" "⚠️" "❌" "📘"
    )
    for _e in "${KNOWN_EMOJI_PREFIXES[@]}"; do
        if [[ $message == "${_e} "* ]]; then
            has_leading_emoji=1; break
        fi
    done

    local prefix=""
    if [[ $has_leading_emoji -eq 0 ]]; then
        case "$level" in
            E) prefix="❌" ;;
            W) prefix="⚠️" ;;
            I)
                if [[ $message =~ ^(Starting|Processing|Downloading|Building|Syncing|Entering|Still\ downloading|Caching|Cleaning|Checking) ]]; then
                    prefix="⏳"
                elif [[ $message =~ (Successfully|Completed|successfully|Cache\ built|Created|Updated|Removed|Done) ]]; then
                    prefix="✅"
                else
                    prefix="📘"
                fi
                ;;
            D) prefix="" ;;
            *) prefix="📘" ;;
        esac
    fi

    local color=""
    case "$level" in
        E) color="\e[31m" ;; # error
        W) color="\e[33m" ;; # warning
        I) color="\e[32m" ;; # info (general)
        D) color="\e[36m" ;; # debug
        *) color="\e[37m" ;;
    esac

    # Prepend standardized emoji (omit for debug if empty message)
    if [[ $PLAIN_MODE -eq 1 ]]; then
        # Map levels/emojis to plain tokens
        local token="INFO"
        case "$level" in
            E) token="ERR" ;;
            W) token="WARN" ;;
            I)
                if [[ $prefix == "✅" ]]; then token="OK"; else token="INFO"; fi ;;
            D) token="DBG" ;;
        esac
        # Strip any auto-chosen emoji from start of message to avoid duplication
        if [[ -n "$prefix" ]]; then
            message="${message#"${prefix}" }"
        fi
        message="$token $message"
        echo -e "[$(date '+%H:%M:%S')] [$level] $message" >&2
        return 0
    fi

    if [[ -n "$prefix" ]]; then
        message="$prefix $message"
    fi
    echo -e "${color}[$(date '+%H:%M:%S')] [$level] $message\e[0m" >&2
}

# Print helper that clears any in-place progress overlay before emitting output.
function progress_safe_echo() {
    if [[ $PROGRESS_OVERLAY -eq 1 && -t 1 ]]; then
        printf "\r\e[K"
    fi
    echo -e "$@"
}


# Safe removal helper: refuses to act on empty, root, or single-slash-like targets.
function safe_rm_rf() {
    # Contract:
    #   Input: path to remove recursively.
    #   Safety: rejects empty, root-like, relative parent targets; confines to LOCAL_REPO_PATH or SHARED_CACHE_PATH.
    #   Elevation: automatically uses sudo when ELEVATE_COMMANDS=1.
    #   Returns 0 on success (or path absent), 1 on refusal/error.
    local target="$1"
    [[ -z "$target" ]] && { log "E" "Refusing to remove empty path (safe_rm_rf)"; return 1; }
    case "$target" in
        "/"|"/*"|"."|"..") log "E" "Refusing unsafe removal target: $target"; return 1;;
    esac
    if [[ ! -e "$target" ]]; then
        log "D" "safe_rm_rf: Path not present (nothing to do): $target" 3
        return 0
    fi
    if [[ "$target" != "$LOCAL_REPO_PATH"/* && "$target" != "$SHARED_CACHE_PATH"/* ]]; then
        log "W" "Skipping removal outside managed roots: $target" 1
        return 1
    fi
    local cmd=(rm -rf -- "$target")
    if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
        cmd=(sudo "${cmd[@]}")
    fi
    if "${cmd[@]}" 2>/dev/null; then
        log "D" "safe_rm_rf: Removed $target" 3
        return 0
    else
        log "E" "safe_rm_rf: Failed to remove $target" 1
        return 1
    fi
}

# Version comparison helper (moved up so status helpers can rely on it)
function version_is_newer() {
    local version1="$1"
    local version2="$2"
    local ver1="${version1%-*}"  # before last dash
    local rel1="${version1##*-}" # after last dash
    local ver2="${version2%-*}"
    local rel2="${version2##*-}"
    if [[ -n ${MYREPO_BREAK_VERSION+x} && -z ${MYREPO_TEST_BREAK_VERSION+x} ]]; then export MYREPO_TEST_BREAK_VERSION=$MYREPO_BREAK_VERSION; fi
    if [[ -n ${MYREPO_BREAK_VERSION_COUNT+x} && -z ${MYREPO_TEST_BREAK_VERSION_COUNT+x} ]]; then export MYREPO_TEST_BREAK_VERSION_COUNT=$MYREPO_BREAK_VERSION_COUNT; fi
    if [[ ${MYREPO_TEST_BREAK_VERSION:-0} -eq 1 ]]; then
        local left_count=${MYREPO_TEST_BREAK_VERSION_COUNT:-5}
        if (( left_count > 0 )); then
            read -rp "[BREAK version_is_newer #$((MYREPO_TEST_BREAK_VERSION_COUNT-left_count+1))] $ver1-$rel1 vs $ver2-$rel2 (Enter step, c=continue, q=quit) > " _brk
            case "$_brk" in
                q|Q) echo "Aborted by user at version_is_newer" >&2; exit 1 ;;
                c|C) export MYREPO_TEST_BREAK_VERSION=0 ;;
            esac
            left_count=$((left_count-1))
            export MYREPO_TEST_BREAK_VERSION_COUNT=$left_count
            (( left_count == 0 )) && export MYREPO_TEST_BREAK_VERSION=0
        fi
    fi
    log "D" "Version comparison: $ver1-$rel1 vs $ver2-$rel2" $DEBUG_LVL_VERBOSE

    # Normalization: strip trailing .0 segments (treat 1.0 == 1)
    local nver1="$ver1" nver2="$ver2"
    while [[ $nver1 == *.0 ]]; do nver1=${nver1%*.0}; done
    while [[ $nver2 == *.0 ]]; do nver2=${nver2%*.0}; done

    local comparison_result
    if command -v rpm >/dev/null 2>&1; then
        comparison_result=$(rpm --eval "%{lua: print(rpm.vercmp('$ver1', '$ver2'))}" 2>/dev/null)
        if [[ $? -eq 0 && -n "$comparison_result" ]]; then
            # If rpm says greater but only due to trailing .0 difference, downgrade to equal
            if [[ $comparison_result == 1 && $nver1 == "$nver2" ]]; then
                comparison_result=0
            fi
            case "$comparison_result" in
                1)
                    log "D" "RPM vercmp: $ver1 > $ver2 (post-normalization)" $DEBUG_LVL_VERBOSE; return 0 ;;
                0)
                    # Releases: treat differing distro suffix .elX as equal if numeric core same
                    local core_rel1 core_rel2
                    core_rel1=${rel1%%.el*}
                    core_rel2=${rel2%%.el*}
                    # Extract leading numeric chunk for numeric compare fallback
                    local rel1_num_only rel2_num_only
                    rel1_num_only=$(echo "$core_rel1" | grep -Eo '^[0-9]+' || echo 0)
                    rel2_num_only=$(echo "$core_rel2" | grep -Eo '^[0-9]+' || echo 0)
                    if [[ $rel1_num_only -gt $rel2_num_only ]]; then
                        log "D" "RPM rel compare (numeric core): $rel1 > $rel2" $DEBUG_LVL_VERBOSE; return 0
                    elif [[ $rel1_num_only -lt $rel2_num_only ]]; then
                        log "D" "RPM rel compare (numeric core): $rel1 < $rel2" $DEBUG_LVL_VERBOSE; return 1
                    else
                        # Numeric cores equal: treat .el* differences as equal (not newer)
                        return 1
                    fi ;;
                -1)
                    log "D" "RPM vercmp: $ver1 < $ver2" $DEBUG_LVL_VERBOSE; return 1 ;;
            esac
        fi
    fi
    IFS='.' read -ra ver1_parts <<< "$ver1"
    IFS='.' read -ra ver2_parts <<< "$ver2"
    local max_parts=$((${#ver1_parts[@]} > ${#ver2_parts[@]} ? ${#ver1_parts[@]} : ${#ver2_parts[@]}))
    for ((i=0; i<max_parts; i++)); do
        local part1=${ver1_parts[i]:-0}
        local part2=${ver2_parts[i]:-0}
        local num1=${part1//[^0-9]*/}; num1=${num1:-0}
        local num2=${part2//[^0-9]*/}; num2=${num2:-0}
        if [[ $num1 -gt $num2 ]]; then
            log "D" "Simple comparison: $version1 > $version2 (part $i)" $DEBUG_LVL_VERBOSE; return 0
        elif [[ $num1 -lt $num2 ]]; then
            log "D" "Simple comparison: $version1 < $version2 (part $i)" $DEBUG_LVL_VERBOSE; return 1
        fi
    done
    local rel1_num=${rel1//[^0-9]*/}; rel1_num=${rel1_num:-0}
    local rel2_num=${rel2//[^0-9]*/}; rel2_num=${rel2_num:-0}
    if [[ $rel1_num -gt $rel2_num ]]; then
        log "D" "Simple comparison: $version1 > $version2 (release)" $DEBUG_LVL_VERBOSE; return 0
    else
        log "D" "Simple comparison: $version1 <= $version2 (release)" $DEBUG_LVL_VERBOSE; return 1
    fi
}

function compare_package_evr() {
    local epoch1="$1" version1="$2" release1="$3"
    local epoch2="$4" version2="$5" release2="$6" comparison
    if [[ ! "$epoch1" =~ ^[0-9]+$ || ! "$epoch2" =~ ^[0-9]+$ ||
          ! "$version1" =~ ^[[:alnum:]._+~^]+$ || ! "$version2" =~ ^[[:alnum:]._+~^]+$ ||
          ! "$release1" =~ ^[[:alnum:]._+~^]+$ || ! "$release2" =~ ^[[:alnum:]._+~^]+$ ]]; then
        log "E" "Invalid package metadata for RPM version comparison"
        return 1
    fi
    if ! comparison=$(rpm --eval "%{lua: local a=tonumber('$epoch1'); local b=tonumber('$epoch2'); local c=0; if a~=b then if a>b then c=1 else c=-1 end else c=rpm.vercmp('$version1','$version2'); if c==0 then c=rpm.vercmp('$release1','$release2') end end; print(c)}") ||
       [[ ! "$comparison" =~ ^(-1|0|1)$ ]]; then
        log "E" "Could not compare RPM package versions"
        return 1
    fi
    printf '%s\n' "$comparison"
}

# Guard helper: clamp possibly decremented counters to zero (defensive)
function _clamp_non_negative() {
    local -n ref=$1
    if (( ref < 0 )); then
        ref=0
    fi
}

# (Analyzer helper defined once above)

###############################
# 2. ENV/PATH HELPERS & VALID #
###############################

# Simplified batch download without complex performance tracking
function batch_download_packages() {
    local -A repo_packages
    while IFS='|' read -r repo_name package_name epoch package_version package_release package_arch; do
    # Skip blank/malformed
    [[ -z "$repo_name" || "$repo_name" == "getPackage" ]] && continue
        if [[ " ${MANUAL_REPOS[*]} " == *" $repo_name "* ]]; then
            log "I" "   Skipping manual repo: $package_name (from $repo_name - manual repositories are not downloadable)" 1
            continue
        fi
        local repo_path
        repo_path=$(get_repo_path "$repo_name")
        if [[ ! -d "$repo_path" ]]; then
            mkdir -p "$repo_path" 2>/dev/null || {
                if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                    if sudo mkdir -p "$repo_path" 2>/dev/null; then
                        sudo chown "$USER:$USER" "$repo_path" 2>/dev/null || true
                        chmod "$DEFAULT_DIR_PERMISSIONS" "$repo_path" 2>/dev/null || true
                    fi
                fi
            }
        fi
        if [[ -d "$repo_path" && $FORCE_REDOWNLOAD -eq 1 ]]; then
            local exact_package_file="${repo_path}/${package_name}-${package_version}-${package_release}.${package_arch}.rpm"
            if [[ -f "$exact_package_file" ]]; then
                log "D" "Pre-removing existing (FORCE_REDOWNLOAD=1): ${package_name}-${package_version}-${package_release}.${package_arch}.rpm" 2
                if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                    sudo rm -f "$exact_package_file" 2>/dev/null || true
                else
                    rm -f "$exact_package_file" 2>/dev/null || true
                fi
            fi
        fi
        local package_spec="${package_name}-${epoch}:${package_version}-${package_release}.${package_arch}"
        repo_packages["$repo_path|$repo_name"]+="$package_spec "
    done
    local total_packages_to_download=0
    for repo_key in "${!repo_packages[@]}"; do
        local package_count; package_count=$(echo "${repo_packages[$repo_key]}" | wc -w)
        total_packages_to_download=$((total_packages_to_download + package_count))
    done
    log "I" "📦 Processing $total_packages_to_download packages across ${#repo_packages[@]} repositories..."
    if [[ $total_packages_to_download -gt $LARGE_BATCH_THRESHOLD ]]; then
        log "I" "🔄 Large batch detected ($total_packages_to_download packages) - progress updates every ${PROGRESS_UPDATE_INTERVAL}s"
    fi
    local global_downloaded=0
    local current_repo=0
    for repo_key in "${!repo_packages[@]}"; do
    local repo_path="${repo_key%|*}"
    local repo_name="${repo_key#*|}"
    local packages="${repo_packages[$repo_key]}"
        [[ -z "$packages" ]] && continue
        ((current_repo++))
    local total_package_count
    total_package_count=$(echo "$packages" | wc -w)
        log "I" "📥 Repository $current_repo/${#repo_packages[@]}: Downloading $total_package_count packages from $repo_name..."
    local -a package_array
    read -ra package_array <<< "$packages"
    local batch_num=1
    local processed_packages=0
        while [[ $processed_packages -lt $total_package_count ]]; do
            local batch_packages=()
            local batch_end=$(( processed_packages + BATCH_SIZE ))
            if [[ $batch_end -gt $total_package_count ]]; then
                batch_end=$total_package_count
            fi
            for ((i=processed_packages; i<batch_end; i++)); do
                batch_packages+=("${package_array[i]}")
            done
            local batch_package_count=${#batch_packages[@]}
            log "D" "   Batch packages: ${batch_packages[*]}" 2
            # Use global DNF_CMD array
            local dnf_options=(
                --setopt=max_parallel_downloads="$MAX_PARALLEL_DOWNLOADS"
                --setopt=fastestmirror=1
                --setopt=deltarpm=0
                --setopt=timeout="$DNF_QUERY_TIMEOUT"
                --setopt=retries="$DNF_RETRIES"
                --destdir="$repo_path"
            )
            if ! is_repo_enabled "$repo_name"; then
                log "I" "   Temporarily enabling disabled repository: $repo_name" 1
                dnf_options+=(--enablerepo="$repo_name")
            fi
            local batch_start_time
            batch_start_time=$(date +%s)
            log "I" "⏳ Starting DNF download for $repo_name..."
            local show_periodic_progress=0
            if [[ $batch_package_count -gt $PROGRESS_BATCH_THRESHOLD || $total_packages_to_download -gt $LARGE_BATCH_THRESHOLD ]]; then
                show_periodic_progress=1
            fi
            local download_success=0
            if [[ $show_periodic_progress -eq 1 ]]; then
                (
                    sleep "$PROGRESS_UPDATE_INTERVAL"
                    while true; do
                        log "I" "🔄 Still downloading... ($batch_package_count packages from $repo_name, elapsed: $(($(date +%s) - batch_start_time))s)"
                        sleep "$PROGRESS_UPDATE_INTERVAL"
                    done
                ) &
                local progress_pid=$!
                # Intentional unquoted expansion: dnf options array + packages rely on word splitting
                if timeout "$DNF_DOWNLOAD_TIMEOUT" "${DNF_CMD[@]}" download "${dnf_options[@]}" "${batch_packages[@]}" >/dev/null 2>&1; then
                    download_success=1
                fi
                kill $progress_pid 2>/dev/null || true
                wait $progress_pid 2>/dev/null || true
            else
                # Intentional unquoted expansion: dnf options array + packages rely on word splitting
                if timeout "$DNF_DOWNLOAD_TIMEOUT" "${DNF_CMD[@]}" download "${dnf_options[@]}" "${batch_packages[@]}" >/dev/null 2>&1; then
                    download_success=1
                fi
            fi
            if [[ $download_success -eq 1 ]]; then
                local batch_end_time
                local batch_duration
                batch_end_time=$(date +%s)
                batch_duration=$((batch_end_time - batch_start_time))
                log "I" "✅ Successfully downloaded $batch_package_count packages for $repo_name in ${batch_duration}s"
                CHANGED_REPOS["$repo_name"]=1
                global_downloaded=$((global_downloaded + batch_package_count))
                if [[ $total_packages_to_download -gt $LARGE_BATCH_THRESHOLD ]]; then
                    local progress_percent=$(( (global_downloaded * 100) / total_packages_to_download ))
                    log "I" "🔄 Global progress: $global_downloaded/$total_packages_to_download packages (${progress_percent}%)"
                fi
            else
                log "W" "❌ Some downloads failed in batch $batch_num for $repo_name"
                log "I" "   Entering adaptive fallback (shrinking batch sizes)..."
                local success_count=0
                local total_in_batch=${#batch_packages[@]}
                local start_index=0
                # Start with half the original batch size (at least 4) and shrink on failure
                local fallback_batch_size=$(( BATCH_SIZE / 2 ))
                (( fallback_batch_size < 4 )) && fallback_batch_size=4
                (( fallback_batch_size > total_in_batch )) && fallback_batch_size=$total_in_batch
                while [[ $start_index -lt $total_in_batch ]]; do
                    local remaining=$(( total_in_batch - start_index ))
                    (( fallback_batch_size > remaining )) && fallback_batch_size=$remaining
                    local small_batch=()
                    for ((i=start_index; i< start_index + fallback_batch_size; i++)); do
                        small_batch+=("${batch_packages[i]}")
                    done
                    if timeout "$DNF_DOWNLOAD_TIMEOUT" "${DNF_CMD[@]}" download "${dnf_options[@]}" --destdir="$repo_path" "${small_batch[@]}" >/dev/null 2>&1; then
                        success_count=$((success_count + ${#small_batch[@]}))
                        log "I" "   ✅ Fallback batch (${#small_batch[@]}) succeeded (index $start_index)" 2
                        start_index=$(( start_index + fallback_batch_size ))
                        # Grow batch size on success (cautious)
                        if (( fallback_batch_size < BATCH_SIZE / 2 )); then
                            fallback_batch_size=$(( fallback_batch_size * 2 ))
                            (( fallback_batch_size > BATCH_SIZE / 2 )) && fallback_batch_size=$(( BATCH_SIZE / 2 ))
                            (( fallback_batch_size < 1 )) && fallback_batch_size=1
                        fi
                    else
                        # Shrink strategy
                        if (( fallback_batch_size > 8 )); then
                            fallback_batch_size=$(( (fallback_batch_size + 1) / 2 ))
                            log "W" "   ↘ Shrinking fallback batch size to $fallback_batch_size (retry same segment)" 2
                            continue
                        elif (( fallback_batch_size > 1 )); then
                            fallback_batch_size=1
                            log "W" "   ↘ Switching to individual package fallback" 2
                            continue
                        else
                            # Individual mode
                            local pkg="${small_batch[0]}"
                            if timeout "$DNF_DOWNLOAD_TIMEOUT" "${DNF_CMD[@]}" download "${dnf_options[@]}" --destdir="$repo_path" "$pkg" >/dev/null 2>&1; then
                                ((success_count++))
                                log "I" "      ✅ $pkg" 3
                            else
                                failed_downloads["$pkg"]="$repo_name"
                                failed_download_reasons["$pkg"]="DNF download failed"
                                log "W" "      ❌ $pkg" 2
                            fi
                            start_index=$(( start_index + 1 ))
                        fi
                    fi
                done
                log "I" "   Adaptive fallback result: $success_count/$batch_package_count packages downloaded"
                if [[ $success_count -gt 0 ]]; then
                    CHANGED_REPOS["$repo_name"]=1
                    global_downloaded=$((global_downloaded + success_count))
                fi
            fi
            processed_packages=$((processed_packages + batch_package_count))
            ((batch_num++))
        done
    done
}

# Build repository metadata cache (optimized - only for installed packages)
function build_repo_cache() {
    log "I" "Building repository metadata cache for installed packages..."
    
    # Shared cache directory
    local cache_dir="$SHARED_CACHE_PATH"
    
    # Automatically handle shared cache directory creation and permissions
    if [[ ! -d "$cache_dir" ]]; then
        log "I" "Creating shared cache directory: $cache_dir"
        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
            # Create with sudo
            if sudo mkdir -p "$cache_dir" 2>/dev/null; then
                sudo chown root:root "$cache_dir" 2>/dev/null || true
                sudo chmod "$SHARED_CACHE_PERMISSIONS" "$cache_dir" 2>/dev/null || true
                log "I" "✅ Created shared cache directory with proper permissions ($SHARED_CACHE_PERMISSIONS)"
            else
                log "W" "Failed to create shared cache with sudo, trying fallback..."
                if mkdir -p "$HOME/.cache/myrepo" 2>/dev/null; then
                    cache_dir="$HOME/.cache/myrepo"
                    log "I" "✅ Using fallback cache directory: $cache_dir"
                else
                    log "E" "Cannot create any cache directory"
                    exit 1
                fi
            fi
        else
            # Create without sudo
            if mkdir -p "$cache_dir" 2>/dev/null; then
                chmod "$DEFAULT_DIR_PERMISSIONS" "$cache_dir" 2>/dev/null || true
                log "I" "✅ Created cache directory: $cache_dir"
            else
                log "E" "Cannot create cache directory: $cache_dir"
                exit 1
            fi
        fi
    elif [[ ! -w "$cache_dir" ]]; then
    # Directory exists but not writable
        log "I" "Fixing permissions for existing cache directory: $cache_dir"
        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
            if sudo chmod "$SHARED_CACHE_PERMISSIONS" "$cache_dir" 2>/dev/null; then
                log "I" "✅ Fixed shared cache directory permissions"
            else
                log "W" "Failed to fix shared cache permissions, using fallback..."
                if mkdir -p "$HOME/.cache/myrepo" 2>/dev/null; then
                    cache_dir="$HOME/.cache/myrepo"
                    log "I" "✅ Using fallback cache directory: $cache_dir"
                else
                    log "E" "Cannot access any writable cache directory"
                    exit 1
                fi
            fi
        else
            if chmod "$DEFAULT_DIR_PERMISSIONS" "$cache_dir" 2>/dev/null; then
                log "I" "✅ Fixed cache directory permissions"
            else
                log "E" "Cannot fix permissions for cache directory: $cache_dir"
                exit 1
            fi
        fi
    fi
    
    log "D" "Using cache directory: $cache_dir" $DEBUG_LVL_DETAIL
    
    # Cache validity check
    local cache_max_age=${CACHE_MAX_AGE:-14400}  # 4 hours in seconds
    local cache_valid=true
    local current_time
    current_time=$(date +%s)
    
    # Check if we need to rebuild cache
    local cache_timestamp_file="$cache_dir/cache_timestamp"
    if [[ -f "$cache_timestamp_file" ]]; then
        local cache_time
        cache_time=$(cat "$cache_timestamp_file" 2>/dev/null || echo 0)
        local cache_age=$((current_time - cache_time))
        
        if [[ $cache_age -gt $cache_max_age ]]; then
            log "I" "Cache expired (${cache_age}s old, max age: ${cache_max_age}s)"
            cache_valid=false
        else
            log "I" "Using existing cache (${cache_age}s old, valid for $((cache_max_age - cache_age))s more)"
        fi
    else
        log "I" "No existing cache found"
        cache_valid=false
    fi
    
    # Force rebuild if requested
    if [[ $REFRESH_METADATA -eq 1 ]]; then
        log "I" "Force cache rebuild requested via --refresh-metadata"
        cache_valid=false
    fi
    
    # Load existing cache
    if [[ $cache_valid == true ]]; then
    local loaded_repos=0
    local enabled_repos
    # Skip the header line ("repo id repo name") reliably
    enabled_repos=$("${DNF_CMD[@]}" repolist --enabled --quiet | awk 'NR>1 && $1 != "repo" {print $1}' | grep -v "^$")
        
        while IFS= read -r repo; do
            local cache_file="$cache_dir/${repo}.cache"
            if [[ -f "$cache_file" ]]; then
                available_repo_packages["$repo"]=$(cat "$cache_file")
                local package_count
                package_count=$(wc -l < "$cache_file")
                ((loaded_repos++))
                log "D" "Loaded $package_count packages from cached $repo" $DEBUG_LVL_DETAIL
            else
                log "W" "Cache file missing for $repo, forcing rebuild"
                cache_valid=false
                break
            fi
        done <<< "$enabled_repos"
        
        if [[ $cache_valid == true ]]; then
            log "I" "Successfully loaded cache for $loaded_repos repositories"
            build_repo_lookup_index
            return 0
        fi
    fi
    
    # Rebuild cache
    log "I" "Rebuilding repository metadata cache..."
    
    # Installed packages list
    local installed_packages
    log "D" "Using DNF command: ${DNF_CMD[*]}" $DEBUG_LVL_DETAIL
    
    # DNF repoquery (word splitting intentional)
    if ! installed_packages=$(timeout "$DNF_QUERY_TIMEOUT" "${DNF_CMD[@]}" repoquery --installed --qf "%{name}|%{epoch}|%{version}|%{release}|%{arch}|%{repoid}" 2>&1); then
        log "E" "Failed to get installed packages list"
    log "E" "DNF error: $installed_packages" 1
        log "E" "Failed to build repository metadata cache"
        exit 1
    fi
    
    if [[ -z "$installed_packages" ]]; then
        log "E" "No installed packages found in DNF query result"
        log "E" "Failed to build repository metadata cache"
        exit 1
    fi
    
    # Get unique package names for efficient querying
    local unique_packages
    unique_packages=$(echo "$installed_packages" | cut -d'|' -f1 | sort -u)
    
    # Also get packages that show up as @System - these need to be searched in repositories
    local system_packages
    system_packages=$(echo "$installed_packages" | grep -E '\|@System$|\|System$' | cut -d'|' -f1 | sort -u)
    
    # Combine both lists for comprehensive repository searching
    local all_packages_to_search
    all_packages_to_search=$(printf '%s\n%s\n' "$unique_packages" "$system_packages" | sort -u)
    
    log "D" "Will search for $(echo "$all_packages_to_search" | wc -l) unique packages in repositories (including $(echo "$system_packages" | wc -l) @System packages)" $DEBUG_LVL_DETAIL
    
    # Enabled repositories
    local enabled_repos
    # DNF repolist (word splitting intentional)
    if ! enabled_repos=$("${DNF_CMD[@]}" repolist --enabled --quiet 2>&1 | awk 'NR>1 && $1 != "repo" {print $1}' | grep -v "^$"); then
        log "E" "Failed to get enabled repositories list"
    log "E" "DNF repolist error: $enabled_repos" 1
        log "E" "Failed to build repository metadata cache"
        exit 1
    fi
    
    if [[ -z "$enabled_repos" ]]; then
        log "W" "No enabled repositories found"
        log "E" "Failed to build repository metadata cache"
        exit 1
    fi
    
    # Filter repositories based on --repos and --exclude-repos restrictions
    local filtered_repos=""
    local out_of_scope_repos=""
    while IFS= read -r repo; do
        if should_process_repo "$repo"; then
            filtered_repos+="$repo"$'\n'
        else
            out_of_scope_repos+="$repo"$'\n'
            log "D" "Skipping repository (filtered out): $repo" $DEBUG_LVL_DETAIL
        fi
    done <<< "$enabled_repos"

    # Repos excluded from this run by --repos/--exclude-repos are not rebuilt
    # below, but their existing on-disk cache (left untouched, see below) is
    # still loaded into memory so later per-package repo lookups stay served
    # from cache instead of falling back to slow individual DNF queries.
    if [[ -n "$out_of_scope_repos" ]]; then
        while IFS= read -r repo; do
            [[ -n "$repo" ]] || continue
            local out_of_scope_cache_file="$cache_dir/${repo}.cache"
            if [[ -f "$out_of_scope_cache_file" ]]; then
                available_repo_packages["$repo"]=$(cat "$out_of_scope_cache_file")
                log "D" "Loaded out-of-scope cached $repo (kept from previous run)" $DEBUG_LVL_DETAIL
            fi
        done <<< "$out_of_scope_repos"
    fi
    
    # Use filtered repositories instead of all enabled repos
    enabled_repos="$filtered_repos"
    
    if [[ -z "$enabled_repos" ]]; then
        log "W" "No repositories match the specified --repos restriction"
        log "I" "Skipping repository metadata cache build"
        return 0
    fi
    
    # Only clear cache files for repos actually being rebuilt below. Wiping
    # every *.cache file here would force slow per-package DNF fallback
    # lookups later for repos outside the --repos/--exclude-repos scope,
    # since their cache would go missing without ever being rebuilt this run.
    while IFS= read -r repo_to_clear; do
        [[ -n "$repo_to_clear" ]] || continue
        rm -f "$cache_dir/${repo_to_clear}.cache" 2>/dev/null || true
    done <<< "$enabled_repos"
    
    local repo_count=0
    local total_repos
    total_repos=$(echo "$enabled_repos" | wc -l)
    
    # Cache only installed package metadata
    while IFS= read -r repo; do
        [[ -z "$repo" ]] && continue
        ((repo_count++))
        log "I" "⏳ Caching metadata for repository: $repo ($repo_count/$total_repos)"
        
        local cache_file="$cache_dir/${repo}.cache"
        local package_list=()
        
    # Targeted package list
        while IFS= read -r pkg_name; do
            package_list+=("$pkg_name")
        done <<< "$all_packages_to_search"
        
    # Query installed packages in this repo
    local dnf_result
    # Use populated DNF_CMD array for repoquery
    if dnf_result=$(timeout "$DNF_CACHE_TIMEOUT" "${DNF_CMD[@]}" repoquery -y --disablerepo="*" --enablerepo="$repo" \
            --qf "%{name}|%{epoch}|%{version}|%{release}|%{arch}" \
            "${package_list[@]}" 2>&1); then

            # This repoquery just made DNF (re)sync $repo's full repodata from
            # upstream into its own cache, including modules.yaml if the repo
            # is modular. Record it now so update_repository_metadata() can
            # refresh modular repodata from the same upstream sync later,
            # instead of re-deriving it from /var/cache/dnf as an afterthought.
            local module_source_file
            module_source_file="$(find_dnf_cache_module_metadata_file "$repo")"
            if [[ -n "$module_source_file" ]]; then
                REPO_MODULE_METADATA_SOURCE["$repo"]="$module_source_file"
            fi

            # Write cache file (permission resilient)
            local cache_written=false
            
            # Direct write attempt
            {
                if echo "$dnf_result" > "$cache_file"; then
                    # Successfully wrote as current user
                    chmod "$CACHE_FILE_PERMISSIONS" "$cache_file" 2>/dev/null || true
                    cache_written=true
                    log "D" "Cache written directly: $cache_file" $DEBUG_LVL_VERBOSE
                fi
            } 2>/dev/null
            
            # Sudo write fallback
            if [[ $cache_written == false && $ELEVATE_COMMANDS -eq 1 ]]; then
                if echo "$dnf_result" | sudo tee "$cache_file" >/dev/null 2>&1; then
                    # Write with sudo and set proper permissions
                    sudo chmod "$CACHE_FILE_PERMISSIONS" "$cache_file" 2>/dev/null || true
                    cache_written=true
                    log "D" "Cache written with sudo: $cache_file" $DEBUG_LVL_VERBOSE
                fi
            fi
            
            # Temp-file fallback
            if [[ $cache_written == false ]]; then
                local temp_file
                temp_file=$(mktemp "${cache_file}.tmp.XXXXXX" 2>/dev/null) || temp_file="$cache_file.tmp.$$"
                
                if echo "$dnf_result" > "$temp_file" 2>/dev/null; then
                    if mv "$temp_file" "$cache_file" 2>/dev/null; then
                        chmod "$CACHE_FILE_PERMISSIONS" "$cache_file" 2>/dev/null || true
                        cache_written=true
                        log "D" "Cache written via temp file: $cache_file" $DEBUG_LVL_VERBOSE
                    elif [[ $ELEVATE_COMMANDS -eq 1 ]] && sudo mv "$temp_file" "$cache_file" 2>/dev/null; then
                        sudo chmod "$CACHE_FILE_PERMISSIONS" "$cache_file" 2>/dev/null || true
                        cache_written=true
                        log "D" "Cache written via temp file with sudo: $cache_file" $DEBUG_LVL_VERBOSE
                    else
                        # Clean up temp file if all attempts failed
                        rm -f "$temp_file" 2>/dev/null || true
                    fi
                else
                    # Clean up temp file if creation failed
                    rm -f "$temp_file" 2>/dev/null || true
                fi
            fi
            
            # Verify write success
            if [[ $cache_written == false ]]; then
                log "W" "Failed to write cache file: $cache_file (all methods failed)"
                continue
            fi
            
            local package_count
            package_count=$(wc -l < "$cache_file")
            if [[ $package_count -gt 0 ]]; then
                available_repo_packages["$repo"]=$(cat "$cache_file")
                log "I" "✅ Cached $package_count relevant packages from $repo"
            else
                log "I" "→ No relevant packages in $repo"
            fi
        else
            log "W" "⚠️  Failed to cache metadata for repository: $repo"
            log "D" "   Error: $dnf_result" $DEBUG_LVL_DETAIL
        fi
    done <<< "$enabled_repos"

    # Build lookup index
    build_repo_lookup_index
    
    # Process manual repositories
    if [[ ${#MANUAL_REPOS[@]} -gt 0 ]]; then
        log "I" "📁 Processing manual repositories for package detection..."
        for manual_repo in "${MANUAL_REPOS[@]}"; do
            [[ -z "$manual_repo" ]] && continue
            
            local manual_repo_path
            manual_repo_path=$(get_repo_path "$manual_repo")
            
            if [[ ! -d "$manual_repo_path" ]]; then
                log "D" "Manual repository directory not found: $manual_repo_path" $DEBUG_LVL_DETAIL
                continue
            fi
            
            local manual_cache_file="$cache_dir/${manual_repo}.cache"
            local rpm_count=0
            
            # Scan RPM files
            if rpm_metadata=$(find "$manual_repo_path" -name "*.rpm" -type f -exec rpm -qp --nosignature --nodigest --queryformat "%{NAME}|%{EPOCH}|%{VERSION}|%{RELEASE}|%{ARCH}\n" {} \; 2>/dev/null); then
                if [[ -n "$rpm_metadata" ]]; then
                    # Write manual repo cache
                    local cache_written=false
                    
                    # Direct write
                    {
                        if echo "$rpm_metadata" > "$manual_cache_file"; then
                            chmod "$CACHE_FILE_PERMISSIONS" "$manual_cache_file" 2>/dev/null || true
                            cache_written=true
                        fi
                    } 2>/dev/null
                    
                    # Sudo fallback
                    if [[ $cache_written == false && $ELEVATE_COMMANDS -eq 1 ]]; then
                        if echo "$rpm_metadata" | sudo tee "$manual_cache_file" >/dev/null 2>&1; then
                            sudo chmod "$CACHE_FILE_PERMISSIONS" "$manual_cache_file" 2>/dev/null || true
                            cache_written=true
                        fi
                    fi
                    
                    if [[ $cache_written == true ]]; then
                        available_repo_packages["$manual_repo"]=$(cat "$manual_cache_file")
                        rpm_count=$(wc -l < "$manual_cache_file")
                        log "I" "✅ Cached $rpm_count packages from manual repository: $manual_repo"
                    else
                        log "W" "Failed to write cache for manual repository: $manual_repo"
                    fi
                else
                    log "I" "→ No RPM packages found in manual repository: $manual_repo"
                fi
            else
                log "W" "Failed to scan RPM files in manual repository: $manual_repo_path"
            fi
        done
    fi
    
    # Save cache timestamp
    local timestamp_written=false
    local timestamp_file="$cache_dir/cache_timestamp"
    
    # Timestamp write (sudo first)
    if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
        if echo "$current_time" | sudo tee "$timestamp_file" >/dev/null 2>&1; then
            sudo chmod "$CACHE_FILE_PERMISSIONS" "$timestamp_file" 2>/dev/null || true
            log "D" "Cache timestamp written to shared location: $timestamp_file" $DEBUG_LVL_DETAIL
            timestamp_written=true
        fi
    fi
    
    # Direct timestamp write
    if [[ $timestamp_written == false ]] && echo "$current_time" > "$timestamp_file" 2>/dev/null; then
    log "D" "Cache timestamp written to: $timestamp_file" $DEBUG_LVL_DETAIL
        timestamp_written=true
    fi
    
    if [[ $timestamp_written == false ]]; then
        log "W" "Could not write cache timestamp to: $timestamp_file"
    fi
    
    # Notify user
    log "I" "✅ Repository metadata cache built successfully (shared cache: $cache_dir)"
    log "I" "✅ Cache is shared between root and user modes" 1
    
    return 0  # Success
}

# Check command elevation and privileges (with auto-detection)
function check_command_elevation() {
    log "D" "Checking command elevation and privileges (ELEVATE_COMMANDS=$ELEVATE_COMMANDS, EUID=$EUID, SUDO_USER=${SUDO_USER:-unset})" $DEBUG_LVL_VERBOSE
    
    # Enhanced auto-detection for elevated privileges
    if [[ $EUID -eq 0 ]] || [[ -n "$SUDO_USER" ]] || [[ -w /root ]]; then
        if [[ $EUID -eq 0 ]]; then
            log "I" "Running as root - DNF commands will run directly without sudo"
            log "D" "Root privileges detected (EUID=0)" $DEBUG_LVL_DETAIL
        elif [[ -n "$SUDO_USER" ]]; then
            log "I" "Running under sudo - DNF commands will run directly without additional sudo"
            log "D" "Sudo context detected (SUDO_USER=$SUDO_USER)" $DEBUG_LVL_DETAIL
        else
            log "I" "Elevated privileges detected - DNF commands will run directly"
            log "D" "Write access to /root detected" $DEBUG_LVL_DETAIL
        fi
        return 0
    fi
    
    # Not running with elevated privileges - check if elevation is enabled
    if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
        log "I" "Running as user (EUID=$EUID) - DNF commands will use sudo for elevation"
    log "D" "Auto-detected: user needs sudo for DNF operations" $DEBUG_LVL_DETAIL
        
        # Test if sudo works (optional test to avoid surprises later)
        local dnf_binary
        if command -v dnf >/dev/null 2>&1; then
            dnf_binary=$(command -v dnf)
        else
            dnf_binary="dnf"  # Let PATH resolve it
        fi
        
        if ! sudo -n "$dnf_binary" --version >/dev/null 2>&1; then
            log "D" "Passwordless sudo not available, testing with prompt..." $DEBUG_LVL_DETAIL
            if ! timeout "$SUDO_TEST_TIMEOUT" sudo "$dnf_binary" --version >/dev/null 2>&1; then
                log "E" "Auto-detected sudo requirement but sudo access failed. Please ensure:"
                log "E" "1. Your user is in the sudoers group (wheel)"
                log "E" "2. You can run 'sudo $dnf_binary' commands"
                log "E" "3. Or run the script as root to avoid sudo requirement"
                exit 1
            fi
        fi
    log "D" "Sudo privileges verified successfully" $DEBUG_LVL_DETAIL
        return 0
    else
        log "I" "Command elevation disabled - DNF commands will run directly"
    log "W" "Running as user without elevation - some DNF operations may fail" 1
        
        # Test if user can run dnf directly
        if ! dnf --version >/dev/null 2>&1; then
            log "E" "Direct DNF execution failed. When running as non-root user, you usually need sudo."
            log "E" "Consider: 1. Running script as root, or 2. Enabling elevation (ELEVATE_COMMANDS=1)"
            exit 1
        fi
    log "D" "Direct DNF access verified (running without sudo)" $DEBUG_LVL_DETAIL
        return 0
    fi
}

function classify_and_queue_packages() {
    local filtered_packages="$1"
    local -n _new_packages_ref="$2"
    local -n _update_packages_ref="$3"
    local -n _processed_packages_ref="$4"
    local -n _new_count_ref="$5"
    local -n _update_count_ref="$6"
    local -n _exists_count_ref="$7"
    local -n _changed_packages_found_ref="$8"
    local total_packages="$9"

    local start_time last_heartbeat
    start_time=$(date +%s)
    last_heartbeat=$start_time

    while IFS='|' read -r package_name epoch package_version package_release package_arch repo_name; do
        [[ -z "$package_name" ]] && continue

        # Package limit check
        if [[ $MAX_PACKAGES -gt 0 && ${_processed_packages_ref} -ge $MAX_PACKAGES ]]; then
            progress_safe_echo "\e[33m🔢 Reached package limit ($MAX_PACKAGES), stopping (processed=${_processed_packages_ref})\e[0m"
            break
        fi

        if ! should_process_package "$package_name"; then
            continue
        fi

    # Progress reporting (count-based and time-based)
    local now
    now=$(date +%s)
    local show_progress=0
    if (( _processed_packages_ref == 0 )); then
        show_progress=1  # Always show an initial progress line
    elif (( _processed_packages_ref % PROGRESS_REPORT_INTERVAL == 0 )); then
        show_progress=1
    elif (( now - last_heartbeat >= PROGRESS_UPDATE_INTERVAL )); then
        show_progress=1
    fi
    if (( show_progress )); then
            local elapsed=$(( $(date +%s) - start_time ))
            local rate_display="" eta_display=""
            if [[ $elapsed -gt 0 ]]; then
                local rate_decimal
                rate_decimal=$(awk "BEGIN {printf \"%.1f\", ${_processed_packages_ref} / $elapsed}")
                if (( $(awk "BEGIN {print (${_processed_packages_ref} / $elapsed >= 1)}") )); then
                    rate_display="${rate_decimal} pkg/sec"
                else
                    local sec_per_pkg="N/A"
                    if [[ ${_processed_packages_ref} -gt 0 ]]; then
                        sec_per_pkg=$(awk "BEGIN {printf \"%.1f\", $elapsed / ${_processed_packages_ref}}")
                    fi
                    rate_display="${sec_per_pkg} sec/pkg"
                fi
                local remaining=$(( total_packages - _processed_packages_ref ))
                if [[ $remaining -gt 0 && _processed_packages_ref -gt 0 ]]; then
                    local eta_seconds
                    # Use expanded shell variable in awk to avoid treating name as awk variable (which was 0 and caused div-by-zero)
                    eta_seconds=$(awk "BEGIN {printf \"%.0f\", $remaining / (${_processed_packages_ref} / $elapsed)}")
                    if [[ $eta_seconds -gt $ETA_DISPLAY_THRESHOLD ]]; then
                        eta_display=" - ETA: $((eta_seconds/60))m"
                    else
                        eta_display=" - ETA: ${eta_seconds}s"
                    fi
                fi
            else
                rate_display="calculating..."
            fi
            local progress_percent
            progress_percent=$(awk "BEGIN {printf \"%.1f\", (${_processed_packages_ref} * 100) / $total_packages}")
            local overlay_line="⏱️  Progress: ${_processed_packages_ref}/$total_packages (${progress_percent}% - $rate_display$eta_display) | 📊 ${_new_count_ref} new, ${_update_count_ref} updates, ${_exists_count_ref} existing"
            if [[ $PROGRESS_OVERLAY -eq 1 && -t 1 ]]; then
                # Carriage return + clear to end of line; no trailing newline to overlay in place
                printf "\r\e[36m%s\e[0m\e[K" "$overlay_line"
            else
                echo -e "\e[36m⏱️  Progress: ${_processed_packages_ref}/$total_packages packages (${progress_percent}% - $rate_display$eta_display)\e[0m"
                echo -e "\e[36m   📊 Stats: \e[33m${_new_count_ref} new\e[0m, \e[36m${_update_count_ref} updates\e[0m, \e[32m${_exists_count_ref} existing\e[0m"
            fi
            last_heartbeat=$now
        fi

        [[ "$epoch" == "(none)" || -z "$epoch" ]] && epoch="0"

        if [[ "$repo_name" == "System" || "$repo_name" == "@System" || "$repo_name" == "@commandline" ]]; then
            local original_repo_name="$repo_name"
            repo_name=$(determine_repo_source "$package_name" "$epoch" "$package_version" "$package_release" "$package_arch")
            log "D" "   $original_repo_name → $repo_name: $package_name" $DEBUG_LVL_DETAIL
            if [[ "$repo_name" == "Invalid" ]]; then
                local discovered_repo
                discovered_repo=$(determine_repo_from_installed "$package_name" "$package_version" "$package_release" "$package_arch")
                if [[ -n "$discovered_repo" ]]; then
                    log "D" "   Found via installed package: $package_name ($discovered_repo - will enable for download)" $DEBUG_LVL_DETAIL
                    repo_name="$discovered_repo"
                else
                    local found_repo=""
                    for manual_repo in "${MANUAL_REPOS[@]}"; do
                        if [[ " ${REPOSITORIES[*]} " == *" $manual_repo "* ]]; then
                            local manual_repo_path
                            manual_repo_path=$(get_repo_path "$manual_repo")
                            if [[ -d "$manual_repo_path" ]]; then
                                local existing_package
                                existing_package=$(find "$manual_repo_path" -maxdepth 1 -name "${package_name}-*-*.${package_arch}.rpm" -type f 2>/dev/null | head -1)
                                if [[ -n "$existing_package" ]]; then
                                    found_repo="$manual_repo"; log "D" "   Found in manual repo: $package_name (exists in $manual_repo)" $DEBUG_LVL_DETAIL; break
                                fi
                            fi
                        fi
                    done
                    if [[ -n "$found_repo" ]]; then
                        repo_name="$found_repo"
                    else
                        log "I" "   Skipping unknown: $package_name (not found in any repository - will be reported as unknown)" 1
                        local package_key="${package_name}-${package_version}-${package_release}.${package_arch}"
                        unknown_packages["$package_key"]="@System (source unknown)"
                        unknown_package_reasons["$package_key"]="Package not found in any enabled or manual repository"
                        continue
                    fi
                fi
            fi
        else
            local clean_repo_name="${repo_name#@}"
            if [[ ${GLOBAL_ENABLED_REPOS_CACHE["$clean_repo_name"]:-0} != 1 ]]; then
                log "D" "   Processing disabled repo: $package_name ($clean_repo_name - will enable temporarily for downloads)" $DEBUG_LVL_DETAIL
            fi
            repo_name="$clean_repo_name"
        fi

        if [[ "$repo_name" == "@commandline" || "$repo_name" == "Invalid" ]]; then
            log "D" "   Skipping invalid package: $package_name ($repo_name)" $DEBUG_LVL_DETAIL; continue; fi
        if [[ -z "$repo_name" || "$repo_name" == "getPackage" ]]; then
            log "W" "Invalid repository name for $package_name: '$repo_name' - skipping" $DEBUG_LVL_DETAIL; continue; fi
        if ! should_process_repo "$repo_name"; then
            log "D" "Skipping package from filtered repository: $package_name ($repo_name)" $DEBUG_LVL_DETAIL; continue; fi

        ((_processed_packages_ref++))
        local repo_path; repo_path=$(get_repo_path "$repo_name")
        if [[ -z "$repo_path" || "$repo_path" == "$LOCAL_REPO_PATH/getPackage" ]]; then
            log "W" "Invalid repository path for $package_name: '$repo_path' - skipping" 1; continue; fi
        local status
        if ! status=$(get_package_status "$package_name" "$package_version" "$package_release" "$package_arch" "$repo_path" "$epoch"); then
            log "E" "Cannot safely classify $package_name.$package_arch"
            return 1
        fi
        case "$status" in
            EXISTS)
                ((_exists_count_ref++)); [[ -n "$repo_name" && "$repo_name" != "getPackage" ]] && ((stats_exists_count["$repo_name"]++))
                # Suppress noisy per-package [E] logs by default; show only when DEBUG_LEVEL >= 2
                log "D" "$(align_repo_name "$repo_name"): [E] $package_name-$package_version-$package_release.$package_arch" 2
                if [[ -n ${ENABLE_TEST_SELECTIVE+x} && -z ${MYREPO_TEST_ENABLE_SELECTIVE+x} ]]; then export MYREPO_TEST_ENABLE_SELECTIVE=$ENABLE_TEST_SELECTIVE; fi
                if [[ $DRY_RUN -eq 1 && -n "${MYREPO_TEST_ENABLE_SELECTIVE:-}" && -z "${CHANGED_REPOS_MARKED_FOR_TEST:-}" ]]; then CHANGED_REPOS["$repo_name"]=1; CHANGED_REPOS_MARKED_FOR_TEST=1; log "D" "Test hook: Marked $repo_name as changed (MYREPO_TEST_ENABLE_SELECTIVE)" $DEBUG_LVL_DETAIL; fi
                ;;
            UPDATE)
                if [[ $DRY_RUN -eq 0 ]]; then
                    if [[ $MAX_CHANGED_PACKAGES -eq 0 ]]; then log "I" "   Skipping update package (MAX_CHANGED_PACKAGES=0): $package_name" 1; continue; elif [[ $MAX_CHANGED_PACKAGES -gt 0 && ${_changed_packages_found_ref} -ge $MAX_CHANGED_PACKAGES ]]; then progress_safe_echo "\e[33m🔢 Reached changed packages limit ($MAX_CHANGED_PACKAGES), stopping\e[0m"; break; fi
                fi
                ((_update_count_ref++)); ((_changed_packages_found_ref++)); [[ -n "$repo_name" && "$repo_name" != "getPackage" ]] && ((stats_update_count["$repo_name"]++))
                progress_safe_echo "\e[36m$(align_repo_name "$repo_name"): [U] $package_name-$package_version-$package_release.$package_arch\e[0m"; CHANGED_REPOS["$repo_name"]=1
                if [[ $DRY_RUN -eq 0 ]]; then
                    local rpm_path; rpm_path=$(locate_local_rpm "$package_name" "$package_version" "$package_release" "$package_arch" "$epoch")
                    if [[ -n "$rpm_path" && -f "$rpm_path" ]]; then
                        log "I" "   📋 Using local RPM for update: $(basename "$rpm_path")" 1; log "D" "   Source: $rpm_path" $DEBUG_LVL_DETAIL
                        local target_file="${repo_path}/${package_name}-${package_version}-${package_release}.${package_arch}.rpm"
                        local temp_copy="${target_file}.new.$$"
                        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                            if sudo cp "$rpm_path" "$temp_copy" 2>/dev/null && sudo mv -f "$temp_copy" "$target_file" 2>/dev/null; then
                                log "I" "   ✅ Updated from local source" 1
                            else
                                progress_safe_echo "\e[31m   ❌ Failed to copy local RPM, will try download\e[0m"
                                _update_packages_ref+=("$repo_name|$package_name|$epoch|$package_version|$package_release|$package_arch")
                            fi
                        else
                            if cp "$rpm_path" "$temp_copy" 2>/dev/null && mv -f "$temp_copy" "$target_file" 2>/dev/null; then
                                log "I" "   ✅ Updated from local source" 1
                            else
                                progress_safe_echo "\e[31m   ❌ Failed to copy local RPM, will try download\e[0m"
                                _update_packages_ref+=("$repo_name|$package_name|$epoch|$package_version|$package_release|$package_arch")
                            fi
                        fi
                    else
                        if [[ " ${MANUAL_REPOS[*]} " == *" $repo_name "* ]]; then
                            log "I" "   ❌ Package not found locally and $repo_name is a manual repository (no download attempted)" 1; ((_update_count_ref--)); ((_changed_packages_found_ref--)); [[ -n "$repo_name" && "$repo_name" != "getPackage" ]] && ((stats_update_count["$repo_name"]--)); _clamp_non_negative _update_count_ref; _clamp_non_negative _changed_packages_found_ref; [[ -n "$repo_name" && "$repo_name" != "getPackage" ]] && _clamp_non_negative stats_update_count["$repo_name"]
                        else
                            _update_packages_ref+=("$repo_name|$package_name|$epoch|$package_version|$package_release|$package_arch")
                        fi
                    fi
                fi
                ;;
            NEW)
                if [[ $DRY_RUN -eq 0 ]]; then
                    if [[ $MAX_CHANGED_PACKAGES -eq 0 ]]; then log "I" "   Skipping new package (MAX_CHANGED_PACKAGES=0): $package_name" 1; continue; elif [[ $MAX_CHANGED_PACKAGES -gt 0 && ${_changed_packages_found_ref} -ge $MAX_CHANGED_PACKAGES ]]; then progress_safe_echo "\e[33m🔢 Reached changed packages limit ($MAX_CHANGED_PACKAGES), stopping\e[0m"; break; fi
                fi
                ((_new_count_ref++)); ((_changed_packages_found_ref++)); [[ -n "$repo_name" && "$repo_name" != "getPackage" ]] && ((stats_new_count["$repo_name"]++))
                progress_safe_echo "\e[33m$(align_repo_name "$repo_name"): [N] $package_name-$package_version-$package_release.$package_arch\e[0m"; CHANGED_REPOS["$repo_name"]=1
                if [[ $DRY_RUN -eq 0 ]]; then
                    local rpm_path; rpm_path=$(locate_local_rpm "$package_name" "$package_version" "$package_release" "$package_arch" "$epoch")
                    if [[ -n "$rpm_path" && -f "$rpm_path" ]]; then
                        log "I" "   📋 Using local RPM: $(basename "$rpm_path")" 1; log "D" "   Source: $rpm_path" $DEBUG_LVL_DETAIL
                        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                            if sudo cp "$rpm_path" "$repo_path/"; then
                                log "I" "   ✅ Copied from local source" 1
                            else
                                progress_safe_echo "\e[31m   ❌ Failed to copy local RPM, will try download\e[0m"
                                _new_packages_ref+=("$repo_name|$package_name|$epoch|$package_version|$package_release|$package_arch")
                            fi
                        else
                            if cp "$rpm_path" "$repo_path/"; then
                                log "I" "   ✅ Copied from local source" 1
                            else
                                progress_safe_echo "\e[31m   ❌ Failed to copy local RPM, will try download\e[0m"
                                _new_packages_ref+=("$repo_name|$package_name|$epoch|$package_version|$package_release|$package_arch")
                            fi
                        fi
                    else
                        if [[ " ${MANUAL_REPOS[*]} " == *" $repo_name "* ]]; then
                            log "I" "   ❌ Package not found locally and $repo_name is a manual repository (no download attempted)" 1; ((_new_count_ref--)); ((_changed_packages_found_ref--)); [[ -n "$repo_name" && "$repo_name" != "getPackage" ]] && ((stats_new_count["$repo_name"]--)); _clamp_non_negative _new_count_ref; _clamp_non_negative _changed_packages_found_ref; [[ -n "$repo_name" && "$repo_name" != "getPackage" ]] && _clamp_non_negative stats_new_count["$repo_name"]
                        else
                            _new_packages_ref+=("$repo_name|$package_name|$epoch|$package_version|$package_release|$package_arch")
                        fi
                    fi
                fi
                ;;
            *)
                progress_safe_echo "\e[31m$(align_repo_name "$repo_name"): [?] Unknown status '$status' for $package_name\e[0m"
                ;;
        esac
    done <<< "$filtered_packages"
    # Ensure a visible final progress line and a newline after overlay
    if [[ $PROGRESS_OVERLAY -eq 1 && -t 1 ]]; then
        # Reprint the last overlay line with a newline to finalize it in the output
        printf "\r\e[36m⏱️  Progress: %s/%s (done) | 📊 %s new, %s updates, %s existing\e[0m\e[K\n" \
            "${_processed_packages_ref}" "$total_packages" "${_new_count_ref}" "${_update_count_ref}" "${_exists_count_ref}"
    fi
    return 0
}

# Clean up old/stale cache artifacts in the shared cache directory
# Responsibilities:
#   * Remove leftover temporary files (*.tmp.*) older than 60 minutes
#   * Remove stale *.cache files older than 2x CACHE_MAX_AGE (to allow reuse window)
#   * Remove empty subdirectories (if any were accidentally created) older than 60 minutes
#   * Fix permissions on the shared cache directory if SET_PERMISSIONS is enabled
# Notes:
#   * Safe: only touches files inside $SHARED_CACHE_PATH
#   * Skips entirely if directory missing or not accessible
function cleanup_old_cache_directories() {
    local cache_root="$SHARED_CACHE_PATH"
    local removed_tmp=0 removed_cache=0 removed_dirs=0 fixed_perms=0

    if [[ -z "$cache_root" || ! -d "$cache_root" ]]; then
    log "D" "Cache cleanup skipped (directory missing): $cache_root" $DEBUG_LVL_DETAIL
        return 0
    fi

    # Ensure we have at least search permission; attempt permission fix if requested
    if [[ ! -r "$cache_root" || ! -x "$cache_root" ]]; then
        if [[ $SET_PERMISSIONS -eq 1 ]]; then
            if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                if sudo chmod "$SHARED_CACHE_PERMISSIONS" "$cache_root" 2>/dev/null; then
                    fixed_perms=1
                fi
            else
                if chmod "$SHARED_CACHE_PERMISSIONS" "$cache_root" 2>/dev/null; then
                    fixed_perms=1
                fi
            fi
        else
            log "W" "Insufficient permissions to inspect cache directory: $cache_root" 1
            return 0
        fi
    fi

    # Derive stale age for cache files
    local stale_seconds=$(( CACHE_MAX_AGE * 2 ))
    # Convert to minutes for find -mmin (minimum 1)
    local stale_minutes=$(( stale_seconds / 60 ))
    [[ $stale_minutes -lt 1 ]] && stale_minutes=1

    # 1. Remove old temporary files
    while IFS= read -r -d '' f; do
        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
            sudo rm -f -- "$f" 2>/dev/null || true
        else
            rm -f -- "$f" 2>/dev/null || true
        fi
        ((removed_tmp++))
    done < <(find "$cache_root" -maxdepth 1 -type f -name '*.tmp.*' -mmin +60 -print0 2>/dev/null)

    # 2. Remove stale cache files
    while IFS= read -r -d '' f; do
        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
            sudo rm -f -- "$f" 2>/dev/null || true
        else
            rm -f -- "$f" 2>/dev/null || true
        fi
        ((removed_cache++))
    done < <(find "$cache_root" -maxdepth 1 -type f -name '*.cache' -mmin +$stale_minutes -print0 2>/dev/null)

    # 3. Remove empty subdirectories
    while IFS= read -r -d '' d; do
        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
            sudo rmdir -- "$d" 2>/dev/null || true
        else
            rmdir -- "$d" 2>/dev/null || true
        fi
        ((removed_dirs++))
    done < <(find "$cache_root" -mindepth 1 -maxdepth 1 -type d -empty -mmin +60 -print0 2>/dev/null)

    # 4. Fix permissions (optional)
    if [[ $SET_PERMISSIONS -eq 1 ]]; then
        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
            sudo find "$cache_root" -maxdepth 1 -type f -name '*.cache' -exec chmod "$CACHE_FILE_PERMISSIONS" {} + 2>/dev/null || true
        else
            find "$cache_root" -maxdepth 1 -type f -name '*.cache' -exec chmod "$CACHE_FILE_PERMISSIONS" {} + 2>/dev/null || true
        fi
    fi

    if [[ $removed_tmp -gt 0 || $removed_cache -gt 0 || $removed_dirs -gt 0 ]]; then
        log "I" "🧹 Cache cleanup: removed ${removed_tmp} tmp, ${removed_cache} stale cache, ${removed_dirs} empty dirs from $(basename "$cache_root")"
    else
    log "D" "Cache cleanup: nothing to remove" $DEBUG_LVL_DETAIL
    fi
    [[ $fixed_perms -eq 1 ]] && log "I" "✅ Fixed shared cache directory permissions"

    return 0
}

# Clean up old repodata directories (both at repository level and inside getPackage)
function cleanup_old_repodata() {
    local repo_name="$1"
    local repo_base_path="$2"
    local repo_package_path="$3"
    local cleanup_count=0
    
    log "D" "Cleaning up old repodata for repository: $repo_name" $DEBUG_LVL_DETAIL
    
    # Pattern list for old repodata directories
    local cleanup_patterns=(
        "repodata.old.*"    # Standard backup repodata directories
        "repodata.bak.*"    # Alternative backup naming
        ".repodata.*"       # Hidden repodata directories
    )
    
    # Clean up old repodata at repository base level (correct location)
    if [[ -d "$repo_base_path" ]]; then
        for pattern in "${cleanup_patterns[@]}"; do 
            while IFS= read -r -d '' old_repodata; do
                if [[ -d "$old_repodata" ]]; then
                    log "D" "   Removing old repodata: $old_repodata" 2
                    safe_rm_rf "$old_repodata"
                    ((cleanup_count++))
                fi
            done < <(find "$repo_base_path" -maxdepth 1 -name "$pattern" -type d -print0 2>/dev/null)
        done
    fi
    
    # Clean up incorrectly placed repodata inside getPackage directory (legacy cleanup)
    if [[ -d "$repo_package_path" ]]; then
        for pattern in "${cleanup_patterns[@]}"; do 
            while IFS= read -r -d '' old_repodata; do
                if [[ -d "$old_repodata" ]]; then
                    log "W" "   Found misplaced repodata inside getPackage, removing: $old_repodata"
                    safe_rm_rf "$old_repodata"
                    ((cleanup_count++))
                fi
            done < <(find "$repo_package_path" -maxdepth 1 -name "$pattern" -type d -print0 2>/dev/null)
        done
        
        # Also clean up any current repodata that might be misplaced inside getPackage
        if [[ -d "$repo_package_path/repodata" ]]; then
            log "W" "   Found misplaced current repodata inside getPackage, removing: $repo_package_path/repodata"
            safe_rm_rf "$repo_package_path/repodata"
            ((cleanup_count++))
        fi
    fi
    
    if [[ $cleanup_count -gt 0 ]]; then
    log "I" "$(align_repo_name "$repo_name"): Cleaned up $cleanup_count old/misplaced repodata directories" 1
    fi
    
    return $cleanup_count
}

# Clean up uninstalled packages from local repositories (performance optimized)
function cleanup_uninstalled_packages() {
    local cleanup_phase="${1:-uninstalled}"
    if [[ "$cleanup_phase" != uninstalled && "$cleanup_phase" != obsolete ]]; then
        log "E" "Invalid package cleanup phase: $cleanup_phase"
        return 1
    fi
    log "I" "🧹 Checking packages to clean up ($cleanup_phase)..."
    
    # Early check: Skip cleanup if no repositories exist
    local repo_count=0
    for repo_dir in "$LOCAL_REPO_PATH"/*; do
        [[ -d "$repo_dir" ]] && ((repo_count++))
    done
    
    if [[ $repo_count -eq 0 ]]; then
        log "I" "✅ No repositories found, skipping cleanup"
        return 0
    fi
    
    # Get comprehensive list of installed packages with full metadata (optimized query)
    local installed_packages_file
    installed_packages_file=$(mktemp)
    
    log "I" "📋 Building comprehensive installed packages list..."
    # Ensure DNF_CMD array populated
    get_dnf_cmd
    
    # Use optimized DNF query with better performance
    local dnf_start_time
    dnf_start_time=$(date +%s)
    
    if ! (set -o pipefail
        timeout "$DNF_CACHE_TIMEOUT" "${DNF_CMD[@]}" repoquery --installed --qf "%{name}|%{epoch}|%{version}|%{release}|%{arch}" 2>/dev/null |
            sed 's/(none)/0/g' | sort -u > "$installed_packages_file"
    ); then
        log "W" "Could not get comprehensive installed package list for cleanup"
        rm -f "$installed_packages_file"
        return 1
    fi
    
    local installed_count
    installed_count=$(wc -l < "$installed_packages_file")
    local dnf_duration=$(($(date +%s) - dnf_start_time))
    log "I" "📦 Found $installed_count installed packages in ${dnf_duration}s"
    
    if [[ $installed_count -eq 0 ]]; then
        log "W" "No installed packages found, skipping cleanup"
        rm -f "$installed_packages_file"
        return 1
    fi
    
    local -A installed_nevras=() installed_name_arch=()
    local pkg_name epoch version release arch
    local invalid_installed_metadata=0
    while IFS='|' read -r pkg_name epoch version release arch; do
        if [[ -z "$pkg_name" || -z "$version" || -z "$release" || -z "$arch" ]]; then
            invalid_installed_metadata=1
            break
        fi
        [[ "$epoch" == "(none)" || -z "$epoch" ]] && epoch=0
        installed_nevras["${pkg_name}|${epoch}|${version}|${release}|${arch}"]=1
        installed_name_arch["${pkg_name}|${arch}"]=1
    done < "$installed_packages_file"
    if [[ $invalid_installed_metadata -eq 1 ]]; then
        log "E" "Invalid installed package metadata; skipping cleanup"
        rm -f "$installed_packages_file"
        return 1
    fi
    
    local total_removed=0
    local total_would_remove=0
    local repos_cleaned=0
    local total_rpms_checked=0
    
    log "I" "🔍 Scanning repositories for $cleanup_phase packages..."
    local cleanup_start_time
    cleanup_start_time=$(date +%s)
    
    # Check each repository for packages that are no longer installed
    for repo_dir in "$LOCAL_REPO_PATH"/*; do
        if [[ -d "$repo_dir" ]]; then
            local repo_name
            repo_name=$(basename "$repo_dir")
            
            # Skip if this repo should not be processed
            if ! should_process_repo "$repo_name"; then
                continue
            fi
            
            local is_manual=false
            for manual_repo in "${MANUAL_REPOS[@]}"; do
                if [[ "$repo_name" == "$manual_repo" ]]; then
                    is_manual=true
                    break
                fi
            done
            
            if [[ $is_manual == true && "$cleanup_phase" == uninstalled ]]; then
                log "I" "$(align_repo_name "$repo_name"): Skipping uninstalled cleanup for manual repository" 1
                continue
            fi
            
            local repo_path
            repo_path=$(get_repo_path "$repo_name")
            
            if [[ ! -d "$repo_path" ]]; then
                continue
            fi
            
            local repo_start_time
            repo_start_time=$(date +%s)
            
            # RPMs referenced as module artifacts in current module metadata must
            # survive cleanup even though they are not installed themselves
            # (upstream keeps old modulemd artifact NEVRAs valid for module
            # resolution). Without this, cleanup deletes what
            # download_module_artifact_rpms() just fetched, forcing a redundant
            # re-download every single run.
            local repo_base_path
            repo_base_path=$(get_repo_base_path "$repo_name")
            local -A protected_module_nevras=()
            local protected_count=0
            while IFS= read -r protected_nevra; do
                [[ -n "$protected_nevra" ]] || continue
                protected_module_nevras["$protected_nevra"]=1
                ((protected_count++))
            done < <(get_module_artifact_nevras "$repo_base_path")
            if [[ $protected_count -gt 0 ]]; then
                log "D" "$(align_repo_name "$repo_name"): Protecting $protected_count module artifact NEVRA(s) from cleanup" 2
            fi
            
            # PERFORMANCE OPTIMIZATION: Count RPMs first for early exit
            local total_rpms
            total_rpms=$(find "$repo_path" -name "*.rpm" -type f 2>/dev/null | wc -l)
            
            if [[ $total_rpms -eq 0 ]]; then
                continue
            fi
            
            log "I" "$(align_repo_name "$repo_name"): Checking $total_rpms packages for removal" 1
            total_rpms_checked=$((total_rpms_checked + total_rpms))
            
            # PERFORMANCE OPTIMIZATION: Batch process RPM metadata extraction
            local rpm_files_array=()
            local -A rpm_metadata_by_path=()
            local -A verified_replacements=() replacement_candidates=()
            local -A newest_manual_metadata=() older_manual_paths=() protected_packages=()
            local keep_package keep_repo keep_name keep_epoch keep_version keep_release keep_arch keep_extra
            for keep_package in "${CLEANUP_KEEP_PACKAGES[@]}"; do
                IFS='|' read -r keep_repo keep_name keep_epoch keep_version keep_release keep_arch keep_extra <<< "$keep_package"
                if [[ -z "$keep_repo" || -z "$keep_name" || ! "$keep_epoch" =~ ^[0-9]+$ ||
                      -z "$keep_version" || -z "$keep_release" || -z "$keep_arch" || -n "$keep_extra" ]]; then
                    log "E" "Invalid cleanup retention entry: $keep_package"
                    rm -f "$installed_packages_file"
                    return 1
                fi
                protected_packages["$keep_package"]=1
            done
            
            # Build array of RPM files
            while IFS= read -r rpm_file; do
                [[ -n "$rpm_file" ]] && rpm_files_array+=("$rpm_file")
            done < <(find "$repo_path" -name "*.rpm" -type f 2>/dev/null)
            
            if [[ ${#rpm_files_array[@]} -eq 0 ]]; then
                continue
            fi
            
            # MAJOR PERFORMANCE IMPROVEMENT: Batch RPM queries using parallel processing
            local batch_size=$BATCH_SIZE  # Unified batch size for rpm metadata queries
            local processed_rpms=0
            local rpms_to_remove=()
            local removed_count=0
            local would_remove_count=0
            
            # Process RPMs in batches for better performance
            while [[ $processed_rpms -lt ${#rpm_files_array[@]} ]]; do
                local batch_end=$((processed_rpms + batch_size))
                [[ $batch_end -gt ${#rpm_files_array[@]} ]] && batch_end=${#rpm_files_array[@]}
                
                # Create batch array
                local batch_files=()
                for ((i=processed_rpms; i<batch_end; i++)); do
                    batch_files+=("${rpm_files_array[i]}")
                done
                
                # PERFORMANCE OPTIMIZATION: Use rpm query with multiple files at once
                local batch_metadata
                if batch_metadata=$(rpm -qp --nosignature --nodigest --queryformat "%{NAME}|%{EPOCH}|%{VERSION}|%{RELEASE}|%{ARCH}\n" "${batch_files[@]}" 2>/dev/null) && [[ -n "$batch_metadata" ]]; then

                    # Map metadata back to file paths without relying on filenames, since
                    # third-party repos may ship upstream artifact names (gh_2.98.0_linux_amd64.rpm).
                    local meta_name meta_epoch meta_version meta_release meta_arch
                    local meta_line_count
                    meta_line_count=$(grep -c . <<< "$batch_metadata")
                    if (( meta_line_count == ${#batch_files[@]} )); then
                        # rpm emits one line per input file, so positions line up
                        local meta_index=0
                        while IFS='|' read -r meta_name meta_epoch meta_version meta_release meta_arch; do
                            [[ -z "$meta_name" ]] && continue
                            [[ "$meta_epoch" == "(none)" || -z "$meta_epoch" ]] && meta_epoch="0"
                            rpm_metadata_by_path["${batch_files[meta_index]}"]="${meta_name}|${meta_epoch}|${meta_version}|${meta_release}|${meta_arch}"
                            ((meta_index++))
                        done <<< "$batch_metadata"
                    else
                        # Partial query failure: resolve individually so paths stay accurate
                        local single_meta
                        for rpm_file in "${batch_files[@]}"; do
                            if ! single_meta=$(rpm -qp --nosignature --nodigest --queryformat "%{NAME}|%{EPOCH}|%{VERSION}|%{RELEASE}|%{ARCH}" "$rpm_file" 2>/dev/null); then
                                log "W" "Could not read RPM metadata; retaining: $rpm_file"
                                continue
                            fi
                            IFS='|' read -r meta_name meta_epoch meta_version meta_release meta_arch <<< "$single_meta"
                            [[ -z "$meta_name" ]] && continue
                            [[ "$meta_epoch" == "(none)" || -z "$meta_epoch" ]] && meta_epoch="0"
                            rpm_metadata_by_path["$rpm_file"]="${meta_name}|${meta_epoch}|${meta_version}|${meta_release}|${meta_arch}"
                        done
                    fi

                else
                    # Fallback: Process individually if batch fails
                    log "W" "Batch RPM query failed for $repo_name, falling back to individual queries" 2
                    
                    for rpm_file in "${batch_files[@]}"; do
                        local rpm_metadata
                        if rpm_metadata=$(rpm -qp --nosignature --nodigest --queryformat "%{NAME}|%{EPOCH}|%{VERSION}|%{RELEASE}|%{ARCH}" "$rpm_file" 2>/dev/null); then
                            IFS='|' read -r pkg_name epoch version release arch <<< "$rpm_metadata"
                            [[ "$epoch" == "(none)" || -z "$epoch" ]] && epoch=0
                            rpm_metadata_by_path["$rpm_file"]="${pkg_name}|${epoch}|${version}|${release}|${arch}"
                        else
                            log "W" "Could not read RPM metadata; retaining: $rpm_file"
                        fi
                    done

                fi
                
                processed_rpms=$batch_end
                
                # Show progress for large repositories
                if [[ $total_rpms -gt 100 ]]; then
                    local progress_percent=$(( (processed_rpms * 100) / total_rpms ))
                    log "D" "   Progress: $processed_rpms/$total_rpms packages checked (${progress_percent}%)" 2
                fi
            done
            
            if [[ "$cleanup_phase" == obsolete && $is_manual == true ]]; then
                local name_arch comparison best_meta best_epoch best_version best_release
                for rpm_file in "${rpm_files_array[@]}"; do
                    local rpm_metadata="${rpm_metadata_by_path["$rpm_file"]:-}"
                    if [[ -z "$rpm_metadata" ]]; then
                        log "E" "Cannot safely select newest manual RPMs; unreadable metadata: $rpm_file"
                        rm -f "$installed_packages_file"
                        return 1
                    fi
                    IFS='|' read -r pkg_name epoch version release arch <<< "$rpm_metadata"
                    if [[ -z "$pkg_name" || -z "$arch" ]]; then
                        log "E" "Invalid manual RPM metadata: $rpm_file"
                        rm -f "$installed_packages_file"
                        return 1
                    fi
                    name_arch="${pkg_name}|${arch}"
                    best_meta="${newest_manual_metadata["$name_arch"]:-}"
                    if [[ -z "$best_meta" ]]; then
                        if ! compare_package_evr "$epoch" "$version" "$release" "$epoch" "$version" "$release" >/dev/null; then
                            rm -f "$installed_packages_file"
                            return 1
                        fi
                        newest_manual_metadata["$name_arch"]="$rpm_metadata"
                    else
                        IFS='|' read -r _ best_epoch best_version best_release _ <<< "$best_meta"
                        if ! comparison=$(compare_package_evr "$epoch" "$version" "$release" "$best_epoch" "$best_version" "$best_release"); then
                            rm -f "$installed_packages_file"
                            return 1
                        fi
                        [[ "$comparison" != 1 ]] || newest_manual_metadata["$name_arch"]="$rpm_metadata"
                    fi
                done
                for rpm_file in "${rpm_files_array[@]}"; do
                    rpm_metadata="${rpm_metadata_by_path["$rpm_file"]}"
                    IFS='|' read -r pkg_name epoch version release arch <<< "$rpm_metadata"
                    name_arch="${pkg_name}|${arch}"
                    IFS='|' read -r _ best_epoch best_version best_release _ <<< "${newest_manual_metadata["$name_arch"]}"
                    if ! comparison=$(compare_package_evr "$epoch" "$version" "$release" "$best_epoch" "$best_version" "$best_release"); then
                        rm -f "$installed_packages_file"
                        return 1
                    fi
                    if [[ "$comparison" == -1 ]]; then
                        older_manual_paths["$rpm_file"]=1
                        replacement_candidates["$name_arch"]=1
                    fi
                done
                for rpm_file in "${rpm_files_array[@]}"; do
                    rpm_metadata="${rpm_metadata_by_path["$rpm_file"]}"
                    IFS='|' read -r pkg_name epoch version release arch <<< "$rpm_metadata"
                    name_arch="${pkg_name}|${arch}"
                    [[ -n "${replacement_candidates["$name_arch"]:-}" &&
                       "$rpm_metadata" == "${newest_manual_metadata["$name_arch"]}" &&
                       -z "${verified_replacements["$name_arch"]:-}" ]] || continue
                    if rpm -K --nosignature "$rpm_file" >/dev/null 2>&1; then
                        verified_replacements["$name_arch"]=1
                    else
                        log "W" "RPM integrity check failed; retaining previous versions of $pkg_name.$arch: $rpm_file"
                    fi
                done
            fi

            # Only a complete, exact installed RPM in this repository may replace
            # older versions. Check after all batches, independent of file order.
            if [[ "$cleanup_phase" == obsolete && $is_manual == false ]]; then
                for rpm_file in "${rpm_files_array[@]}"; do
                    local rpm_metadata="${rpm_metadata_by_path["$rpm_file"]:-}"
                    [[ -n "$rpm_metadata" ]] || continue
                    IFS='|' read -r pkg_name epoch version release arch <<< "$rpm_metadata"
                    if [[ -z "${installed_nevras["$rpm_metadata"]:-}" &&
                          -n "${installed_name_arch["${pkg_name}|${arch}"]:-}" &&
                          -z "${protected_module_nevras["${pkg_name}-${epoch}:${version}-${release}.${arch}"]:-}" ]]; then
                        replacement_candidates["${pkg_name}|${arch}"]=1
                    fi
                done
                for rpm_file in "${rpm_files_array[@]}"; do
                    local rpm_metadata="${rpm_metadata_by_path["$rpm_file"]:-}"
                    [[ -n "$rpm_metadata" && -n "${installed_nevras["$rpm_metadata"]:-}" ]] || continue
                    IFS='|' read -r pkg_name epoch version release arch <<< "$rpm_metadata"
                    [[ -n "${replacement_candidates["${pkg_name}|${arch}"]:-}" ]] || continue
                    if rpm -K --nosignature "$rpm_file" >/dev/null 2>&1; then
                        verified_replacements["${pkg_name}|${arch}"]=1
                    else
                        log "W" "RPM integrity check failed; retaining previous versions of $pkg_name.$arch: $rpm_file"
                    fi
                done
            fi

            for rpm_file in "${rpm_files_array[@]}"; do
                local rpm_metadata="${rpm_metadata_by_path["$rpm_file"]:-}"
                [[ -n "$rpm_metadata" ]] || continue
                IFS='|' read -r pkg_name epoch version release arch <<< "$rpm_metadata"
                [[ "$epoch" == "(none)" || -z "$epoch" ]] && epoch=0
                if [[ -n "${protected_module_nevras["${pkg_name}-${epoch}:${version}-${release}.${arch}"]:-}" ||
                      -n "${protected_packages["${repo_name}|${rpm_metadata}"]:-}" ||
                      ( $is_manual == false && -n "${installed_nevras["$rpm_metadata"]:-}" ) ]]; then
                    continue
                fi
                local name_arch="${pkg_name}|${arch}"
                if [[ "$cleanup_phase" == uninstalled ]]; then
                    [[ -n "${installed_name_arch["$name_arch"]:-}" ]] && continue
                elif [[ $is_manual == true ]]; then
                    [[ -n "${older_manual_paths["$rpm_file"]:-}" &&
                       -n "${verified_replacements["$name_arch"]:-}" ]] || continue
                else
                    [[ -n "${installed_name_arch["$name_arch"]:-}" &&
                       -n "${verified_replacements["$name_arch"]:-}" ]] || continue
                fi
                if [[ $DRY_RUN -eq 1 ]]; then
                    log "I" "🔍 Would remove $cleanup_phase: $pkg_name (from $repo_name)" 2
                    ((would_remove_count++))
                else
                    log "I" "🗑️  Removing $cleanup_phase: $pkg_name (from $repo_name)" 2
                    rpms_to_remove+=("$rpm_file")
                    ((removed_count++))
                fi
            done

            # PERFORMANCE OPTIMIZATION: Batch remove files in chunks to avoid command line limits
            if [[ ${#rpms_to_remove[@]} -gt 0 && $DRY_RUN -eq 0 ]]; then
                local remove_batch_size=$BATCH_SIZE
                local remove_processed=0
                
                while [[ $remove_processed -lt ${#rpms_to_remove[@]} ]]; do
                    local remove_end=$((remove_processed + remove_batch_size))
                    [[ $remove_end -gt ${#rpms_to_remove[@]} ]] && remove_end=${#rpms_to_remove[@]}
                    
                    local remove_batch=()
                    for ((i=remove_processed; i<remove_end; i++)); do
                        remove_batch+=("${rpms_to_remove[i]}")
                    done
                    
                    if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                        if ! sudo rm -f "${remove_batch[@]}"; then
                            log "E" "Failed to remove $cleanup_phase RPMs from $repo_name"
                            rm -f "$installed_packages_file"
                            return 1
                        fi
                    else
                        if ! rm -f "${remove_batch[@]}"; then
                            log "E" "Failed to remove $cleanup_phase RPMs from $repo_name"
                            rm -f "$installed_packages_file"
                            return 1
                        fi
                    fi
                    
                    remove_processed=$remove_end
                done
            fi
            
            local repo_duration=$(($(date +%s) - repo_start_time))
            
            if [[ $DRY_RUN -eq 1 ]]; then
                if [[ $would_remove_count -gt 0 ]]; then
                    ((repos_cleaned++))
                    total_would_remove=$((total_would_remove + would_remove_count))
                    echo -e "\e[35m$(align_repo_name "$repo_name"): Would remove $would_remove_count $cleanup_phase packages in ${repo_duration}s (dry-run)\e[0m"
                fi
            else
                if [[ $removed_count -gt 0 ]]; then
                    ((repos_cleaned++))
                    total_removed=$((total_removed + removed_count))
                    echo -e "\e[33m$(align_repo_name "$repo_name"): Removed $removed_count $cleanup_phase packages in ${repo_duration}s\e[0m"
                    # Removal alters repository contents; mark repo changed for metadata update
                    CHANGED_REPOS["$repo_name"]=1
                fi
            fi
            
        fi
    done
    
    local cleanup_duration=$(($(date +%s) - cleanup_start_time))
    
    # Cleanup temporary files
    rm -f "$installed_packages_file"
    
    if [[ $DRY_RUN -eq 1 ]]; then
        if [[ $total_would_remove -gt 0 ]]; then
            log "I" "🔍 DRY RUN: Would remove $total_would_remove $cleanup_phase packages from $repos_cleaned repositories"
            log "I" "📊 Performance: Checked $total_rpms_checked RPM files in ${cleanup_duration}s"
        else
            log "I" "🔍 DRY RUN: No $cleanup_phase packages found to remove"
        fi
    else
        if [[ $total_removed -gt 0 ]]; then
            log "I" "✅ Cleanup completed: $total_removed $cleanup_phase packages removed from $repos_cleaned repositories"
            log "I" "📊 Performance: Processed $total_rpms_checked RPM files in ${cleanup_duration}s"
        else
            log "I" "✅ No $cleanup_phase packages found to remove"
            log "I" "📊 Performance: Checked $total_rpms_checked RPM files in ${cleanup_duration}s"
        fi
    fi
}

# Count packages that belong to selected repos (honors --repos/--exclude-repos)
function count_packages_for_selected_repos() {
    local pkgs="$1"
    declare -A allowed=() excluded=()
    # Build excluded set
    if [[ -n "$EXCLUDE_REPOS" ]]; then
        IFS=',' read -ra _ex <<< "$EXCLUDE_REPOS"
        for r in "${_ex[@]}"; do excluded["$r"]=1; done
    fi
    # Build allowed set
    if [[ -n "$REPOS" ]]; then
        IFS=',' read -ra _req <<< "$REPOS"
        for r in "${_req[@]}"; do [[ -z ${excluded[$r]+x} ]] && allowed["$r"]=1; done
    else
        # Default: all known repos except excluded
        for r in "${!available_repo_packages[@]}"; do [[ -z ${excluded[$r]+x} ]] && allowed["$r"]=1; done
        for r in "${MANUAL_REPOS[@]}"; do [[ -z ${excluded[$r]+x} ]] && allowed["$r"]=1; done
    fi
    # Ensure lookup index exists before resolving @System
    build_repo_lookup_index

    local count=0
    while IFS='|' read -r name epoch ver rel arch repo; do
        [[ -z "$name" ]] && continue
        [[ "$epoch" == "(none)" || -z "$epoch" ]] && epoch="0"
        local eff="$repo"
        if [[ "$eff" == "@System" || "$eff" == "System" || "$eff" == "@commandline" || "$eff" == "Invalid" ]]; then
            eff=$(determine_repo_source "$name" "$epoch" "$ver" "$rel" "$arch") || eff=""
        fi
        [[ -z "$eff" ]] && continue
        if [[ -n ${allowed["$eff"]+x} ]]; then
            ((count++))
        fi
    done <<< "$pkgs"
    printf '%s\n' "$count"
}

# Determine actual repository source for @System packages (like original script)
function determine_repo_from_installed() {
    local package_name="$1"
    local package_version="$2"
    local package_release="$3"
    local package_arch="$4"
    
    # Method 1: Use dnf list installed to get repo info
    local repo_info
    get_dnf_cmd
    repo_info=$("${DNF_CMD[@]}" list installed "$package_name" 2>/dev/null | grep -E "^${package_name}" | awk '{print $3}' | head -1)
    
    local clean_repo="$repo_info"
    while [[ "$clean_repo" == @* ]]; do
        clean_repo="${clean_repo#@}"
    done
    if [[ -n "$clean_repo" && "$clean_repo" != "System" &&
          "$clean_repo" != "commandline" && "$clean_repo" != "Invalid" ]]; then
    log "D" "Found installed repo via DNF: $clean_repo" 2
        echo "$clean_repo"
        return 0
    fi
    
    # Method 1.5: an exact package file in a configured manual repository is
    # stronger evidence than the vendor heuristic below (manual repos have no
    # upstream, so their packages must never be routed to a downloadable repo)
    local manual_repo manual_repo_path manual_file
    for manual_repo in "${MANUAL_REPOS[@]}"; do
        [[ -z "$manual_repo" ]] && continue
        [[ " ${REPOSITORIES[*]} " == *" $manual_repo "* ]] || continue
        manual_repo_path=$(get_repo_path "$manual_repo") || continue
        [[ -d "$manual_repo_path" ]] || continue
        manual_file=$(find "$manual_repo_path" -maxdepth 1 -name "${package_name}-${package_version}-${package_release}.${package_arch}.rpm" -type f 2>/dev/null | head -1)
        if [[ -n "$manual_file" ]]; then
            log "D" "Found exact package file in manual repository: $manual_repo" 2
            echo "$manual_repo"
            return 0
        fi
    done
    
    # With an explicit major, only metadata/manual files establish a source.
    [[ -z "$REPO_OS_MAJOR" ]] || return 1

    # Method 2: Try rpm query for vendor/packager info
    local rpm_info
    rpm_info=$(rpm -qi "$package_name" 2>/dev/null | grep -E "^(Vendor|Packager|URL)" | head -1)

    # Helm is published in Oracle Linux's developer EPEL repository, but an
    # installed package is commonly reported by DNF as coming from @System.
    if [[ "$package_name" == "helm" ]]; then
        echo "ol9_developer_EPEL"
        return 0
    fi
    
    if [[ "$rpm_info" == *"Oracle"* ]]; then
        # Try to guess Oracle repo based on package characteristics
        case "$package_name" in
            *kernel*|*glibc*|*systemd*) echo "ol9_baseos_latest" ;;
            *devel*|*headers*) echo "ol9_codeready_builder" ;;
            *EPEL*|*epel*) echo "ol9_developer_EPEL" ;;
            *) echo "ol9_appstream" ;;
        esac
        return 0
    fi
    
    # Method 3: Fallback - return empty to trigger repo search
    return 1
}

function determine_repo_source() {
    local package_name="$1"
    local epoch_version="$2"
    local package_version="$3"
    local package_release="$4"
    local package_arch="$5"
    if [[ -n ${MYREPO_BREAK_DETERMINE+x} && -z ${MYREPO_TEST_BREAK_DETERMINE+x} ]]; then export MYREPO_TEST_BREAK_DETERMINE=$MYREPO_BREAK_DETERMINE; fi
    if [[ -n ${MYREPO_BREAK_DETERMINE_COUNT+x} && -z ${MYREPO_TEST_BREAK_DETERMINE_COUNT+x} ]]; then export MYREPO_TEST_BREAK_DETERMINE_COUNT=$MYREPO_BREAK_DETERMINE_COUNT; fi
    if [[ ${MYREPO_TEST_BREAK_DETERMINE:-0} -eq 1 ]]; then
        local left_d=${MYREPO_TEST_BREAK_DETERMINE_COUNT:-5}
        if (( left_d > 0 )); then
            read -rp "[BREAK determine_repo_source #$((MYREPO_TEST_BREAK_DETERMINE_COUNT-left_d+1))] $package_name $epoch_version $package_version-$package_release.$package_arch (Enter step, c=continue, q=quit) > " _brk2
            case "$_brk2" in
                q|Q) echo "Aborted by user at determine_repo_source" >&2; exit 1 ;;
                c|C) export MYREPO_TEST_BREAK_DETERMINE=0 ;;
            esac
            left_d=$((left_d-1))
            export MYREPO_TEST_BREAK_DETERMINE_COUNT=$left_d
            (( left_d == 0 )) && export MYREPO_TEST_BREAK_DETERMINE=0
        fi
    fi
    
    # Reconstruct expected package string
    local expected_package
    if [[ -n "$epoch_version" && "$epoch_version" != "0" && "$epoch_version" != "(none)" ]]; then
        expected_package="${package_name}|${epoch_version}|${package_version}|${package_release}|${package_arch}"
    else
        expected_package="${package_name}|0|${package_version}|${package_release}|${package_arch}"
    fi
    
    # Fast path: direct hash lookup
    local repo_found="${repo_package_lookup[$expected_package]:-}"
    if [[ -n "$repo_found" ]]; then
        echo "$repo_found"
        return 0
    fi

    # Fallback: linear scan then index
    for repo in "${!available_repo_packages[@]}"; do
        if echo "${available_repo_packages[$repo]}" | grep -Fxq "$expected_package"; then
            repo_package_lookup["$expected_package"]="$repo"
            echo "$repo"
            return 0
        fi
    done

    # Use package-specific repository knowledge when metadata lookup misses.
    local fallback_repo
    fallback_repo=$(determine_repo_from_installed "$package_name" "$package_version" "$package_release" "$package_arch") || fallback_repo=""
    if [[ -n "$fallback_repo" ]]; then
        echo "$fallback_repo"
        return 0
    fi
    
    # No match
    echo "Invalid"
    return 1
}

# Build or rebuild the repo_package_lookup index for O(1) package->repo resolution.
function build_repo_lookup_index() {
    # Avoid rebuilding if already populated and not forced; size heuristic
    if [[ ${#repo_package_lookup[@]} -gt 0 ]]; then
        log "D" "Repo lookup index already populated (${#repo_package_lookup[@]} entries)" 3
        return 0
    fi
    local start_ts=$(date +%s)
    local repo
    local count=0
    for repo in "${!available_repo_packages[@]}"; do
        # Read each line (package signature) and assign repo
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            repo_package_lookup["$line"]="$repo"
            ((count++))
        done <<< "${available_repo_packages[$repo]}"
    done
    local dur=$(( $(date +%s) - start_ts ))
    log "D" "Built repo lookup index with $count entries in ${dur}s" 2
}

# Benchmark repository lookup performance (diagnostic)
function benchmark_repo_lookup() {
    local iterations=${1:-2000}
    local keys_file
    keys_file=$(mktemp)
    # Collect up to N keys (rebuild if empty)
    if [[ ${#repo_package_lookup[@]} -eq 0 ]]; then
        build_repo_lookup_index
    fi
    printf '%s\n' "${!repo_package_lookup[@]}" | head -n "$iterations" > "$keys_file"
    local count=$(wc -l < "$keys_file")
    if [[ $count -eq 0 ]]; then
        log "W" "Benchmark skipped: no indexed packages" 1
        rm -f "$keys_file"; return 0
    fi
    local start=$(date +%s%3N 2>/dev/null || date +%s)
    local key repo
    while IFS= read -r key; do
        repo="${repo_package_lookup[$key]}"
        [[ -z "$repo" ]] && { log "D" "Lookup miss in benchmark (unexpected)" 3; }
    done < "$keys_file"
    local end=$(date +%s%3N 2>/dev/null || date +%s)
    local elapsed_ms=$((end - start))
    log "I" "📊 Lookup benchmark: $count lookups in ${elapsed_ms}ms (~$(( elapsed_ms>0 ? (count*1000/elapsed_ms) : 0 )) ops/sec)" 1
    rm -f "$keys_file"
}

# Check and diagnose permission issues
function diagnose_permissions() {
    log "I" "🔍 Diagnosing permission setup..."
    
    # Current user context
    log "I" "Current user: $(whoami) (EUID=$EUID)"
    if [[ -n "$SUDO_USER" ]]; then
        log "I" "Original user: $SUDO_USER (running under sudo)"
    fi
    
    # Writable locations
    local locations=("/tmp" "$HOME" "/var/cache" "$LOCAL_REPO_PATH")
    for location in "${locations[@]}"; do
        if [[ -d "$location" ]]; then
            if [[ -w "$location" ]]; then
                log "D" "✅ Write access to: $location" 2
            else
                log "W" "❌ No write access to: $location"
            fi
        else
            log "W" "❌ Directory does not exist: $location"
        fi
    done
    
    # Check DNF access
    get_dnf_cmd
    log "I" "DNF command will be: ${DNF_CMD[*]}" 1
    
    # Test DNF access
    local test_result
    if test_result=$(timeout "$SUDO_TEST_TIMEOUT" "${DNF_CMD[@]}" --version 2>&1); then
        log "D" "✅ DNF access working" 2
    else
        log "E" "❌ DNF access failed: $test_result"
        log "E" "This may indicate permission issues or DNF configuration problems"
        return 1
    fi
    
    return 0
}

# Flexible table border drawing function that accepts border type
function draw_table_border_flex() {
    local border_type="${1:-top}"  # top, middle, bottom
    local column_widths=("$TABLE_REPO_WIDTH" "$TABLE_NEW_WIDTH" "$TABLE_UPDATE_WIDTH" "$TABLE_EXISTS_WIDTH" "$TABLE_STATUS_WIDTH")
    
    # Border characters
    local left middle right horizontal
    case "$border_type" in
        "top")
            left="╔" middle="╤" right="╗" horizontal="═"
            ;;
        "middle")
            left="╟" middle="┼" right="╢" horizontal="─"
            ;;
        "bottom")
            left="╚" middle="╧" right="╝" horizontal="═"
            ;;
        *)
            left="╟" middle="┼" right="╢" horizontal="─"
            ;;
    esac
    
    printf "%s" "$left"
    for i in "${!column_widths[@]}"; do
        # Create horizontal line by repeating the character
        # Add 2 extra characters for padding (space before and after content)
        local total_width=$((column_widths[i] + 2))
        local line=""
        for ((j=0; j<total_width; j++)); do
            line+="$horizontal"
        done
        printf "%s" "$line"
        if [[ $i -lt $((${#column_widths[@]} - 1)) ]]; then
            printf "%s" "$middle"
        fi
    done
    printf "%s\n" "$right"
}

# Flexible table header drawing function
function draw_table_header_flex() {
    local headers=("Repository" "New" "Update" "Exists" "Status")
    local column_widths=("$TABLE_REPO_WIDTH" "$TABLE_NEW_WIDTH" "$TABLE_UPDATE_WIDTH" "$TABLE_EXISTS_WIDTH" "$TABLE_STATUS_WIDTH")
    local alignments=("left" "right" "right" "right" "left")  # left or right
    
    printf "║"
    for i in "${!headers[@]}"; do
        if [[ "${alignments[i]}" == "right" ]]; then
            printf " %*s " "${column_widths[i]}" "${headers[i]}"
        else
            printf " %-*s " "${column_widths[i]}" "${headers[i]}"
        fi
        if [[ $i -lt $((${#headers[@]} - 1)) ]]; then
            printf "│"
        fi
    done
    printf "║\n"
}

# Flexible table row drawing function
function draw_table_row_flex() {
    local repo="$1"
    local new="$2"
    local update="$3"
    local exists="$4"
    local status="$5"
    
    local values=("$repo" "$new" "$update" "$exists" "$status")
    local column_widths=("$TABLE_REPO_WIDTH" "$TABLE_NEW_WIDTH" "$TABLE_UPDATE_WIDTH" "$TABLE_EXISTS_WIDTH" "$TABLE_STATUS_WIDTH")
    local alignments=("left" "right" "right" "right" "left")  # left or right
    
    # Truncate long repo names
    if [[ ${#repo} -gt $TABLE_REPO_WIDTH ]]; then
        values[0]="${repo:0:$((TABLE_REPO_WIDTH-3))}..."
    fi
    
    printf "║"
    for i in "${!values[@]}"; do
        if [[ "${alignments[i]}" == "right" ]]; then
            printf " %*s " "${column_widths[i]}" "${values[i]}"
        else
            printf " %-*s " "${column_widths[i]}" "${values[i]}"
        fi
        if [[ $i -lt $((${#values[@]} - 1)) ]]; then
            printf "│"
        fi
    done
    printf "║\n"
}

# Visually separates the run's main pipeline stages (package sync, metadata
# update, shared/remote sync) so each phase's feedback is clearly scoped
# instead of blending into the previous phase's log output.
function print_phase_banner() {
    local phase_num="$1"
    local phase_total="$2"
    local title="$3"
    local skip_reason="${4:-}"

    echo
    if [[ -n "$skip_reason" ]]; then
        echo -e "\e[1;33m▶▶▶ PHASE ${phase_num}/${phase_total}: ${title} — SKIPPED (${skip_reason}) ◀◀◀\e[0m"
    else
        echo -e "\e[1;35m▶▶▶ PHASE ${phase_num}/${phase_total}: ${title} ◀◀◀\e[0m"
    fi
}

# Border/header/row drawing for the metadata-update phase summary table.
# Mirrors draw_table_border_flex/header/row but with columns relevant to
# repodata regeneration instead of package NEW/UPDATE/EXISTS counts.
function draw_metadata_table_border() {
    local border_type="${1:-top}"  # top, middle, bottom
    local column_widths=("$TABLE_REPO_WIDTH" "$TABLE_METADATA_WIDTH" "$TABLE_ARTIFACTS_WIDTH" "$TABLE_STATUS_WIDTH")

    local left middle right horizontal
    case "$border_type" in
        "top")
            left="╔" middle="╤" right="╗" horizontal="═"
            ;;
        "bottom")
            left="╚" middle="╧" right="╝" horizontal="═"
            ;;
        *)
            left="╟" middle="┼" right="╢" horizontal="─"
            ;;
    esac

    printf "%s" "$left"
    for i in "${!column_widths[@]}"; do
        local total_width=$((column_widths[i] + 2))
        local line=""
        for ((j=0; j<total_width; j++)); do
            line+="$horizontal"
        done
        printf "%s" "$line"
        if [[ $i -lt $((${#column_widths[@]} - 1)) ]]; then
            printf "%s" "$middle"
        fi
    done
    printf "%s\n" "$right"
}

function draw_metadata_table_header() {
    local headers=("Repository" "Metadata" "Artifacts" "Status")
    local column_widths=("$TABLE_REPO_WIDTH" "$TABLE_METADATA_WIDTH" "$TABLE_ARTIFACTS_WIDTH" "$TABLE_STATUS_WIDTH")
    local alignments=("left" "right" "right" "left")

    printf "║"
    for i in "${!headers[@]}"; do
        if [[ "${alignments[i]}" == "right" ]]; then
            printf " %*s " "${column_widths[i]}" "${headers[i]}"
        else
            printf " %-*s " "${column_widths[i]}" "${headers[i]}"
        fi
        if [[ $i -lt $((${#headers[@]} - 1)) ]]; then
            printf "│"
        fi
    done
    printf "║\n"
}

function draw_metadata_table_row() {
    local repo="$1"
    local metadata="$2"
    local artifacts="$3"
    local status="$4"

    local values=("$repo" "$metadata" "$artifacts" "$status")
    local column_widths=("$TABLE_REPO_WIDTH" "$TABLE_METADATA_WIDTH" "$TABLE_ARTIFACTS_WIDTH" "$TABLE_STATUS_WIDTH")
    local alignments=("left" "right" "right" "left")

    if [[ ${#repo} -gt $TABLE_REPO_WIDTH ]]; then
        values[0]="${repo:0:$((TABLE_REPO_WIDTH-3))}..."
    fi

    printf "║"
    for i in "${!values[@]}"; do
        if [[ "${alignments[i]}" == "right" ]]; then
            printf " %*s " "${column_widths[i]}" "${values[i]}"
        else
            printf " %-*s " "${column_widths[i]}" "${values[i]}"
        fi
        if [[ $i -lt $((${#values[@]} - 1)) ]]; then
            printf "│"
        fi
    done
    printf "║\n"
}

function filter_and_prepare_packages() {
    local input_packages="$1"  # multiline string
    if [[ -z "$input_packages" ]]; then
        echo ""; return 0
    fi
    local total_packages
    total_packages=$(printf '%s\n' "$input_packages" | wc -l)
    local filter_start_time
    filter_start_time=$(date +%s)
    local temp_raw temp_filtered temp_sorted temp_deduped
    temp_raw=$(mktemp); temp_filtered=$(mktemp); temp_sorted=$(mktemp); temp_deduped=$(mktemp)
    printf '%s\n' "$input_packages" > "$temp_raw"
    local invalid_skipped=0 filtered_count=0 duplicates_removed=0
    while IFS='|' read -r package_name epoch package_version package_release package_arch repo_name; do
        if [[ "$repo_name" == "@commandline" || "$repo_name" == "Invalid" || -z "$repo_name" || "$repo_name" == "getPackage" ]]; then
            ((invalid_skipped++)); log "D" "Skipped invalid repo: $package_name ($repo_name)" 3; continue; fi
        [[ "$epoch" == "(none)" || -z "$epoch" ]] && epoch="0"
        echo "${package_name}|${epoch}|${package_version}|${package_release}|${package_arch}|${repo_name}" >> "$temp_filtered"
        ((filtered_count++))
    done < "$temp_raw"
    sort -t'|' -k6,6 -k1,1 -k3,3V "$temp_filtered" > "$temp_sorted"
    local previous_line=""
    while IFS= read -r line; do
    if [[ "$line" != "$previous_line" ]]; then echo "$line" >> "$temp_deduped"; previous_line="$line"; else ((duplicates_removed++)); log "D" "Removed duplicate: $line" 3; fi
    done < "$temp_sorted"
    local filtered_packages
    if [[ -n "$NAME_FILTER" ]]; then
        local temp_name_filtered; temp_name_filtered=$(mktemp); local name_filtered_count=0
        while IFS='|' read -r package_name epoch package_version package_release package_arch repo_name; do
            if [[ "$package_name" =~ $NAME_FILTER ]]; then echo "${package_name}|${epoch}|${package_version}|${package_release}|${package_arch}|${repo_name}" >> "$temp_name_filtered"; ((name_filtered_count++)); fi
        done < "$temp_deduped"
        filtered_packages=$(cat "$temp_name_filtered"); rm -f "$temp_name_filtered"; log "I" "📝 Applied name filter '$NAME_FILTER': $name_filtered_count packages match"
    else
        filtered_packages=$(cat "$temp_deduped")
    fi
    rm -f "$temp_raw" "$temp_filtered" "$temp_sorted" "$temp_deduped"
    local final_count
    final_count=$(printf '%s\n' "$filtered_packages" | wc -l)
    local filter_end_time
    filter_end_time=$(date +%s)
    local filter_duration=$((filter_end_time - filter_start_time))
    local packages_saved=$((total_packages - final_count))
    log "I" "✅ Smart filtering completed in ${filter_duration}s:";
    [[ $invalid_skipped -gt 0 ]] && log "I" "   📋 Skipped $invalid_skipped packages with invalid repositories"
    [[ $duplicates_removed -gt 0 ]] && log "I" "   🔄 Removed $duplicates_removed duplicate packages"
    if [[ $packages_saved -gt 0 ]]; then local efficiency_gain; efficiency_gain=$(awk "BEGIN {printf \"%.1f\", ($packages_saved * 100.0) / $total_packages}"); log "I" "   ⚡ Processing efficiency improved by ${efficiency_gain}% ($packages_saved fewer packages to process)"; fi
    log "I" "📦 Processing $final_count optimized packages"
    printf '%s\n' "$filtered_packages"
    return 0
}

function finalize_and_report() {
    local start_time="$1"
    local processed_packages="$2"
    local new_count="$3"
    local update_count="$4"
    local exists_count="$5"
    local elapsed=$(($(date +%s) - start_time))
    local rate_display="N/A"
    if [[ $elapsed -gt 0 ]]; then
        local rate_decimal
        rate_decimal=$(awk "BEGIN {printf \"%.1f\", $processed_packages / $elapsed}")
        if (( $(awk "BEGIN {print ($processed_packages / $elapsed >= 1)}") )); then
            rate_display="${rate_decimal} pkg/sec"
        else
            local sec_per_pkg
            if [[ $processed_packages -gt 0 ]]; then
                sec_per_pkg=$(awk "BEGIN {printf \"%.1f\", $elapsed / $processed_packages}")
            else
                sec_per_pkg="N/A"
            fi
            rate_display="${sec_per_pkg} sec/pkg"
        fi
    fi
    echo
    echo -e "\e[36m═══════════════════════════════════════════════════════════════\e[0m"
    echo -e "\e[32m✅ Processing completed in ${elapsed}s\e[0m"
    echo -e "\e[36m  Processed: $processed_packages packages at $rate_display\e[0m"
    echo -e "\e[33m  Results: \e[33m$new_count new [N]\e[0m, \e[36m$update_count updates [U]\e[0m, \e[32m$exists_count existing [E]\e[0m"
    echo -e "\e[36m═══════════════════════════════════════════════════════════════\e[0m"
    [[ $DRY_RUN -eq 1 ]] && echo -e "\e[35m🔍 DRY RUN mode - no actual downloads performed\e[0m"
    generate_summary_table
    local failed_download_keys="${!failed_downloads[*]}"
    if [[ $DRY_RUN -ne 1 && -n "$failed_download_keys" ]]; then
        report_failed_downloads
        log "E" "Repository build has failed downloads; synchronization must not proceed"
        return 1
    fi
    if [[ $CLEANUP_UNINSTALLED -eq 1 ]]; then
        cleanup_uninstalled_packages obsolete || return 1
    fi
    if [[ $NO_METADATA_UPDATE -eq 1 ]]; then
        log "I" "⏭️  Repository metadata updates skipped (--no-metadata-update specified)"
    else
        # Single consolidated metadata update handles both regular and manual repositories
        update_all_repository_metadata || return 1
    fi
    if [[ ${BENCHMARK_LOOKUP:-0} -eq 1 ]]; then
        benchmark_repo_lookup 3000
    fi
    return 0
}

# Perform full rebuild by removing all packages in local repositories
function full_rebuild_repos() {
    if [[ $FULL_REBUILD -ne 1 ]]; then
        return 0
    fi
    
    log "I" "Full rebuild requested"
    
    # Remove all RPM files from each repository
    for repo_dir in "$LOCAL_REPO_PATH"/*; do
        if [[ -d "$repo_dir" ]]; then
            local repo_name
            repo_name=$(basename "$repo_dir")
            
            # Skip if this repo should not be processed
            if ! should_process_repo "$repo_name"; then
                continue
            fi
            
            log "I" "Cleaning repository: $repo_name"
            
            # Remove all RPM files
            find "$repo_dir" -name "*.rpm" -type f -delete 2>/dev/null || true
            
            # Repodata cleanup
            local repo_base_path
            local repo_package_path
            repo_base_path=$(get_repo_base_path "$repo_name")
            repo_package_path=$(get_repo_path "$repo_name")
            
            cleanup_old_repodata "$repo_name" "$repo_base_path" "$repo_package_path"
            
            # Remove current repodata
            if [[ -d "$repo_base_path/repodata" ]]; then
                safe_rm_rf "$repo_base_path/repodata"
                log "I" "$(align_repo_name "$repo_name"): Removed current repodata for full rebuild" 1
            fi
            
            echo -e "\e[33m$(align_repo_name "$repo_name"): Repository cleaned for full rebuild\e[0m"
        fi
    done
    
    log "I" "Full rebuild preparation completed"
}

function select_target_major_package() {
    local name="$1" epoch="$2" version="$3" release="$4" arch="$5" origin="$6"
    local original="${name}|${epoch}|${version}|${release}|${arch}|${origin}"
    if [[ -z "$REPO_OS_MAJOR" || ! "$release" =~ \.el([0-9]+)([_.+]|$) ||
          "${BASH_REMATCH[1]}" == "$REPO_OS_MAJOR" ]]; then
        printf '%s\n' "$original"
        return 0
    fi

    local exact_repo="${repo_package_lookup["${name}|${epoch}|${version}|${release}|${arch}"]:-}"
    if [[ -n "$exact_repo" &&
          ( ! "$exact_repo" =~ ^ol[0-9]+_ || "$exact_repo" == ol"${REPO_OS_MAJOR}"_* ) ]]; then
        printf '%s\n' "$original"
        return 0
    fi
    local vendor
    if ! vendor=$(rpm -q --qf '%{VENDOR}' "${name}.${arch}"); then
        log "E" "Could not identify vendor for foreign-major package: ${name}.${arch}"
        return 1
    fi
    if [[ "$vendor" != *Oracle* ]]; then
        printf '%s\n' "$original"
        return 0
    fi

    local repo candidate_name candidate_epoch candidate_version candidate_release candidate_arch
    local best="" best_repo="" best_epoch="" best_version="" best_release="" comparison ambiguous=0
    for repo in "${!available_repo_packages[@]}"; do
        [[ "$repo" == ol"${REPO_OS_MAJOR}"_* ]] || continue
        should_process_repo "$repo" || continue
        [[ " ${MANUAL_REPOS[*]} " != *" $repo "* ]] || continue
        while IFS='|' read -r candidate_name candidate_epoch candidate_version candidate_release candidate_arch; do
            [[ "$candidate_name" == "$name" && "$candidate_arch" == "$arch" &&
               "$candidate_release" =~ \.el${REPO_OS_MAJOR}([_.+]|$) ]] || continue
            [[ "$candidate_epoch" == "(none)" || -z "$candidate_epoch" ]] && candidate_epoch=0
            if [[ ! "$candidate_epoch" =~ ^[0-9]+$ ||
                  ! "$candidate_version" =~ ^[[:alnum:]._+~^]+$ ||
                  ! "$candidate_release" =~ ^[[:alnum:]._+~^]+$ ]]; then
                log "E" "Invalid target package metadata for $name in $repo"
                return 1
            fi
            comparison=1
            if [[ -n "$best" ]]; then
                if ! comparison=$(compare_package_evr "$candidate_epoch" "$candidate_version" "$candidate_release" "$best_epoch" "$best_version" "$best_release"); then
                    log "E" "Could not compare target package versions for $name"
                    return 1
                fi
            fi
            if [[ "$comparison" == 1 ]]; then
                best="${name}|${candidate_epoch}|${candidate_version}|${candidate_release}|${arch}|${repo}"
                best_repo="$repo" best_epoch="$candidate_epoch"
                best_version="$candidate_version" best_release="$candidate_release"
                ambiguous=0
            elif [[ "$comparison" == 0 && "$repo" != "$best_repo" ]]; then
                ambiguous=1
            fi
        done <<< "${available_repo_packages[$repo]}"
    done
    if [[ -z "$best" || "$ambiguous" == 1 ]]; then
        log "E" "No unambiguous OL${REPO_OS_MAJOR} candidate for ${name}-${version}-${release}.${arch}; check repository selection and metadata"
        return 1
    fi
    log "I" "Selecting OL${REPO_OS_MAJOR} mirror candidate: ${name}-${version}-${release}.${arch} -> ${best_version}-${best_release} ($best_repo); installed package unchanged"
    printf '%s\n' "$best"
}

function gather_installed_packages() {
    # Populate GLOBAL_ENABLED_REPOS_CACHE (if not already)
    if [[ $GLOBAL_ENABLED_REPOS_CACHE_POPULATED -eq 0 ]]; then
        log "I" "📋 Building enabled repositories cache for performance..."
        local enabled_repos_list
    get_dnf_cmd
    if ! enabled_repos_list=$("${DNF_CMD[@]}" repolist --enabled --quiet 2>/dev/null | awk 'NR>1 && $1 != "repo" {print $1}' | grep -v "^$"); then
            log "W" "Could not enumerate enabled repositories (continuing without cache)"
            enabled_repos_list=""
        fi
        local cached_repo_count=0
        while IFS= read -r repo; do
            [[ -z "$repo" ]] && continue
            GLOBAL_ENABLED_REPOS_CACHE["$repo"]=1
            ((cached_repo_count++))
        done <<< "$enabled_repos_list"
        GLOBAL_ENABLED_REPOS_CACHE_POPULATED=1
    log "I" "✅ Cached $cached_repo_count enabled repositories for fast lookup"
    log "D" "Enabled repos: $(echo "$enabled_repos_list" | tr '\n' ' ')" 2
    fi

    # Run repoquery with timeout & optional NAME_FILTER pre-filter
    get_dnf_cmd
    # repoquery_result is intentionally a plain scalar (multi-line text block), not an array.
    # We later pipe/echo it; indexing is never performed. (Documenting to satisfy SC2178/SC2128.)
    local repoquery_result=""
    log "D" "DNF command will be: ${DNF_CMD[*]}" 3
    log "D" "DNF query timeout: ${DNF_QUERY_TIMEOUT}s" 3
    log "D" "Name filter: '${NAME_FILTER}'" 3

    local dnf_exit_code=0
    if [[ -n "$NAME_FILTER" ]]; then
    log "D" "Running DNF query with name filter..." 3
    # Intentional word splitting for dnf command
    get_dnf_cmd
    repoquery_result=$(timeout "$DNF_QUERY_TIMEOUT" "${DNF_CMD[@]}" repoquery --installed --qf "%{name}|%{epoch}|%{version}|%{release}|%{arch}|%{repoid}" 2>/dev/null | while IFS='|' read -r name rest; do
            if [[ "$name" =~ $NAME_FILTER ]]; then
                echo "$name|$rest"
            fi
        done)
        dnf_exit_code=$?
    log "D" "DNF query with filter completed with exit code: $dnf_exit_code" 3
    else
    log "D" "Running DNF query without name filter..." 3
    # intentional word splitting
    get_dnf_cmd
    repoquery_result=$(timeout "$DNF_QUERY_TIMEOUT" "${DNF_CMD[@]}" repoquery --installed --qf "%{name}|%{epoch}|%{version}|%{release}|%{arch}|%{repoid}" 2>/dev/null)
        dnf_exit_code=$?
    log "D" "DNF query without filter completed with exit code: $dnf_exit_code" 3
    fi

    if [[ $DEBUG_LEVEL -ge 3 ]]; then
        # Count lines (packages) instead of character length for more meaningful debug output
        local repoquery_line_count
        repoquery_line_count=$(printf '%s\n' "$repoquery_result" | wc -l | tr -d ' ')
        log "D" "Package list lines: ${repoquery_line_count}"
        log "D" "First few lines of package list:"
        printf '%s\n' "$repoquery_result" | head -3 >&2
    fi

    if [[ -z "$repoquery_result" ]]; then
        log "W" "No installed packages list produced (exit code: ${dnf_exit_code:-unknown}); continuing with empty set"
        printf ''
        return 0
    fi

    if [[ -n "$REPO_OS_MAJOR" ]]; then
        local selected_packages="" selected_package
        local name epoch version release arch repo
        while IFS='|' read -r name epoch version release arch repo; do
            [[ -n "$name" ]] || continue
            [[ "$epoch" == "(none)" || -z "$epoch" ]] && epoch=0
            if ! selected_package=$(select_target_major_package "$name" "$epoch" "$version" "$release" "$arch" "$repo"); then
                return 1
            fi
            selected_packages+="${selected_package}"$'\n'
        done <<< "$repoquery_result"
        repoquery_result="${selected_packages%$'\n'}"
    fi

    # Filter packages by repository restrictions. Resolve @System first because
    # it is a DNF origin marker, not the repository that owns the package.
    if [[ -n "$REPOS" || -n "$EXCLUDE_REPOS" ]]; then
        [[ -n "$REPOS" ]] && log "I" "Filtering packages to repositories: $REPOS"
        [[ -n "$EXCLUDE_REPOS" ]] && log "I" "Excluding packages from repositories: $EXCLUDE_REPOS"
        local filtered_result=""
        local filter_checked=0
        local filter_start_ts filter_last_heartbeat
        filter_start_ts=$(date +%s)
        filter_last_heartbeat=$filter_start_ts
        while IFS='|' read -r name epoch version release arch repo; do
            [[ -z "$name" ]] && continue
            ((filter_checked++))

            # This loop resolves @System packages via determine_repo_source(), which
            # can fall back to an individual `dnf list installed` per package on a
            # cache miss. Without a heartbeat, a large installed-package set with many
            # unresolved entries can go silent for minutes. There is no meaningful
            # fixed total to show progress against here (the loop must walk every
            # installed package regardless of how many end up matching --repos), so
            # this reports a running count and throughput instead of a fraction.
            local filter_now
            filter_now=$(date +%s)
            if (( filter_now - filter_last_heartbeat >= PROGRESS_UPDATE_INTERVAL )); then
                local filter_elapsed=$((filter_now - filter_start_ts))
                local filter_rate="N/A"
                (( filter_elapsed > 0 )) && filter_rate="$(awk "BEGIN {printf \"%.1f\", $filter_checked / $filter_elapsed}") pkg/sec"
                log "I" "🔄 Resolving package repository sources: $filter_checked checked so far (elapsed ${filter_elapsed}s, $filter_rate)" 1
                filter_last_heartbeat=$filter_now
            fi

            [[ "$epoch" == "(none)" || -z "$epoch" ]] && epoch="0"

            local effective_repo="$repo"
            if [[ "$effective_repo" == "@System" || "$effective_repo" == "System" || "$effective_repo" == "@commandline" || "$effective_repo" == "Invalid" ]]; then
                effective_repo=$(determine_repo_source "$name" "$epoch" "$version" "$release" "$arch") || effective_repo=""
            fi

            # Apply restrictions to the resolved repository and preserve it for
            # classification so the package is not filtered a second time.
            if [[ -n "$effective_repo" ]] && should_process_repo "$effective_repo"; then
                filtered_result+="${name}|${epoch}|${version}|${release}|${arch}|${effective_repo}"$'\n'
            fi
        done <<< "$repoquery_result"

        if (( filter_checked > 0 )); then
            log "I" "✅ Resolved repository sources for $filter_checked package(s) in $(( $(date +%s) - filter_start_ts ))s" 1
        fi
        
        repoquery_result="$filtered_result"
        
        if [[ -z "$repoquery_result" ]]; then
            log "W" "No packages found in specified repositories ($REPOS)"
        fi
    fi

    printf '%s\n' "$repoquery_result"
    return 0
}

# Generate the beautiful summary table
function generate_summary_table() {
    # Skip summary table in sync-only mode
    if [[ $SYNC_ONLY -eq 1 ]]; then
        return 0
    fi
    
    local total_new=0 total_update=0 total_exists=0
    
    # Calculate totals - check if arrays exist first
    if [[ ${#stats_new_count[@]} -gt 0 ]]; then
        for count in "${stats_new_count[@]}"; do
            ((total_new += count))
        done
    fi
    if [[ ${#stats_update_count[@]} -gt 0 ]]; then
        for count in "${stats_update_count[@]}"; do
            ((total_update += count))
        done
    fi
    if [[ ${#stats_exists_count[@]} -gt 0 ]]; then
        for count in "${stats_exists_count[@]}"; do
            ((total_exists += count))
        done
    fi
    
    # Collect all unique repo names and sort them
    local all_repos=()
    
    # Only iterate over arrays that have content
    if [[ ${#stats_new_count[@]} -gt 0 ]]; then
        for repo in "${!stats_new_count[@]}"; do
            # Skip empty or invalid repository names
            if [[ -n "$repo" && "$repo" != "getPackage" ]]; then
                all_repos+=("$repo")
            fi
        done
    fi
    if [[ ${#stats_update_count[@]} -gt 0 ]]; then
        for repo in "${!stats_update_count[@]}"; do
            # Skip empty or invalid repository names and duplicates
            if [[ -n "$repo" && "$repo" != "getPackage" && ! " ${all_repos[*]} " =~ \ ${repo}\  ]]; then
                all_repos+=("$repo")
            fi
        done
    fi
    if [[ ${#stats_exists_count[@]} -gt 0 ]]; then
        for repo in "${!stats_exists_count[@]}"; do
            # Skip empty or invalid repository names and duplicates
            if [[ -n "$repo" && "$repo" != "getPackage" && ! " ${all_repos[*]} " =~ \ ${repo}\  ]]; then
                all_repos+=("$repo")
            fi
        done
    fi
    
    # Sort repositories alphabetically
    mapfile -t all_repos < <(printf '%s\n' "${all_repos[@]}" | sort)
    
    # Print summary table
    echo
    log "I" "Package Processing Summary:"
    echo
    draw_table_border_flex "top"
    draw_table_header_flex
    draw_table_border_flex "middle"
    
    for repo in "${all_repos[@]}"; do
        # Additional safety check - skip empty repo names in summary
        if [[ -z "$repo" || "$repo" == "getPackage" ]]; then
            log "D" "Skipping invalid repository name in summary: '$repo'" 2
            continue
        fi
        
        local new_count="${stats_new_count[$repo]:-0}"
        local update_count="${stats_update_count[$repo]:-0}"
        local exists_count="${stats_exists_count[$repo]:-0}"
        local status="Disabled"
        
        # Check if repository is enabled
        if is_repo_enabled "$repo"; then
            status="Active"
        fi
        
        # Only draw row if there's any activity for this repo
        if [[ $new_count -gt 0 || $update_count -gt 0 || $exists_count -gt 0 ]]; then
            draw_table_row_flex "$repo" "$new_count" "$update_count" "$exists_count" "$status"
        fi
    done
    
    draw_table_border_flex "middle"
    draw_table_row_flex "TOTAL" "$total_new" "$total_update" "$total_exists" "Summary"
    draw_table_border_flex "bottom"
}
## (moved get_dnf_cmd earlier to allow early initialization when script is sourced for tests)

# Index RPMs whose filename does not follow the NEVRA convention, keyed by their
# actual metadata. Only files not ending in a known .<arch>.rpm suffix are opened,
# so the rpm -qp cost stays proportional to the handful of odd-named artifacts.
function index_noncanonical_rpms() {
    local repo_path="$1"

    [[ -n ${NONCANONICAL_RPM_SCANNED["$repo_path"]+x} ]] && return 0
    NONCANONICAL_RPM_SCANNED["$repo_path"]=1
    [[ -d "$repo_path" ]] || return 0

    local rpm_file basename_file meta n e v r a indexed=0
    while IFS= read -r rpm_file; do
        basename_file=$(basename "$rpm_file")
        [[ "$basename_file" =~ \.(x86_64|noarch|i686|i386|aarch64|ppc64le|s390x|src)\.rpm$ ]] && continue
        meta=$(rpm -qp --nosignature --nodigest --queryformat '%{NAME}|%{EPOCH}|%{VERSION}|%{RELEASE}|%{ARCH}' "$rpm_file" 2>/dev/null) || continue
        [[ -n "$meta" ]] || continue
        IFS='|' read -r n e v r a <<< "$meta"
        [[ "$e" == "(none)" || -z "$e" ]] && e=0
        [[ -n "$n" && -n "$v" && -n "$a" && "$e" =~ ^[0-9]+$ ]] || continue
        NONCANONICAL_RPM_VERSION["${repo_path}|${n}|${a}"]="${v}-${r}"
        NONCANONICAL_RPM_EPOCH["${repo_path}|${n}|${a}"]="$e"
        ((indexed++))
        log "D" "Indexed non-NEVRA RPM: $basename_file -> ${n}-${v}-${r}.${a}" 3
    done < <(find "$repo_path" -maxdepth 1 -type f -name "*.rpm" 2>/dev/null)

    (( indexed > 0 )) && log "D" "Indexed $indexed non-NEVRA RPM file(s) in $repo_path" $DEBUG_LVL_DETAIL
    return 0
}

# Simple but accurate package status determination - this is the critical function!
function get_package_status() {
    local package_name="$1"
    local package_version="$2"
    local package_release="$3"
    local package_arch="$4"
    local repo_path="$5"
    local requested_epoch="${6:-0}"
    [[ "$requested_epoch" =~ ^[0-9]+$ ]] || {
        log "E" "Invalid requested epoch for $package_name: $requested_epoch" >&2
        return 1
    }
    
    # Build expected filename patterns
    local exact_filename="${package_name}-${package_version}-${package_release}.${package_arch}.rpm"
    # Pattern that matches ONLY the base package (version starts immediately after name)
    # This deliberately excludes subpackages like name-libs, name-devel etc.
    local base_version_glob="${package_name}-[0-9]*.${package_arch}.rpm"
    
    log "D" "Checking status for $exact_filename in $repo_path" 3
    
    # Ensure repo path exists - if not, it's definitely NEW
    if [[ ! -d "$repo_path" ]]; then
    log "D" "Repository directory doesn't exist: $repo_path -> NEW" 3
        echo "NEW"
        return 0
    fi
    
    local existing_files="" candidate metadata stored_name stored_epoch stored_version stored_release stored_arch
    local has_older_epoch=0
    local -A eligible_rpms=()
    while IFS= read -r candidate; do
        [[ -n "$candidate" ]] || continue
        if ! metadata=$(rpm -qp --nosignature --nodigest --queryformat \
                '%{NAME}|%{EPOCH}|%{VERSION}|%{RELEASE}|%{ARCH}\n' "$candidate"); then
            log "E" "Cannot read RPM metadata: $candidate" >&2
            return 1
        fi
        IFS='|' read -r stored_name stored_epoch stored_version stored_release stored_arch <<< "$metadata"
        [[ "$stored_epoch" == "(none)" || -z "$stored_epoch" ]] && stored_epoch=0
        if [[ "$stored_name" != "$package_name" || "$stored_arch" != "$package_arch" ||
              -z "$stored_version" || -z "$stored_release" ||
              ! "$stored_epoch" =~ ^[0-9]+$ ]]; then
            log "E" "Unexpected RPM metadata: $candidate" >&2
            return 1
        fi
        if (( 10#$stored_epoch > 10#$requested_epoch )); then
            echo "EXISTS"
            return 0
        elif (( 10#$stored_epoch < 10#$requested_epoch )); then
            if [[ "$candidate" == "$repo_path/$exact_filename" ]]; then
                log "E" "RPM filename collision with older epoch: $candidate" >&2
                return 1
            fi
            has_older_epoch=1
            continue
        fi
        eligible_rpms["$candidate"]=1
        existing_files+="${candidate}"$'\n'
    done < <(find "$repo_path" -maxdepth 1 -type f \
        \( -name "$base_version_glob" -o -name "${package_name}-${package_version}-*.${package_arch}.rpm" \) 2>/dev/null)

    # Check for exact match first (EXISTS)
    if [[ -n "${eligible_rpms["$repo_path/$exact_filename"]:-}" ]]; then
    log "D" "Found exact match: $exact_filename -> EXISTS" 3
        echo "EXISTS"
        return 0
    fi

    # For rhel9/el9 release suffix mismatch, check alternate filename
    if [[ "$package_release" =~ ^(.*)\.rhel9$ ]]; then
        local alt_release="${BASH_REMATCH[1]}.el9"
        local alt_filename="${package_name}-${package_version}-${alt_release}.${package_arch}.rpm"
        if [[ -n "${eligible_rpms["$repo_path/$alt_filename"]:-}" ]]; then
            log "D" "Found alt match: $alt_filename -> EXISTS" 3
            echo "EXISTS"
            return 0
        fi
    fi
    
    # Handle Oracle UEK kernel version normalization (e.g., 100.28.2.2.el9uek vs 100.28.2.el9uek)
    if [[ "$package_release" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.([0-9]+)\.(.*)$ ]]; then
        local base_version="${BASH_REMATCH[1]}"
        local suffix="${BASH_REMATCH[3]}"
        local normalized_release="${base_version}.${suffix}"
        local normalized_filename="${package_name}-${package_version}-${normalized_release}.${package_arch}.rpm"
        if [[ -n "${eligible_rpms["$repo_path/$normalized_filename"]:-}" ]]; then
            log "D" "Found normalized match: $normalized_filename (${package_release} -> ${normalized_release}) -> EXISTS" 3
            echo "EXISTS"
            return 0
        fi
    fi
    
    # Check for same base package name/arch but potentially different version (UPDATE needed)
    # Restrict to files whose next token after package name starts with a digit to avoid subpackages
    if [[ -n "$existing_files" ]]; then
        # Double-check for exact match in the found files (handles edge cases)
        while IFS= read -r existing_file; do
            local basename_file
            basename_file=$(basename "$existing_file")
            # Guard: exact match should have been caught earlier; keep defensive check
            if [[ "$basename_file" == "$exact_filename" ]]; then
                log "D" "Found exact match in filtered base list: $basename_file -> EXISTS" 3
                echo "EXISTS"
                return 0
            fi
        done <<< "$existing_files"

        local existing_count
        existing_count=$(echo "$existing_files" | wc -l)

        # Use the first existing base package for version comparison
        local newest_existing_file
        newest_existing_file=$(echo "$existing_files" | head -1)
        local existing_basename
        existing_basename=$(basename "$newest_existing_file")

        # Extract version-release.arch (strip prefix and suffix)
    # Extract fragments carefully; separate quoted expansions clarify intent (addresses SC2295 style concern)
    local vr_arch="${existing_basename#"${package_name}"-}"
    # pattern substitution uses separated quoting
    vr_arch="${vr_arch%."${package_arch}".rpm}"
    local existing_version="${vr_arch%%-*}"
    # pattern substitution uses separated quoting
    local existing_release="${vr_arch#"${existing_version}"-}"

    log "D" "Comparing base package versions: requested=$package_version-$package_release vs existing=$existing_version-$existing_release" 3

        # If same version and compatible release treat as EXISTS
        local req_base_release="${package_release%.*}"
        local exist_base_release="${existing_release%.*}"
        if [[ "$package_version" == "$existing_version" && ( "$req_base_release" == "$exist_base_release" || "$package_release" == "$existing_release" ) ]]; then
            log "D" "Compatible base version found: $existing_basename -> EXISTS" 3
            echo "EXISTS"
            return 0
        fi

        # If existing is newer -> EXISTS (don't downgrade)
        local repo_name_from_path
        repo_name_from_path=$(basename "$(dirname "$repo_path")")
        if version_is_newer "$existing_version-$existing_release" "$package_version-$package_release"; then
            local repo_type="official"
            if [[ " ${MANUAL_REPOS[*]} " == *" $repo_name_from_path "* ]]; then
                repo_type="manual"
            fi
            log "D" "$repo_type repository has newer base version ($existing_version-$existing_release > $package_version-$package_release) -> EXISTS" 3
            echo "EXISTS"
            return 0
        fi

    log "D" "Found $existing_count base package version(s) of $package_name, need UPDATE" 3
    log "D" "Example base file: $(echo "$existing_files" | head -1 | xargs basename)" 3
        echo "UPDATE"
        return 0
    fi
    
    # Fall back to RPM metadata for repos that publish non-NEVRA filenames
    index_noncanonical_rpms "$repo_path"
    local noncanonical_key="${repo_path}|${package_name}|${package_arch}"
    if [[ -n ${NONCANONICAL_RPM_VERSION["$noncanonical_key"]+x} ]]; then
        local stored_vr="${NONCANONICAL_RPM_VERSION["$noncanonical_key"]}"
        local noncanonical_epoch="${NONCANONICAL_RPM_EPOCH["$noncanonical_key"]}"
        local requested_vr="${package_version}-${package_release}"
        if (( 10#$noncanonical_epoch > 10#$requested_epoch )); then
            echo "EXISTS"
            return 0
        elif (( 10#$noncanonical_epoch < 10#$requested_epoch )); then
            echo "UPDATE"
            return 0
        fi
        if [[ "$stored_vr" == "$requested_vr" ]]; then
            log "D" "Non-NEVRA file matches $package_name-$requested_vr -> EXISTS" 3
            echo "EXISTS"
            return 0
        fi
        if version_is_newer "$stored_vr" "$requested_vr"; then
            log "D" "Non-NEVRA file has newer version ($stored_vr > $requested_vr) -> EXISTS" 3
            echo "EXISTS"
            return 0
        fi
        log "D" "Non-NEVRA file is older ($stored_vr < $requested_vr) -> UPDATE" 3
        echo "UPDATE"
        return 0
    fi

    # Debug: Show what files ARE in the repository
    if [[ $DEBUG_LEVEL -ge 3 ]]; then
        local total_rpms
        total_rpms=$(find "$repo_path" -name "*.rpm" -type f 2>/dev/null | wc -l)
        log "D" "Repository $repo_path contains $total_rpms total RPM files"
        if [[ $total_rpms -gt 0 && $total_rpms -lt $DEBUG_FILE_LIST_THRESHOLD ]]; then
            log "D" "Files in repository: $(find "$repo_path" -name "*.rpm" -type f -print0 2>/dev/null | xargs -0 basename | head -"$DEBUG_FILE_LIST_COUNT")"
        fi
    fi
    
    if [[ $has_older_epoch -eq 1 ]]; then
        echo "UPDATE"
        return 0
    fi

    # No existing package found - this is NEW
    log "D" "No existing package found for $package_name -> NEW" 3
    echo "NEW"
    return 0
}

# Get repository path for a repository name
# Get the repository base path (without getPackage subdirectory)
function get_repo_base_path() {
    local repo_name="$1"
    
    # Validate repository name to prevent invalid names
    if [[ -z "$repo_name" || "$repo_name" == "getPackage" ]]; then
        log "E" "Invalid repository name: '$repo_name'"
        return 1
    fi
    
    echo "$LOCAL_REPO_PATH/$repo_name"
    return 0
}

function get_repo_path() {
    local repo_name="$1"
    # Validate repository name to prevent creating stray getPackage directory
    if [[ -z "$repo_name" || "$repo_name" == "getPackage" ]]; then
        log "E" "Invalid repository name: '$repo_name' - this would create getPackage directly under $LOCAL_REPO_PATH"
        return 1
    fi
    echo "$LOCAL_REPO_PATH/$repo_name/getPackage"
    return 0
}

# Check if repository is enabled (to exclude disabled repos from sync)
function is_repo_enabled() {
    local repo_name="$1"
    # Prefer global cache if populated
    if [[ $GLOBAL_ENABLED_REPOS_CACHE_POPULATED -eq 1 ]]; then
        [[ -n "${GLOBAL_ENABLED_REPOS_CACHE[$repo_name]:-}" ]] && return 0 || return 1
    fi
    # Fallback single check (should rarely happen before cache build)
    get_dnf_cmd
    if "${DNF_CMD[@]}" repolist --enabled --quiet | awk 'NR>1 && $1 != "repo" {print $1}' | grep -qx "$repo_name"; then
        return 0
    fi
    return 1
}

# Load configuration from myrepo.cfg if it exists - optimized version
function load_config() {
    # Directory of the invoked script (no symlink resolution)
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

    CONFIG_FILE=""
    if [[ -f "${SCRIPT_DIR}/myrepo.cfg" ]]; then
        CONFIG_FILE="${SCRIPT_DIR}/myrepo.cfg"
    elif [[ -f "./myrepo.cfg" ]]; then
        CONFIG_FILE="./myrepo.cfg"
    fi

    if [[ -n "$CONFIG_FILE" ]]; then
        log "I" "Loading configuration from $CONFIG_FILE"
        # shellcheck disable=SC1090 # Dynamic user-provided config path
    source "$CONFIG_FILE"
    # shellcheck disable=SC1090 # Subsequent variable references originate from dynamic config
    log "I" "Configuration loaded: LOCAL_REPO_PATH=$LOCAL_REPO_PATH"
        if [[ ${#MANUAL_REPOS[@]} -gt 0 ]]; then
            log "I" "MANUAL_REPOS: (${#MANUAL_REPOS[@]}) ${MANUAL_REPOS[*]}"
        fi
    else
        log "I" "No myrepo.cfg found beside script or in current directory"
    fi

    # Resolve remote sync defaults after config is loaded.
    if [[ -z "$REMOTE_SYNC_SOURCE_BASE" ]]; then
        REMOTE_SYNC_SOURCE_BASE="$SHARED_REPO_PATH"
    fi

    if [[ ${#LOCAL_RPM_SOURCES[@]} -eq 0 ]]; then
        LOCAL_RPM_SOURCES=(
            "$HOME/rpmbuild/RPMS"
            "/var/cache/dnf"
            "/var/cache/yum"
            "/tmp"
        )
    log "D" "Using default LOCAL_RPM_SOURCES: ${LOCAL_RPM_SOURCES[*]}" 2
    fi
}

# Locate local RPM files from configured sources
function locate_local_rpm() {
    local package_name="$1"
    local package_version="$2"
    local package_release="$3"
    local package_arch="$4"
    local requested_epoch="${5:-0}"
    
    local target_filename="${package_name}-${package_version}-${package_release}.${package_arch}.rpm"
    
    log "D" "Searching for local RPM: $target_filename" 3
    
    # Search in configured LOCAL_RPM_SOURCES directories
    for search_path in "${LOCAL_RPM_SOURCES[@]}"; do
        if [[ -d "$search_path" ]]; then
            log "D" "   Checking: $search_path" 3
            
            # Search recursively to find RPMs in subdirectories (like x86_64/, noarch/, etc.)
            local rpm_path metadata source_name source_epoch source_version source_release source_arch
            while IFS= read -r rpm_path; do
                if ! metadata=$(rpm -qp --nosignature --nodigest --queryformat \
                        '%{NAME}|%{EPOCH}|%{VERSION}|%{RELEASE}|%{ARCH}\n' "$rpm_path"); then
                    log "W" "Cannot read local RPM metadata: $rpm_path" >&2
                    continue
                fi
                IFS='|' read -r source_name source_epoch source_version source_release source_arch <<< "$metadata"
                [[ "$source_epoch" == "(none)" ]] && source_epoch=0
                if [[ "$source_name" == "$package_name" && "$source_epoch" == "$requested_epoch" &&
                      "$source_version" == "$package_version" && "$source_release" == "$package_release" &&
                      "$source_arch" == "$package_arch" ]]; then
                    log "D" "Found local RPM: $rpm_path" 2
                    echo "$rpm_path"
                    return 0
                fi
                log "W" "Local RPM identity differs from requested package: $rpm_path" >&2
            done < <(find "$search_path" -type f -name "$target_filename" 2>/dev/null)
        else
            log "D" "   Source directory not found: $search_path" 3
        fi
    done
    
    log "D" "No local RPM found for: $target_filename" 3
    return 1
}

# Parse command-line arguments (like original script)
function parse_args() {
    log "D" "parse_args called with $# arguments: $*" 3
    
    # Parse command-line options (overrides config file and defaults)
    while [[ $# -gt 0 ]]; do
        case $1 in
            --batch-size)
                BATCH_SIZE="$2"
                shift 2
                ;;
            --cache-max-age)
                CACHE_MAX_AGE="$2"
                shift 2
                ;;
            --shared-cache-path)
                SHARED_CACHE_PATH="$2"
                shift 2
                ;;
            --cleanup-uninstalled)
                CLEANUP_UNINSTALLED=1
                shift
                ;;
            --no-cleanup-uninstalled)
                CLEANUP_UNINSTALLED=0
                shift
                ;;
            --parallel-compression)
                USE_PARALLEL_COMPRESSION=1
                shift
                ;;
            --no-parallel-compression)
                USE_PARALLEL_COMPRESSION=0
                shift
                ;;
            --debug)
                # If next argument starts with --, assume no value provided (use default level 2)
                if [[ -n "$2" && "$2" != --* ]]; then
                    DEBUG_LEVEL="$2"
                    shift 2
                else
                    DEBUG_LEVEL=2  # Default debug level when --debug is used without value
                    shift
                fi
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --plain|--no-emoji|--plain-output)
                PLAIN_MODE=1
                shift
                ;;
            --exclude-repos)
                EXCLUDE_REPOS="$2"
                shift 2
                ;;
            --full-rebuild)
                FULL_REBUILD=1
                shift
                ;;
            --local-repo-path)
                LOCAL_REPO_PATH="$2"
                shift 2
                ;;
            --log-dir)
                LOG_DIR="$2"
                shift 2
                ;;
            --manual-repos)
                # Convert comma-separated list to array
                IFS=',' read -ra MANUAL_REPOS <<< "$2"
                shift 2
                ;;
            --max-packages)
                MAX_PACKAGES="$2"
                shift 2
                ;;
            --max-changed-packages)
                MAX_CHANGED_PACKAGES="$2"
                shift 2
                ;;
            --name-filter)
                NAME_FILTER="$2"
                shift 2
                ;;
            --parallel)
                PARALLEL="$2"
                shift 2
                ;;
            --repos)
                REPOS="$2"
                shift 2
                ;;
            --os-major)
                if [[ $# -lt 2 || ! "$2" =~ ^(9|10)$ ]]; then
                    log "E" "--os-major requires 9 or 10"
                    return 1
                fi
                REPO_OS_MAJOR="$2"
                shift 2
                ;;
            --refresh-metadata)
                REFRESH_METADATA=1
                shift
                ;;
            --set-permissions)
                SET_PERMISSIONS=1
                shift
                ;;
            --shared-repo-path)
                SHARED_REPO_PATH="$2"
                shift 2
                ;;
            --sync-mode)
                SYNC_MODE="$2"
                shift 2
                ;;
            --remote-sync-host)
                REMOTE_SYNC_HOST="$2"
                shift 2
                ;;
            --remote-sync-user)
                REMOTE_SYNC_USER="$2"
                shift 2
                ;;
            --remote-sync-source-base)
                REMOTE_SYNC_SOURCE_BASE="$2"
                shift 2
                ;;
            --remote-sync-target-base)
                REMOTE_SYNC_TARGET_BASE="$2"
                shift 2
                ;;
            --remote-sync-mapping-file)
                REMOTE_SYNC_MAPPING_FILE="$2"
                shift 2
                ;;
            --remote-sync-target-style)
                REMOTE_SYNC_TARGET_STYLE="$2"
                shift 2
                ;;
            --remote-sync-remote-os)
                REMOTE_SYNC_REMOTE_OS="$2"
                shift 2
                ;;
            --remote-sync-timeout)
                REMOTE_SYNC_TIMEOUT="$2"
                shift 2
                ;;
            --remote-sync-protocol)
                REMOTE_SYNC_PROTOCOL="$2"
                shift 2
                ;;
            --remote-sync-max-retries)
                REMOTE_SYNC_MAX_RETRIES="$2"
                shift 2
                ;;
            -s|--sync-only)
                SYNC_ONLY=1
                shift
                ;;
            --no-sync)
                NO_SYNC=1
                shift
                ;;
            --no-metadata-update)
                NO_METADATA_UPDATE=1
                shift
                ;;
            --dnf-serial)
                DNF_SERIAL=1
                shift
                ;;
            --benchmark-lookup)
                BENCHMARK_LOOKUP=1
                shift
                ;;
            --json-summary)
                JSON_SUMMARY=1
                shift
                ;;
            --write-default-config)
                # shellcheck disable=SC2034
                WRITE_DEFAULT_CONFIG=1
                shift
                ;;
            --self-test)
                SELF_TEST=1
                shift
                ;;
            -v|--verbose)
                DEBUG_LEVEL=2
                shift
                ;;
            -h|--help)
                echo "Usage: $0 [options]"
                echo "Options:"
                echo "  --batch-size INT       Batch size for processing RPMs (default: $BATCH_SIZE)"
                echo "  --cache-max-age SEC    Cache validity in seconds (default: $CACHE_MAX_AGE = 4h)"
                echo "  --shared-cache-path PATH Shared cache directory path (default: $SHARED_CACHE_PATH)"
                echo "  --cleanup-uninstalled  Remove uninstalled packages and verified superseded copies (default: enabled)"
                echo "  --no-cleanup-uninstalled Disable both package cleanup stages"
                echo "  --parallel-compression Enable parallel compression for createrepo (default: enabled)"
                echo "  --no-parallel-compression Disable parallel compression"
                echo "  --debug LEVEL          Debug level 1-3 (default: $DEBUG_LEVEL)"
                echo "  --dry-run              Show what would be done without making changes"
                echo "  --plain / --no-emoji   Disable emojis & colors; use plain tokens (ERR/WARN/INFO/OK/DBG)"
                echo "  --exclude-repos LIST   Comma-separated list of repositories to exclude"
                echo "  --full-rebuild         Remove all packages first, then rebuild"
                echo "  --local-repo-path PATH Local repository path (default: $LOCAL_REPO_PATH)"
                echo "  --log-dir PATH         Log directory (default: $LOG_DIR)"
                echo "  --manual-repos LIST    Comma-separated list of manual repositories"
                echo "  --max-packages INT     Maximum packages to process total (includes existing, new, and updates - 0=unlimited)"
                echo "  --max-changed-packages INT Maximum changed packages to download (new + updates - 0=none, -1=unlimited)"
                echo "  --name-filter REGEX    Process only packages matching regex"
                echo "  --parallel INT         Number of parallel operations (default: $PARALLEL)"
                echo "  --repos LIST           Process only specified repositories"
                echo "  --os-major 9|10        Protect OS-major boundaries; select only matching olN_* repositories"
                echo "  --refresh-metadata     Force refresh of DNF metadata cache"
                echo "  --set-permissions      Auto-fix file permissions"
                echo "  --shared-repo-path PATH Shared repository path (default: $SHARED_REPO_PATH)"
                echo "  --sync-mode MODE       Sync mode: local|remote (default: $SYNC_MODE)"
                echo "  --remote-sync-host HOST Remote host for remote sync mode"
                echo "  --remote-sync-user USER Remote SSH user for remote sync mode"
                echo "  --remote-sync-source-base PATH Source base for remote sync (default: SHARED_REPO_PATH)"
                echo "  --remote-sync-target-base PATH Remote target base path"
                echo "  --remote-sync-mapping-file FILE Optional mapping file (PowerShell format)"
                echo "  --remote-sync-target-style STYLE Remote path style: gitbash|cygwin|unix"
                echo "  --remote-sync-remote-os OS Remote OS type: windows|unix"
                echo "  --remote-sync-timeout SEC  Rsync timeout in seconds (default: 300, 0=no timeout)"
                echo "  --remote-sync-protocol VER Rsync protocol version (default: auto-negotiate)"
                echo "  --remote-sync-max-retries N  Retry count for transient rsync failures (default: 2)"
                echo "  -s, --sync-only        Only sync repositories to shared location"
                echo "  --no-sync              Skip synchronization to shared location"
                echo "  --no-metadata-update   Skip repository metadata updates (createrepo_c)"
                echo "  --dnf-serial           Force serial DNF operations"
                echo "  --benchmark-lookup     Run repository lookup benchmark (diagnostic)"
                echo "  --json-summary         Emit machine-readable JSON summary at end"
                echo "  --write-default-config Write a full commented myrepo.cfg to current directory and exit"
                echo "  --self-test            Environment diagnostic (JSON output) and exit"
                echo "  -v, --verbose          Enable verbose output (debug level 2)"
                echo "  -h, --help             Show this help message"
                echo ""
                echo "Local RPM Sources:"
                echo "  The script can use locally available RPM files before attempting downloads."
                echo "  Configure LOCAL_RPM_SOURCES in myrepo.cfg to include directories like:"
                echo "  - ~/rpmbuild/RPMS (your local builds)"
                echo "  - /var/cache/dnf (DNF cached packages)"
                echo "  - Custom build directories"
                echo "  This helps avoid downloading packages you already have locally (like zstd)."
                echo ""
                echo "Shared Cache:"
                echo "  The script uses a shared cache directory to avoid rebuilding cache when switching"
                echo "  between user and root modes. The default location is $SHARED_CACHE_PATH."
                echo "  - Permissions are automatically set for both root and user access"
                echo "  - Fallback locations are used if shared cache is not accessible"
                echo "  - Configure with SHARED_CACHE_PATH in myrepo.cfg or --shared-cache-path option"
                echo ""
                echo "Automatic Privilege Detection:"
                echo "  The script automatically detects if it's running as root (EUID=0) or as a regular user."
                echo "  - When running as root: Uses 'dnf' directly (no sudo needed)"
                echo "  - When running as user: Uses 'sudo dnf' automatically"
                echo "  - Override via config: Set ELEVATE_COMMANDS=0 in myrepo.cfg to disable auto-sudo"
                echo ""
                echo "Examples:"
                echo "  $0                     # Run as user (auto-detects and uses sudo dnf)"
                echo "  sudo $0                # Run as root (auto-detects and uses dnf directly)"
                echo "  $0 --dry-run --verbose # Preview changes with detailed output"
                exit 0
                ;;
            *)
                log "E" "Unknown option: $1"
                echo "Use -h or --help for usage information"
                exit 1
                ;;
        esac
    done
}

function write_default_config_file() {
    local target="myrepo.cfg"
    if [[ -e $target ]]; then
        log "W" "Config file $target already exists - will not overwrite"
        return 1
    fi
    cat > "$target" <<'CFG'
# myrepo.cfg - Generated template (safe to edit). All lines commented out by default.
# Copy or uncomment only what you need. CLI flags override these values.

# PATHS
# LOCAL_REPO_PATH="/repo"
# SHARED_REPO_PATH="/mnt/hgfs/ForVMware/ol9_repos"
# SHARED_CACHE_PATH="/var/cache/myrepo"

# REPOSITORIES
# MANUAL_REPOS="ol9_edge"
    "ol9_oracle_instantclient"
# EXCLUDE_REPOS=""
# REPO_OS_MAJOR=9

# LOCAL RPM SOURCES (comma-separated directories scanned before downloading)
# LOCAL_RPM_SOURCES="$HOME/rpmbuild/RPMS,/var/cache/dnf"

# LIMITS & BATCHING
# MAX_PACKAGES=0
# MAX_CHANGED_PACKAGES=-1
# FULL_REBUILD=0

# BEHAVIOR TOGGLES
# DRY_RUN=0
# Cleanup uninstalled packages before downloads; prune superseded copies after replacement verification
# CLEANUP_UNINSTALLED=1
# Exact repo|name|epoch|version|release|arch RPMs to retain during cleanup
# CLEANUP_KEEP_PACKAGES=("ol9_example|example|0|1.0|1.el9|x86_64")
# USE_PARALLEL_COMPRESSION=1
# NO_SYNC=0
# NO_METADATA_UPDATE=0
# SET_PERMISSIONS=0
# FORCE_REDOWNLOAD=0

# PERFORMANCE
# PARALLEL=6
# CACHE_MAX_AGE=14400
# PROGRESS_UPDATE_INTERVAL=30
# DNF_SERIAL=0

# PRIVILEGE / SAFETY
# ELEVATE_COMMANDS=1
# SAFE_RM_ROOT_GUARD=1

# OUTPUT / LOGGING
# DEBUG_LEVEL=1      # 0=crit,1=info,2=detail,3=verbose
# PLAIN_MODE=0       # 1=disable emojis/colors
# JSON_SUMMARY=0

# TIMEOUTS (seconds)
# DNF_QUERY_TIMEOUT=60
# DNF_CACHE_TIMEOUT=120
# DNF_DOWNLOAD_TIMEOUT=1800
# SUDO_TEST_TIMEOUT=5

# FILTERS
# NAME_FILTER=""
# REPOS=""

# ADVANCED / TEST HOOKS (Do NOT enable in production)
# MYREPO_TEST_BREAK_VERSION=0
# MYREPO_TEST_BREAK_VERSION_COUNT=5
# MYREPO_TEST_BREAK_DETERMINE=0
# MYREPO_TEST_BREAK_DETERMINE_COUNT=5
# MYREPO_TEST_ENABLE_SELECTIVE=0

# END OF FILE
CFG
    if [[ -s $target ]]; then
        log "I" "✅ Wrote template config: $target"
        return 0
    else
        log "E" "Failed to write $target"
        return 2
    fi
}

function perform_batched_downloads() {
    local new_array_name="$1"
    local update_array_name="$2"
    local start_time="$3"  # optional start time for future use

    # Helper to print array elements by name safely
    _print_array_by_name() { eval 'printf "%s\\n" "${'"$1"'[@]}"'; }

    # NEW packages
    local total_new_packages
    total_new_packages=$(eval "echo \${#${new_array_name}[@]}")
    if [[ $total_new_packages -gt 0 && $DRY_RUN -eq 0 ]]; then
        if [[ $total_new_packages -gt $PACKAGE_LIST_THRESHOLD ]]; then
            log "I" "📥 Batch downloading $total_new_packages new packages..."
            log "I" "🔄 Large download detected - enhanced progress reporting will activate during processing"
            log "I" "📊 Expect periodic progress updates every ${PROGRESS_UPDATE_INTERVAL}s during large batch operations"
        else
            log "I" "📊📥 Batch downloading $total_new_packages new packages..."
        fi
        local batch_start_time batch_end_time batch_duration
        batch_start_time=$(date +%s)
        local new_list
        new_list=$(_print_array_by_name "$new_array_name")
        batch_download_packages <<< "$new_list"
        batch_end_time=$(date +%s)
        batch_duration=$((batch_end_time - batch_start_time))
        if [[ $total_new_packages -gt $PACKAGE_LIST_THRESHOLD ]]; then
            log "I" "✅ New packages download completed in ${batch_duration}s ($total_new_packages packages processed)"
        else
            log "I" "✅ New packages download completed in ${batch_duration}s"
        fi
    fi

    # UPDATE packages
    local total_update_packages
    total_update_packages=$(eval "echo \${#${update_array_name}[@]}")
    if [[ $total_update_packages -gt 0 && $DRY_RUN -eq 0 ]]; then
        if [[ $total_update_packages -gt $PACKAGE_LIST_THRESHOLD ]]; then
            log "I" "🔄 Batch downloading $total_update_packages updated packages..."
            log "I" "🔄 Large update batch detected - enhanced progress reporting active"
        else
            log "I" "🔄 Batch downloading $total_update_packages updated packages..."
        fi
        local batch_start_time batch_end_time batch_duration
        batch_start_time=$(date +%s)
        local update_list
        update_list=$(_print_array_by_name "$update_array_name")
        batch_download_packages <<< "$update_list"
        batch_end_time=$(date +%s)
        batch_duration=$((batch_end_time - batch_start_time))
        if [[ $total_update_packages -gt $PACKAGE_LIST_THRESHOLD ]]; then
            log "I" "✅ Updated packages download completed in ${batch_duration}s ($total_update_packages packages processed)"
        else
            log "I" "✅ Updated packages download completed in ${batch_duration}s"
        fi
    fi
    return 0
}

function precreate_repository_directories() {
    local filtered_packages="$1"
    local created_dirs=0
    local unique_repos
    unique_repos=$(printf '%s\n' "$filtered_packages" | cut -d'|' -f6 | sort -u | grep -v -E '^(@System|System|@commandline|Invalid|getPackage)$')
    while IFS= read -r repo_name; do
        [[ -z "$repo_name" ]] && continue
        local repo_path; repo_path=$(get_repo_path "$repo_name")
        [[ -z "$repo_path" || "$repo_path" == "$LOCAL_REPO_PATH/getPackage" ]] && continue
        if [[ ! -d "$repo_path" ]]; then
            if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                if sudo mkdir -p "$repo_path" 2>/dev/null; then
                    sudo chown "$USER:$USER" "$repo_path" 2>/dev/null || true
                    sudo chmod "$DEFAULT_DIR_PERMISSIONS" "$repo_path" 2>/dev/null || true
                    ((created_dirs++))
                fi
            else
                if mkdir -p "$repo_path" 2>/dev/null; then ((created_dirs++)); fi
            fi
        fi
    done <<< "$unique_repos"
    log "I" "✅ Pre-created $created_dirs repository directories"
    return 0
}

# Simple package processing with efficient batch downloading
function process_packages() {
    local total_packages=0
    local processed_packages=0
    local new_count=0
    local update_count=0
    local exists_count=0
    local changed_packages_found=0  # Combined counter for new + updated packages (updated via nameref in classify_and_queue_packages)
    export changed_packages_found  # Mark as exported so shell tools consider it used
    
    # Arrays to collect packages for batch downloading
    local new_packages=()
    local update_packages=()
    # referencing arrays (may be empty) to mark them used
    : "${new_packages[@]:-}" "${update_packages[@]:-}"
    # Removed unused not_found_packages (was never populated)
    
    print_phase_banner 2 4 "Package Synchronization"
    echo -e "\e[36m═══════════════════════════════════════════════════════════════\e[0m"
    echo -e "\e[32m🚀 MyRepo v$VERSION - Starting package processing...\e[0m"
    echo -e "\e[36m═══════════════════════════════════════════════════════════════\e[0m"
    
    # Show legend for status markers
    echo -e "\e[36m📋 Package Status Legend: \e[33m[N] New\e[0m, \e[36m[U] Update\e[0m, \e[32m[E] Exists\e[0m"
    echo
    # Get installed packages using repoquery (includes repo info)
    echo -e "\e[33m📦 Getting list of installed packages with repository information...\e[0m"
    local package_list
    if ! package_list=$(gather_installed_packages); then
        log "E" "Failed to gather installed packages"
        return 1
    fi
    
    # Count total packages and run filtering
    total_packages=$(printf '%s\n' "$package_list" | wc -l)
    echo -e "\e[32m✅ Found $total_packages installed packages\e[0m"; echo
    local filtered_packages
    filtered_packages=$(filter_and_prepare_packages "$package_list") || return 1
    total_packages=$(printf '%s\n' "$filtered_packages" | wc -l)
    precreate_repository_directories "$filtered_packages"

    # Start processing
    local start_time
    start_time=$(date +%s)
    
    classify_and_queue_packages "$filtered_packages" new_packages update_packages processed_packages new_count update_count exists_count changed_packages_found "$total_packages" || return 1
    # Reference variables to ensure ShellCheck recognizes usage post-function
    log "D" "Debug: processed=$processed_packages new=$new_count update=$update_count exists=$exists_count changed=$changed_packages_found" 3
    
    perform_batched_downloads new_packages update_packages "$start_time"
    finalize_and_report "$start_time" "$processed_packages" "$new_count" "$update_count" "$exists_count"
}

# Report failed downloads at the end of script execution
function report_failed_downloads() {
    # Debug: Show array sizes
    log "D" "Failed downloads array size: ${#failed_downloads[@]}" 2
    log "D" "Failed download reasons array size: ${#failed_download_reasons[@]}" 2
    
    # Skip if no failures recorded
    if [[ ${#failed_downloads[@]} -eq 0 ]]; then
        log "I" "✅ All package downloads were successful - no failures to report"
        return 0
    fi
    
    echo
    echo -e "\e[31m═══════════════════════════════════════════════════════════════\e[0m"
    echo -e "\e[31m⚠️  FAILED DOWNLOADS REPORT\e[0m"
    echo -e "\e[31m═══════════════════════════════════════════════════════════════\e[0m"
    
    local total_failures=0
    
    # Group failures by repository for better organization
    declare -A repo_failures
    for package_key in "${!failed_downloads[@]}"; do
        local repo_name="${failed_downloads[$package_key]}"
        repo_failures["$repo_name"]+="$package_key "
        ((total_failures++))
    done
    
    # Report failures by repository
    for repo_name in $(printf '%s\n' "${!repo_failures[@]}" | sort); do
        echo -e "\e[33m📦 Repository: $repo_name\e[0m"
        
        # Process each failed package in this repository
        local packages="${repo_failures[$repo_name]}"
        for package_key in $packages; do
            local reason="${failed_download_reasons[$package_key]:-Unknown error}"
            echo -e "\e[31m   ❌ $package_key\e[0m"
            echo -e "\e[37m     Reason: $reason\e[0m"
        done
        echo
    done
    
    echo -e "\e[31m📊 Total failed downloads: $total_failures packages\e[0m"
    echo -e "\e[36m💡 Tip: Check if these packages are available in enabled repositories or if network connectivity is working.\e[0m"
    echo -e "\e[31m═══════════════════════════════════════════════════════════════\e[0m"
}

# Emit JSON summary of run statistics (packages per repo, failures, timing)
function emit_json_summary() {
    local end_time=$(date +%s)
    local duration=$((end_time - SCRIPT_START_TIME))
    local repo_entries=()
    for repo in "${!stats_new_count[@]}"; do
        local new_c=${stats_new_count[$repo]:-0}
        local upd_c=${stats_update_count[$repo]:-0}
        local ex_c=${stats_exists_count[$repo]:-0}
        repo_entries+=("{\"name\":\"$repo\",\"new\":$new_c,\"updated\":$upd_c,\"exists\":$ex_c}")
    done
    # Unknown packages
    local unknown_entries=()
    for pkg in "${!unknown_packages[@]}"; do
        local src=${unknown_packages[$pkg]}
        local reason=${unknown_package_reasons[$pkg]:-""}
        unknown_entries+=("{\"pkg\":\"$pkg\",\"source\":\"$src\",\"reason\":\"${reason//"/\\"}\"}")
    done
    # Failures
    local fail_entries=()
    for pkg in "${!failed_downloads[@]}"; do
        local repo=${failed_downloads[$pkg]}
        local reason=${failed_download_reasons[$pkg]:-""}
        fail_entries+=("{\"pkg\":\"$pkg\",\"repo\":\"$repo\",\"reason\":\"${reason//"/\\"}\"}")
    done
    local changed_entries=()
    for repo in "${!CHANGED_REPOS[@]}"; do
        changed_entries+=("\"$repo\"")
    done
    local json
    json=$(printf '{"version":"%s","duration_sec":%s,"repos":[%s],"changed_repos":[%s],"failed":[%s],"unknown":[%s]}\n' \
        "$VERSION" "$duration" "${repo_entries[*]}" "${changed_entries[*]}" "${fail_entries[*]}" "${unknown_entries[*]}")
    echo "$json"
}

# Report unknown packages at the end of script execution
function report_unknown_packages() {
    # Debug: Show array sizes
    log "D" "Unknown packages array size: ${#unknown_packages[@]}" 2
    log "D" "Unknown package reasons array size: ${#unknown_package_reasons[@]}" 2
    
    # Skip if no unknown packages recorded
    if [[ ${#unknown_packages[@]} -eq 0 ]]; then
        log "I" "✅ All packages have known repository sources - no unknown packages to report"
        return 0
    fi
    
    echo
    echo -e "\e[35m═══════════════════════════════════════════════════════════════\e[0m"
    echo -e "\e[35m🔍 UNKNOWN PACKAGES REPORT\e[0m"
    echo -e "\e[35m═══════════════════════════════════════════════════════════════\e[0m"
    
    local total_unknown=0
    
    # Group unknown packages by source repository for better organization
    declare -A repo_unknown
    for package_key in "${!unknown_packages[@]}"; do
        local source_repo="${unknown_packages[$package_key]}"
        repo_unknown["$source_repo"]+="$package_key "
        ((total_unknown++))
    done
    
    # Report unknown packages by source repository
    # Use proper array iteration to handle repository names with spaces
    local sorted_repos=()
    while IFS= read -r -d '' repo_name; do
        sorted_repos+=("$repo_name")
    done < <(printf '%s\0' "${!repo_unknown[@]}" | sort -z)
    
    for source_repo in "${sorted_repos[@]}"; do
        echo -e "\e[33m📦 Source Repository: $source_repo\e[0m"
        
        # Process each unknown package from this source
        local packages="${repo_unknown[$source_repo]}"
        # Use proper array to avoid word splitting on spaces in package keys
        local -a package_array
        read -ra package_array <<< "$packages"
        for package_key in "${package_array[@]}"; do
            [[ -n "$package_key" ]] || continue  # Skip empty entries
            local reason="${unknown_package_reasons[$package_key]:-Package source could not be determined}"
            echo -e "\e[37m   ? $package_key\e[0m"
            echo -e "\e[37m     Reason: $reason\e[0m"
        done
        echo
    done
    
    echo -e "\e[35m📊 Total unknown packages: $total_unknown packages\e[0m"
    echo -e "\e[36m💡 Tip: These packages were installed but their source repository could not be determined.\e[0m"
    echo -e "\e[36m   They may be from disabled repositories, manual installations, or custom builds.\e[0m"
    echo -e "\e[35m═══════════════════════════════════════════════════════════════\e[0m"
}

# Check if package should be processed based on name filter
function should_process_package() {
    local package_name="$1"
    
    # Apply name filter if specified
    if [[ -n "$NAME_FILTER" ]]; then
        if [[ ! "$package_name" =~ $NAME_FILTER ]]; then
            log "D" "Skipping package (name filter): $package_name" 3
            return 1
        fi
    fi
    
    return 0
}

# Check if repository should be processed based on filters
function get_host_os_major() {
    local ID="" VERSION_ID=""
    # shellcheck source=/dev/null
    source /etc/os-release
    [[ "$ID" == ol && "$VERSION_ID" =~ ^(9|10)(\.|$) ]] || return 1
    printf '%s\n' "${VERSION_ID%%.*}"
}

function validate_os_major_path() {
    [[ -n "$REPO_OS_MAJOR" ]] || return 0
    local path="${1//\\//}" require_major="${2:-0}"
    local component found=0
    local -a components=()
    IFS='/' read -ra components <<< "${path,,}"
    for component in "${components[@]}"; do
        if [[ "$component" == .. ]]; then
            log "E" "Parent traversal is not allowed with --os-major: $1"
            return 1
        fi
        if [[ "$component" =~ ^ol([0-9]+)([_-].*)?$ ]]; then
            if [[ "${BASH_REMATCH[1]}" != "$REPO_OS_MAJOR" ]]; then
                log "E" "Path crosses the OL${REPO_OS_MAJOR} boundary: $1"
                return 1
            fi
            found=1
        fi
    done
    if [[ "$require_major" -eq 1 && "$found" -eq 0 ]]; then
        log "E" "Publication path must identify OL${REPO_OS_MAJOR}: $1"
        return 1
    fi
}

function validate_os_major_sync_paths() {
    [[ -n "$REPO_OS_MAJOR" && $NO_SYNC -ne 1 ]] || return 0
    if [[ "$SYNC_MODE" == remote ]]; then
        validate_os_major_path "$REMOTE_SYNC_SOURCE_BASE" || return 1
        validate_os_major_path "$REMOTE_SYNC_TARGET_BASE" || return 1
        if [[ -n "$REMOTE_SYNC_MAPPING_FILE" ]]; then
            if [[ ! -f "$REMOTE_SYNC_MAPPING_FILE" ]]; then
                log "E" "Remote sync mapping file not found: $REMOTE_SYNC_MAPPING_FILE"
                return 1
            fi
            local source_fragment dest_fragment
            while read -r source_fragment dest_fragment; do
                [[ -n "$source_fragment" && -n "$dest_fragment" ]] || continue
                should_process_repo "$source_fragment" || continue
                validate_os_major_path "${REMOTE_SYNC_TARGET_BASE}/${dest_fragment}" 1 || return 1
            done < <(grep -E '^\s*".+"\s*=\s*".+"' "$REMOTE_SYNC_MAPPING_FILE" | sed -E 's/^\s*"//; s/"\s*=\s*"/ /; s/"\s*$//')
        else
            validate_os_major_path "${REMOTE_SYNC_TARGET_BASE}/ol${REPO_OS_MAJOR}_boundary" 1 || return 1
        fi
    elif [[ "$SYNC_MODE" == local ]]; then
        validate_os_major_path "${SHARED_REPO_PATH}/ol${REPO_OS_MAJOR}_boundary" 1 || return 1
    fi
    return 0
}

function configure_os_major_boundary() {
    [[ -n "$REPO_OS_MAJOR" ]] || return 0
    if [[ ! "$REPO_OS_MAJOR" =~ ^(9|10)$ ]]; then
        log "E" "REPO_OS_MAJOR must be 9 or 10"
        return 1
    fi
    if [[ $SYNC_ONLY -ne 1 ]]; then
        local host_major
        if ! host_major=$(get_host_os_major) || [[ "$host_major" != "$REPO_OS_MAJOR" ]]; then
            log "E" "OS boundary must match the installed Oracle Linux major; --sync-only may publish preserved repositories"
            return 1
        fi
    fi
    validate_os_major_path "$LOCAL_REPO_PATH" || return 1
    validate_os_major_path "$SHARED_CACHE_PATH" || return 1
    validate_os_major_sync_paths || return 1
    if [[ "${SHARED_CACHE_PATH%/}" != */"ol${REPO_OS_MAJOR}" ]]; then
        SHARED_CACHE_PATH="${SHARED_CACHE_PATH%/}/ol${REPO_OS_MAJOR}"
    fi
    return 0
}

function should_process_repo() {
    local repo_name="$1"

    if [[ -n "$REPO_OS_MAJOR" ]]; then
        [[ "$repo_name" =~ ^[[:alnum:]_][[:alnum:]_.:-]*$ ]] || return 1
        # Unversioned third-party IDs keep the installed-package workflow.
        if [[ "${repo_name,,}" =~ ^ol[0-9]+([_-]|$) && ! "$repo_name" =~ ^ol${REPO_OS_MAJOR}_[[:alnum:]_.-]+$ ]]; then
            return 1
        fi
    fi
    
    # Check if repo is in exclude list
    if [[ -n "$EXCLUDE_REPOS" ]]; then
        IFS=',' read -ra exclude_array <<< "$EXCLUDE_REPOS"
        for excluded in "${exclude_array[@]}"; do
            if [[ "$repo_name" == "$excluded" ]]; then
                log "D" "Excluding repository: $repo_name" 2
                return 1
            fi
        done
    fi
    
    # Check if specific repos are requested
    if [[ -n "$REPOS" ]]; then
        IFS=',' read -ra repos_array <<< "$REPOS"
        for requested in "${repos_array[@]}"; do
            if [[ "$repo_name" == "$requested" ]]; then
                return 0
            fi
        done
        # If specific repos requested but this isn't one of them, skip
    log "D" "Skipping repository (not in --repos list): $repo_name" 2
        return 1
    fi
    
    # Default: process all repos (except excluded ones)
    return 0
}

# Show runtime status and configuration
function show_runtime_status() {
    log "I" "Starting MyRepo version $VERSION"

    # Handle refresh metadata option
    if [[ $REFRESH_METADATA -eq 1 ]]; then
        log "I" "Refreshing DNF metadata cache (targeted) ..."
        get_dnf_cmd

        # Build list of repos to refresh
        local refresh_list=()
        local -A excluded_set=()
        # Build exclusion set from EXCLUDE_REPOS (CSV)
        if [[ -n "$EXCLUDE_REPOS" ]]; then
            local _ex
            IFS=',' read -ra _ex <<< "$EXCLUDE_REPOS"
            for _e in "${_ex[@]}"; do excluded_set["$_e"]=1; done
        fi

        if [[ -n "$REPOS" ]]; then
            # Use explicitly requested repos
            local _req
            IFS=',' read -ra _req <<< "$REPOS"
            for r in "${_req[@]}"; do
                # Skip excluded
                if [[ -n ${excluded_set["$r"]+x} ]]; then continue; fi
                should_process_repo "$r" || continue
                refresh_list+=("$r")
            done
        else
            # Default: all enabled repos (filtered by EXCLUDE_REPOS)
            local enabled
            enabled=$("${DNF_CMD[@]}" repolist --enabled --quiet | awk 'NR>1 && $1 != "repo" {print $1}' | grep -v "^$" || true)
            while IFS= read -r r; do
                [[ -z "$r" ]] && continue
                if [[ -n ${excluded_set["$r"]+x} ]]; then continue; fi
                should_process_repo "$r" || continue
                refresh_list+=("$r")
            done <<< "$enabled"
        fi

        # Join to CSV for --enablerepo; if empty, skip to avoid cleaning everything
        if (( ${#refresh_list[@]} > 0 )); then
            local IFS=','
            local refresh_csv="${refresh_list[*]}"
            log "D" "Refreshing DNF metadata for repos: $refresh_csv" 2
            "${DNF_CMD[@]}" clean metadata --disablerepo='*' --enablerepo="$refresh_csv" >/dev/null 2>&1 || true
            "${DNF_CMD[@]}" makecache --refresh --disablerepo='*' --enablerepo="$refresh_csv" >/dev/null 2>&1 || true
            log "I" "DNF metadata cache refreshed for ${#refresh_list[@]} repo(s)"
        else
            log "W" "No repositories selected for metadata refresh; skipping targeted DNF clean"
        fi
    fi

    # Show elevation status
    if [[ $EUID -eq 0 ]]; then
        log "I" "Privilege escalation: Running as root (auto-detected)"
    elif [[ $ELEVATE_COMMANDS -eq 1 ]]; then
        log "I" "Privilege escalation: Using sudo for DNF operations (auto-detected)"
    else
        log "I" "Privilege escalation: Disabled - running DNF directly as user"
    fi

    # Show active options
    if [[ $FULL_REBUILD -eq 1 ]]; then
        log "I" "Full rebuild mode enabled - all packages will be removed first"
    fi
    if [[ $SET_PERMISSIONS -eq 1 ]]; then
        log "I" "Permission auto-fix enabled"
    fi
    if [[ $DNF_SERIAL -eq 1 ]]; then
        log "I" "DNF serial mode enabled"
    fi
    if [[ $CLEANUP_UNINSTALLED -eq 1 ]]; then
        log "I" "Two-stage package cleanup enabled (uninstalled + verified superseded versions)"
    else
        log "I" "Package cleanup disabled (both stages)"
    fi
    if [[ $USE_PARALLEL_COMPRESSION -eq 1 ]]; then
        log "I" "Parallel compression for metadata updates enabled"
    else
        log "I" "Parallel compression for metadata updates disabled"
    fi
    if [[ $NO_SYNC -eq 1 ]]; then
        log "I" "Repository synchronization to shared location disabled"
    else
        log "I" "Repository sync mode: $SYNC_MODE"
        if [[ "$SYNC_MODE" == "remote" ]]; then
            log "I" "Remote sync target: ${REMOTE_SYNC_USER:-<unset>}@${REMOTE_SYNC_HOST:-<unset>}"
            log "I" "Remote sync source base: ${REMOTE_SYNC_SOURCE_BASE:-<unset>}"
            log "I" "Remote sync target base: ${REMOTE_SYNC_TARGET_BASE:-<unset>}"
            log "I" "Remote sync mapping file: ${REMOTE_SYNC_MAPPING_FILE:-<none>}"
            log "I" "Remote sync target style/os: ${REMOTE_SYNC_TARGET_STYLE}/${REMOTE_SYNC_REMOTE_OS}"
        fi
    fi
    if [[ $NO_METADATA_UPDATE -eq 1 ]]; then
        log "I" "Repository metadata updates disabled"
    fi

    # Show active filters if any
    if [[ -n "$REPO_OS_MAJOR" ]]; then
        log "I" "OS-major boundary: OL${REPO_OS_MAJOR}; matching ol${REPO_OS_MAJOR}_* and unversioned third-party repositories are eligible"
    fi
    if [[ -n "$REPOS" ]]; then
        log "I" "Processing specific repositories: $REPOS"
    fi
    if [[ -n "$EXCLUDE_REPOS" ]]; then
        log "I" "Excluding repositories: $EXCLUDE_REPOS"
    fi
    if [[ -n "$NAME_FILTER" ]]; then
        log "I" "Package name filter: $NAME_FILTER"
    fi
}

# Convert Windows path to rsync target style.
function remote_sync_convert_path() {
    local win_path="$1"
    local style="$2"
    local normalized="${win_path//\\//}"

    if [[ "$style" == "unix" ]]; then
        echo "$normalized"
        return 0
    fi

    local drive_letter
    drive_letter=$(printf "%s" "${normalized:0:1}" | tr '[:upper:]' '[:lower:]')
    local path_without_drive="${normalized:2}"
    path_without_drive="${path_without_drive#/}"

    if [[ "$style" == "cygwin" ]]; then
        echo "/cygdrive/${drive_letter}/${path_without_drive}"
    else
        echo "/${drive_letter}/${path_without_drive}"
    fi
}

function remote_sync_ensure_remote_dir() {
    local target_win_path="$1"
    local target_unix_path="$2"
    local ssh_target="${REMOTE_SYNC_USER}@${REMOTE_SYNC_HOST}"
    local -a ssh_opts=()
    read -r -a ssh_opts <<< "$REMOTE_SYNC_SSH_OPTS"

    if [[ "$REMOTE_SYNC_REMOTE_OS" == "unix" ]]; then
        # shellcheck disable=SC2029
        ssh "${ssh_opts[@]}" "$ssh_target" "mkdir -p '$target_unix_path'" < /dev/null >/dev/null 2>&1 || return 1
        return 0
    fi

    # Windows host: create destination via PowerShell on remote side.
    local ps_cmd
    ps_cmd="powershell.exe -NoProfile -Command \"if (!(Test-Path '$target_win_path')) { New-Item -ItemType Directory -Force -Path '$target_win_path' | Out-Null; Write-Host 'CREATED' } else { Write-Host 'EXISTS' }\""
    local result
    # shellcheck disable=SC2029
    result=$(ssh "${ssh_opts[@]}" "$ssh_target" \
        "$ps_cmd" \
        < /dev/null 2>/dev/null)
    [[ "$result" == *"CREATED"* || "$result" == *"EXISTS"* ]]
}

# Built-in remote repository synchronization using rsync + optional mapping file.
function sync_to_remote_target() {
    if [[ -z "$REMOTE_SYNC_HOST" || -z "$REMOTE_SYNC_USER" ]]; then
        log "E" "Remote sync mode requires REMOTE_SYNC_HOST and REMOTE_SYNC_USER"
        return 1
    fi
    if [[ -z "$REMOTE_SYNC_SOURCE_BASE" || ! -d "$REMOTE_SYNC_SOURCE_BASE" ]]; then
        log "E" "Remote sync source base does not exist: $REMOTE_SYNC_SOURCE_BASE"
        return 1
    fi
    if [[ -z "$REMOTE_SYNC_TARGET_BASE" ]]; then
        log "E" "Remote sync mode requires REMOTE_SYNC_TARGET_BASE"
        return 1
    fi
    if [[ "$REMOTE_SYNC_TARGET_STYLE" != "gitbash" && "$REMOTE_SYNC_TARGET_STYLE" != "cygwin" && "$REMOTE_SYNC_TARGET_STYLE" != "unix" ]]; then
        log "E" "Invalid REMOTE_SYNC_TARGET_STYLE: $REMOTE_SYNC_TARGET_STYLE (allowed: gitbash, cygwin, unix)"
        return 1
    fi
    if [[ "$REMOTE_SYNC_REMOTE_OS" != "windows" && "$REMOTE_SYNC_REMOTE_OS" != "unix" ]]; then
        log "E" "Invalid REMOTE_SYNC_REMOTE_OS: $REMOTE_SYNC_REMOTE_OS (allowed: windows, unix)"
        return 1
    fi

    local -a selected_repos=()
    if [[ -n "$REPOS" ]]; then
        IFS=',' read -ra selected_repos <<< "$REPOS"
    fi

    local synced_count=0
    local warned_count=0

    validate_os_major_sync_paths || return 1

    if [[ -n "$REMOTE_SYNC_MAPPING_FILE" ]]; then
        if [[ ! -f "$REMOTE_SYNC_MAPPING_FILE" ]]; then
            log "E" "Remote sync mapping file not found: $REMOTE_SYNC_MAPPING_FILE"
            return 1
        fi

        log "I" "Remote sync using mapping file: $REMOTE_SYNC_MAPPING_FILE"
        local source_fragment="" dest_fragment=""
        while read -r source_fragment dest_fragment; do
            [[ -z "$source_fragment" || -z "$dest_fragment" ]] && continue
            should_process_repo "$source_fragment" || continue

            if [[ ${#selected_repos[@]} -gt 0 ]]; then
                local match=0 _r
                for _r in "${selected_repos[@]}"; do [[ "$source_fragment" == "$_r" ]] && match=1 && break; done
                [[ $match -eq 0 ]] && continue
            fi

            local source_dir="${REMOTE_SYNC_SOURCE_BASE}/${source_fragment}/"
            if [[ ! -d "$source_dir" ]]; then
                log "W" "Remote sync source missing, skipping: $source_dir"
                continue
            fi

            local dest_win_path="${REMOTE_SYNC_TARGET_BASE}/${dest_fragment//\\//}"
            local dest_rsync_path
            dest_rsync_path=$(remote_sync_convert_path "$dest_win_path" "$REMOTE_SYNC_TARGET_STYLE")

            if [[ $DRY_RUN -ne 1 ]] && ! remote_sync_ensure_remote_dir "$dest_win_path" "$dest_rsync_path"; then
                log "E" "Could not ensure remote destination exists: $dest_win_path"
                return 1
            fi

            # Give feedback before the (potentially long) transfer starts; otherwise low debug
            # levels stay silent until the whole rsync finishes, which looks like a hang.
            log "I" "Remote syncing: $source_fragment → ${REMOTE_SYNC_HOST} (in progress...)"

            # Build rsync command - removed --blocking-io (causes issues with Windows/Git Bash targets)
            local -a rsync_cmd=(rsync --archive --compress --delete --partial --human-readable --stats)
            # Add timeout if configured (0 = no timeout)
            [[ ${REMOTE_SYNC_TIMEOUT:-0} -gt 0 ]] && rsync_cmd+=(--timeout="$REMOTE_SYNC_TIMEOUT")
            # Add protocol version if explicitly configured
            [[ -n "${REMOTE_SYNC_PROTOCOL:-}" ]] && rsync_cmd+=(--protocol="$REMOTE_SYNC_PROTOCOL")
            [[ $DEBUG_LEVEL -ge 2 ]] && rsync_cmd+=(--verbose --info=progress2)
            [[ $DRY_RUN -eq 1 ]] && rsync_cmd+=(--dry-run)
            rsync_cmd+=(-e "ssh ${REMOTE_SYNC_SSH_OPTS}")
            rsync_cmd+=("$source_dir" "${REMOTE_SYNC_USER}@${REMOTE_SYNC_HOST}:${dest_rsync_path}")

            # Retry logic for transient rsync failures (exit codes 12, 23, 24, 25)
            local rsync_exit=0 rsync_output="" retry_attempt=0
            local max_retries=${REMOTE_SYNC_MAX_RETRIES:-2}
            # Transient failure exit codes: 12=protocol error, 23=partial, 24=vanished source, 25=delete limit
            local -a transient_codes=(12 23 24 25)
            while (( retry_attempt <= max_retries )); do
                rsync_exit=0
                rsync_output=""
                if [[ $DEBUG_LEVEL -ge 2 ]]; then
                    "${rsync_cmd[@]}" < /dev/null || rsync_exit=$?
                else
                    rsync_output=$("${rsync_cmd[@]}" < /dev/null 2>&1) || rsync_exit=$?
                fi
                # Check if exit code is transient
                local is_transient=0
                for code in "${transient_codes[@]}"; do
                    [[ $rsync_exit -eq $code ]] && is_transient=1 && break
                done
                if [[ $is_transient -eq 1 && $retry_attempt -lt $max_retries ]]; then
                    ((retry_attempt++))
                    log "W" "Remote sync transient failure for $source_fragment (exit $rsync_exit), retry $retry_attempt/$max_retries..."
                    sleep $(( retry_attempt * 2 ))  # Exponential backoff: 2s, 4s, 6s...
                    continue
                fi
                break
            done
            if [[ $rsync_exit -ne 0 ]]; then
                [[ -n "$rsync_output" ]] && printf '%s\n' "$rsync_output" >&2
                log "E" "Remote sync failed for $source_fragment (exit $rsync_exit)"
                return "$rsync_exit"
            fi
            if [[ $DEBUG_LEVEL -lt 2 ]]; then
                local files_xfr total_size sync_msg
                files_xfr=$(printf '%s' "$rsync_output" | awk '/Number of regular files transferred:/{gsub(/,/,"",$NF); print $NF}')
                total_size=$(printf '%s' "$rsync_output" | awk '/Total transferred file size:/{print $5}')
                [[ -z "$files_xfr" ]] && files_xfr="0"
                if [[ "$files_xfr" == "0" ]]; then
                    sync_msg="up to date"
                else
                    sync_msg="${files_xfr} file(s), ${total_size:-0}"
                fi
                log "I" "Remote synced: $source_fragment \u2192 ${REMOTE_SYNC_HOST} (${sync_msg})"
            fi
            ((synced_count++))
        done < <(grep -E '^\s*".+"\s*=\s*".+"' "$REMOTE_SYNC_MAPPING_FILE" | sed -E 's/^\s*"//; s/"\s*=\s*"/ /; s/"\s*$//')
    else
        log "I" "Remote sync without mapping file (repo-name to repo-name mirroring)"
        local repo_dir="" repo_name=""
        for repo_dir in "$REMOTE_SYNC_SOURCE_BASE"/*; do
            [[ -d "$repo_dir" ]] || continue
            repo_name=$(basename "$repo_dir")

            should_process_repo "$repo_name" || continue

            if [[ ${#selected_repos[@]} -gt 0 ]]; then
                local match=0 _r
                for _r in "${selected_repos[@]}"; do [[ "$repo_name" == "$_r" ]] && match=1 && break; done
                [[ $match -eq 0 ]] && continue
            fi

            local source_dir="${repo_dir}/"
            local dest_win_path="${REMOTE_SYNC_TARGET_BASE}/${repo_name}"
            local dest_rsync_path
            dest_rsync_path=$(remote_sync_convert_path "$dest_win_path" "$REMOTE_SYNC_TARGET_STYLE")

            if [[ $DRY_RUN -ne 1 ]] && ! remote_sync_ensure_remote_dir "$dest_win_path" "$dest_rsync_path"; then
                log "E" "Could not ensure remote destination exists: $dest_win_path"
                return 1
            fi

            # Give feedback before the (potentially long) transfer starts; otherwise low debug
            # levels stay silent until the whole rsync finishes, which looks like a hang.
            log "I" "Remote syncing: $repo_name → ${REMOTE_SYNC_HOST} (in progress...)"

            # Build rsync command - removed --blocking-io (causes issues with Windows/Git Bash targets)
            local -a rsync_cmd=(rsync --archive --compress --delete --partial --human-readable --stats)
            # Add timeout if configured (0 = no timeout)
            [[ ${REMOTE_SYNC_TIMEOUT:-0} -gt 0 ]] && rsync_cmd+=(--timeout="$REMOTE_SYNC_TIMEOUT")
            # Add protocol version if explicitly configured
            [[ -n "${REMOTE_SYNC_PROTOCOL:-}" ]] && rsync_cmd+=(--protocol="$REMOTE_SYNC_PROTOCOL")
            [[ $DEBUG_LEVEL -ge 2 ]] && rsync_cmd+=(--verbose --info=progress2)
            [[ $DRY_RUN -eq 1 ]] && rsync_cmd+=(--dry-run)
            rsync_cmd+=(-e "ssh ${REMOTE_SYNC_SSH_OPTS}")
            rsync_cmd+=("$source_dir" "${REMOTE_SYNC_USER}@${REMOTE_SYNC_HOST}:${dest_rsync_path}")

            # Retry logic for transient rsync failures (exit codes 12, 23, 24, 25)
            local rsync_exit=0 rsync_output="" retry_attempt=0
            local max_retries=${REMOTE_SYNC_MAX_RETRIES:-2}
            # Transient failure exit codes: 12=protocol error, 23=partial, 24=vanished source, 25=delete limit
            local -a transient_codes=(12 23 24 25)
            while (( retry_attempt <= max_retries )); do
                rsync_exit=0
                rsync_output=""
                if [[ $DEBUG_LEVEL -ge 2 ]]; then
                    "${rsync_cmd[@]}" < /dev/null || rsync_exit=$?
                else
                    rsync_output=$("${rsync_cmd[@]}" < /dev/null 2>&1) || rsync_exit=$?
                fi
                # Check if exit code is transient
                local is_transient=0
                for code in "${transient_codes[@]}"; do
                    [[ $rsync_exit -eq $code ]] && is_transient=1 && break
                done
                if [[ $is_transient -eq 1 && $retry_attempt -lt $max_retries ]]; then
                    ((retry_attempt++))
                    log "W" "Remote sync transient failure for $repo_name (exit $rsync_exit), retry $retry_attempt/$max_retries..."
                    sleep $(( retry_attempt * 2 ))  # Exponential backoff: 2s, 4s, 6s...
                    continue
                fi
                break
            done
            if [[ $rsync_exit -ne 0 ]]; then
                [[ -n "$rsync_output" ]] && printf '%s\n' "$rsync_output" >&2
                log "E" "Remote sync failed for $repo_name (exit $rsync_exit)"
                return "$rsync_exit"
            fi
            if [[ $DEBUG_LEVEL -lt 2 ]]; then
                local files_xfr total_size sync_msg
                files_xfr=$(printf '%s' "$rsync_output" | awk '/Number of regular files transferred:/{gsub(/,/,"",$NF); print $NF}')
                total_size=$(printf '%s' "$rsync_output" | awk '/Total transferred file size:/{print $5}')
                [[ -z "$files_xfr" ]] && files_xfr="0"
                if [[ "$files_xfr" == "0" ]]; then
                    sync_msg="up to date"
                else
                    sync_msg="${files_xfr} file(s), ${total_size:-0}"
                fi
                log "I" "Remote synced: $repo_name \u2192 ${REMOTE_SYNC_HOST} (${sync_msg})"
            fi
            ((synced_count++))
        done
    fi

    log "I" "Remote repository sync completed: $synced_count target(s), $warned_count warning(s)"
    return 0
}

# Sync repositories according to SYNC_MODE.
function sync_to_shared_repos() {
    # Skip sync if --no-sync option is specified
    if [[ $NO_SYNC -eq 1 ]]; then
        print_phase_banner 4 4 "Shared/Remote Sync" "--no-sync specified"
        return 0
    fi

    print_phase_banner 4 4 "Shared/Remote Sync"

    validate_os_major_sync_paths || return 1

    if [[ "$SYNC_MODE" == "remote" ]]; then
        sync_to_remote_target
        return $?
    fi

    if [[ "$SYNC_MODE" != "local" ]]; then
        log "E" "Invalid SYNC_MODE: '$SYNC_MODE' (expected: local or remote)"
        return 1
    fi

    # Local mode dry-run preview
    if [[ $DRY_RUN -eq 1 ]]; then
        if [[ -n "$REPOS" ]]; then
            log "I" "Sync limited to repositories: $REPOS"
        fi
        log "I" "🔍 DRY RUN: Would sync repositories to shared location: $SHARED_REPO_PATH"
        return 0
    fi
    
    if [[ ! -d "$SHARED_REPO_PATH" ]]; then
        log "W" "Shared repository path does not exist: $SHARED_REPO_PATH"
        return 1
    fi
    
    log "I" "Syncing repositories to shared location: $SHARED_REPO_PATH"
    log "I" "Note: Disabled repositories will be excluded from sync"
    
    # Build selection when --repos was provided (limit sync scope)
    local -a selected_repos=()
    if [[ -n "$REPOS" ]]; then
        IFS=',' read -ra selected_repos <<< "$REPOS"
        log "I" "Sync limited to repositories: $REPOS"
    fi

    # Sync each repository (but only enabled ones and, if provided, only selected via --repos)
    for repo_dir in "$LOCAL_REPO_PATH"/*; do
        [[ -d "$repo_dir" ]] || continue
        local repo_name
        repo_name=$(basename "$repo_dir")

        # Skip invalid getPackage directory directly under LOCAL_REPO_PATH
        if [[ "$repo_name" == "getPackage" ]]; then
            log "W" "Found invalid getPackage directory at $LOCAL_REPO_PATH/getPackage"
            log "W" "   getPackage should only exist as subdirectories under repository directories"
            log "W" "   Skipping sync for this invalid directory"
            continue
        fi

        should_process_repo "$repo_name" || continue

        # If --repos was provided, skip repos not in the list
        if [[ ${#selected_repos[@]} -gt 0 ]]; then
            local match=0
            for _r in "${selected_repos[@]}"; do [[ "$repo_name" == "$_r" ]] && match=1 && break; done
            if [[ $match -eq 0 ]]; then
                log "D" "Skipping sync (not in --repos): $repo_name" 2
                continue
            fi
        fi

        # Check if this repository is enabled
        if ! is_repo_enabled "$repo_name"; then
            log "D" "Skipping sync for disabled repository: $repo_name" 2
            log "I" "$(align_repo_name "$repo_name"): Skipped (disabled repository)"
            continue
        fi

        local shared_repo_dir="$SHARED_REPO_PATH/$repo_name"
        log "D" "Syncing $repo_name..." 2
        mkdir -p "$shared_repo_dir" 2>/dev/null
        if command -v rsync >/dev/null 2>&1; then
            if (( DEBUG_LEVEL >= 2 )); then
                rsync -av --delete "$repo_dir/" "$shared_repo_dir/"
            else
                rsync -a --delete "$repo_dir/" "$shared_repo_dir/" >/dev/null 2>&1
            fi
        else
            cp -r "$repo_dir/"* "$shared_repo_dir/" 2>/dev/null
        fi
        log "I" "$(align_repo_name "$repo_name"): Synced to shared repository"
    done
    
    log "I" "Repository sync completed (disabled repositories excluded)"
}

# Update metadata for all repositories that had package changes
function update_all_repository_metadata() {
    # Global early-outs
    if [[ $SYNC_ONLY -eq 1 ]]; then
        print_phase_banner 3 4 "Repository Metadata Update" "sync-only mode"
        return 0
    fi
    if [[ $NO_METADATA_UPDATE -eq 1 ]]; then
        print_phase_banner 3 4 "Repository Metadata Update" "--no-metadata-update specified"
        return 0
    fi

    # Build target repo list
    local target_repos=()
    if [[ -n "$REPOS" ]]; then
        # --repos scopes which repos are candidates; whether each one actually
        # gets rebuilt still depends on CHANGED_REPOS (see per-repo gate below),
        # unless --refresh-metadata forces it regardless of change status.
        IFS=',' read -ra target_repos <<< "$REPOS"
        log "I" "🔄 Metadata update scoped to --repos: $REPOS (unchanged repos skipped unless --refresh-metadata is set)"
    elif [[ ${#CHANGED_REPOS[@]} -gt 0 ]]; then
        for repo in "${!CHANGED_REPOS[@]}"; do target_repos+=("$repo"); done
        log "I" "🔄 Updating repository metadata for ${#target_repos[@]} changed repositories only"
    else
        log "I" "🔄 Scanning all repositories for metadata update"
        for repo_dir in "$LOCAL_REPO_PATH"/*; do [[ -d "$repo_dir" ]] || continue; target_repos+=("$(basename "$repo_dir")"); done
    fi

    local updated_repos=0 failed_repos=0 skipped_manual_fresh=0 skipped_no_change=0
    print_phase_banner 3 4 "Repository Metadata Update"

    for repo_name in "${target_repos[@]}"; do
        if ! should_process_repo "$repo_name"; then continue; fi

        local is_manual_repo=false manual_repo
        for manual_repo in "${MANUAL_REPOS[@]}"; do
            if [[ "$repo_name" == "$manual_repo" ]]; then is_manual_repo=true; break; fi
        done

        # When --repos is used purely as a scope filter (not an explicit force via
        # --refresh-metadata), skip repos that had no package changes this run.
        # Without this, every --repos run unconditionally reran createrepo_c and
        # reported "Updated" for repos where nothing actually changed. Manual
        # repos are exempt: their RPMs can be replaced without a newer mtime, so
        # they are always refreshed regardless of change tracking.
        if [[ $is_manual_repo != true && -n "$REPOS" && -z "${CHANGED_REPOS[$repo_name]:-}" && $REFRESH_METADATA -ne 1 ]]; then
            log "D" "$(align_repo_name "$repo_name"): No package changes detected, skipping metadata regen (use --refresh-metadata to force)" 1
            METADATA_REPO_STATUS["$repo_name"]="Unchanged"
            METADATA_REPO_ARTIFACTS["$repo_name"]=0
            ((skipped_no_change++))
            continue
        fi

        if [[ $is_manual_repo == true ]]; then
            local repo_dir="$LOCAL_REPO_PATH/$repo_name"
            if [[ ! -d "$repo_dir" ]]; then
                log "D" "$(align_repo_name "$repo_name"): Manual repo dir missing" 2
                continue
            fi
            # Always refresh manual repo metadata to avoid stale repodata when RPMs are replaced without newer mtimes
            log "I" "🔄 $(align_repo_name "$repo_name"): Refreshing manual repository metadata"
            cleanup_old_repodata "$repo_name" "$repo_dir" ""
            local artifacts_before=$MODULE_ARTIFACT_DOWNLOAD_TOTAL
            if update_repository_metadata "$repo_name" "$repo_dir"; then
                ((updated_repos++))
                METADATA_REPO_STATUS["$repo_name"]="Updated"
            else
                ((failed_repos++))
                METADATA_REPO_STATUS["$repo_name"]="Failed"
            fi
            METADATA_REPO_ARTIFACTS["$repo_name"]=$((MODULE_ARTIFACT_DOWNLOAD_TOTAL - artifacts_before))
            continue
        fi

        # Regular repository pathing
        local repo_path
        repo_path=$(get_repo_path "$repo_name")
        if [[ -d "$repo_path" ]]; then
            local repo_base_path
            repo_base_path=$(get_repo_base_path "$repo_name")
            cleanup_old_repodata "$repo_name" "$repo_base_path" "$repo_path"
            local artifacts_before=$MODULE_ARTIFACT_DOWNLOAD_TOTAL
            if update_repository_metadata "$repo_name" "$repo_path"; then
                ((updated_repos++))
                METADATA_REPO_STATUS["$repo_name"]="Updated"
            else
                ((failed_repos++))
                METADATA_REPO_STATUS["$repo_name"]="Failed"
            fi
            METADATA_REPO_ARTIFACTS["$repo_name"]=$((MODULE_ARTIFACT_DOWNLOAD_TOTAL - artifacts_before))
        fi
    done

    if [[ $DRY_RUN -eq 1 ]]; then
        log "I" "🔍 DRY RUN: Would update metadata (regular + manual combined)" 1
    else
        if [[ ${#METADATA_REPO_STATUS[@]} -gt 0 ]]; then
            echo
            log "I" "Repository Metadata Update Summary:"
            echo
            draw_metadata_table_border "top"
            draw_metadata_table_header
            draw_metadata_table_border "middle"
            local repo
            for repo in $(printf '%s\n' "${!METADATA_REPO_STATUS[@]}" | sort); do
                local repo_status_display="Disabled"
                is_repo_enabled "$repo" && repo_status_display="Active"
                draw_metadata_table_row "$repo" "${METADATA_REPO_STATUS[$repo]}" "${METADATA_REPO_ARTIFACTS[$repo]:-0}" "$repo_status_display"
            done
            draw_metadata_table_border "middle"
            draw_metadata_table_row "TOTAL" "$updated_repos updated" "$MODULE_ARTIFACT_DOWNLOAD_TOTAL" "Summary"
            draw_metadata_table_border "bottom"
        fi
        log "I" "✅ Metadata update: $updated_repos updated, $failed_repos failed, $skipped_manual_fresh manual fresh, $skipped_no_change unchanged (skipped)" 1
        if [[ $failed_repos -gt 0 ]]; then
            log "W" "Some repositories failed metadata update" 1
            return 1
        fi
    fi
    return 0
}

# Preserve any existing modular metadata files while repodata is regenerated.
# This is intentionally conservative: we do not synthesize module metadata from
# RPMs, but we keep the upstream metadata that already exists so a filtered subset
# repo does not silently lose its module stream view during repodata refresh.
function find_repository_module_metadata_files() {
    local repo_base_path="$1"
    find "$repo_base_path" -type f \( -name "*modules.yaml" -o -name "*modules.yml" -o -name "*modules.yaml.gz" -o -name "*modules.yml.gz" -o -name "*modules.yaml.zst" -o -name "*modules.yml.zst" \) 2>/dev/null
}

function read_module_metadata_file() {
    local module_file="$1"

    case "$module_file" in
        *.gz) gzip -cd -- "$module_file" 2>/dev/null ;;
        *.zst) zstd -cd -- "$module_file" 2>/dev/null ;;
        *) cat -- "$module_file" ;;
    esac
}

function preserve_module_metadata() {
    local repo_base_path="$1"
    local backup_dir=""
    local module_path=""
    local -a module_files=()

    while IFS= read -r module_path; do
        [[ -n "$module_path" ]] || continue
        module_files+=("$module_path")
    done < <(find_repository_module_metadata_files "$repo_base_path")

    if [[ ${#module_files[@]} -eq 0 ]]; then
        printf '%s\n' ""
        return 0
    fi

    backup_dir="$(mktemp -d "${TMPDIR:-/tmp}/myrepo-modules.XXXXXX")"
    for module_path in "${module_files[@]}"; do
        local rel_path="${module_path#"$repo_base_path"/}"
        mkdir -p "$(dirname "$backup_dir/$rel_path")"
        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
            sudo cp -a "$module_path" "$backup_dir/$rel_path" || {
                log "E" "Could not preserve module metadata: $module_path"
                rm -rf "$backup_dir"
                return 1
            }
        else
            cp -a "$module_path" "$backup_dir/$rel_path" || {
                log "E" "Could not preserve module metadata: $module_path"
                rm -rf "$backup_dir"
                return 1
            }
        fi
    done

    printf '%s\n' "$backup_dir"
    return 0
}

function restore_preserved_module_metadata() {
    local repo_base_path="$1"
    local backup_dir="$2"

    [[ -n "$backup_dir" && -d "$backup_dir" ]] || return 0

    while IFS= read -r source_file; do
        [[ -n "$source_file" ]] || continue
        local rel_path="${source_file#"$backup_dir"/}"
        local target_path="$repo_base_path/$rel_path"
        mkdir -p "$(dirname "$target_path")"

        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
            sudo cp -a "$source_file" "$target_path"
            sudo chmod 0644 "$target_path"
        else
            cp -a "$source_file" "$target_path"
            chmod 0644 "$target_path"
        fi
    done < <(find "$backup_dir" -type f \( -name "*modules.yaml" -o -name "*modules.yml" -o -name "*modules.yaml.gz" -o -name "*modules.yml.gz" -o -name "*modules.yaml.zst" -o -name "*modules.yml.zst" \) 2>/dev/null)

    rm -rf "$backup_dir"
}

# The preserve/restore pair above only ever carries forward whatever module
# metadata was already sitting in repodata from a previous run. It never learns
# about module builds that appear later upstream, so a package NEVRA can end up
# downloaded (via dnf download) with no matching modulemd document forever.
# DNF's own repo cache is refreshed straight from the configured upstream
# baseurl as a side effect of build_repo_cache()'s repoquery pass, so locating
# it there (main upstream-sync phase) instead of re-touching /var/cache/dnf
# later keeps this discovery in the same place the rest of the run already
# talks to upstream. Returns the newest module metadata file found, if any.
function find_dnf_cache_module_metadata_file() {
    local repo_name="$1"

    local cache_repodata_dir
    cache_repodata_dir=$(find "$DNF_CACHE_DIR" -maxdepth 1 -type d -name "${repo_name}-*" 2>/dev/null | sort | tail -1)
    [[ -n "$cache_repodata_dir" && -d "$cache_repodata_dir/repodata" ]] || return 0

    find_repository_module_metadata_files "$cache_repodata_dir/repodata" | sort | tail -1
}

# Consumes the module metadata source recorded for $repo_name in
# REPO_MODULE_METADATA_SOURCE (populated by build_repo_cache) and replaces
# whatever is in backup_dir with it, so the filter/inject pipeline picks up
# the freshest upstream modulemd instead of the last preserved copy.
function refresh_module_metadata_from_dnf_cache() {
    local repo_name="$1"
    local backup_dir="$2"

    [[ -n "$backup_dir" && -d "$backup_dir" ]] || return 0

    local module_file="${REPO_MODULE_METADATA_SOURCE[$repo_name]:-}"
    [[ -n "$module_file" && -f "$module_file" ]] || return 0

    find "$backup_dir" -type f \( -name "*modules.yaml" -o -name "*modules.yml" -o -name "*modules.yaml.gz" -o -name "*modules.yml.gz" -o -name "*modules.yaml.zst" -o -name "*modules.yml.zst" \) -delete 2>/dev/null

    if cp -a "$module_file" "$backup_dir/$(basename "$module_file")" 2>/dev/null; then
        chmod 0644 "$backup_dir/$(basename "$module_file")"
        log "D" "$(align_repo_name "$repo_name"): Refreshed module metadata from DNF cache: $(basename "$module_file")" 2
    else
        log "W" "$(align_repo_name "$repo_name"): Could not copy cached upstream module metadata: $module_file"
    fi
}


# Keep only the requested module streams from a preserved module metadata file.
# This is intentionally opt-in: on a filtered subset repo, callers can set
# MODULE_STREAMS="1.24,1.26" to retain only those streams. Unset or empty means
# leave module metadata untouched.
function collect_module_package_names_from_rpms() {
    local packages_path="$1"
    local rpm_file=""
    local name_text=""

    if [[ ! -d "$packages_path" ]]; then
        return 0
    fi

    while IFS= read -r rpm_file; do
        [[ -n "$rpm_file" ]] || continue

        local rpm_name
        rpm_name="$(basename "$rpm_file")"
        rpm_name="${rpm_name%.rpm}"

        # Strip version-release and architecture suffixes from the filename while
        # preserving hyphenated package names (for example nginx-1.26.2-1.el9.x86_64
        # becomes nginx). This keeps the inference aligned with the module name.
        name_text="${rpm_name%%-[0-9]*}"
        if [[ -z "$name_text" || "$name_text" == "$rpm_name" ]]; then
            name_text="$rpm_name"
        fi

        if [[ -n "${NAME_FILTER:-}" && ! "$name_text" =~ $NAME_FILTER ]]; then
            continue
        fi
        [[ -n "$name_text" ]] && printf '%s\n' "$name_text"
    done < <(find "$packages_path" -type f -name "*.rpm" 2>/dev/null | sort)
}

function infer_module_streams_for_repo() {
    local repo_base_path="$1"
    local packages_path="$2"
    local selected_file=""
    local module_file=""
    local module_name=""
    local module_stream=""
    local current_stream=""
    local inferred=""
    declare -A selected_names=()
    declare -A stream_names=()

    selected_file="$(mktemp "${TMPDIR:-/tmp}/myrepo-module-names.XXXXXX")"
    collect_module_package_names_from_rpms "$packages_path" > "$selected_file"

    while IFS= read -r pkg_name; do
        [[ -n "$pkg_name" ]] || continue
        selected_names["$pkg_name"]=1
    done < "$selected_file"
    rm -f "$selected_file"

    if [[ ${#selected_names[@]} -eq 0 ]]; then
        printf '%s\n' ""
        return 0
    fi

    while IFS= read -r module_file; do
        [[ -n "$module_file" ]] || continue
        module_name=""
        module_stream=""
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*---[[:space:]]*$ ]]; then
                if [[ -n "$module_name" && -n "$module_stream" && -n "${selected_names[$module_name]:-}" ]]; then
                    stream_names["$module_stream"]=1
                fi
                module_name=""
                module_stream=""
                continue
            fi
            if [[ "$line" =~ ^[[:space:]]{2}name:[[:space:]]*(.+)$ ]]; then
                module_name="${BASH_REMATCH[1]}"
                module_name="${module_name//\"/}"
                module_name="${module_name//\'/}"
                module_name="${module_name%%[[:space:]]*}"
            fi
            if [[ "$line" =~ ^[[:space:]]{2}stream:[[:space:]]*(.+)$ ]]; then
                module_stream="${BASH_REMATCH[1]}"
                module_stream="${module_stream//\"/}"
                module_stream="${module_stream//\'/}"
                module_stream="${module_stream%%[[:space:]]*}"
            fi
        done < <(read_module_metadata_file "$module_file")

        if [[ -n "$module_name" && -n "$module_stream" && -n "${selected_names[$module_name]:-}" ]]; then
            stream_names["$module_stream"]=1
        fi
    done < <(find_repository_module_metadata_files "$repo_base_path")

    if [[ ${#stream_names[@]} -gt 1 ]]; then
        local highest_stream
        highest_stream=$(printf '%s\n' "${!stream_names[@]}" | sort -V | tail -n 1)
        printf '%s\n' "$highest_stream"
        return 0
    fi

    for current_stream in "${!stream_names[@]}"; do
        if [[ -n "$inferred" ]]; then
            inferred+=","
        fi
        inferred+="$current_stream"
    done

    printf '%s\n' "$inferred"
    return 0
}

function filter_module_metadata_for_streams() {
    local repo_base_path="$1"
    local allowed_streams="${2:-${MODULE_STREAMS:-}}"

    [[ -n "$allowed_streams" ]] || return 0

    local -a module_files=()
    while IFS= read -r module_file; do
        [[ -n "$module_file" ]] || continue
        module_files+=("$module_file")
    done < <(find_repository_module_metadata_files "$repo_base_path")

    if [[ ${#module_files[@]} -eq 0 ]]; then
        return 0
    fi

    local stream_csv="$allowed_streams"
    local awk_allowed
    awk_allowed=$(printf '%s\n' "$stream_csv" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | awk 'NF { printf "%s%s", sep, $0; sep="|" } END { if (NR==0) printf "" }')

    for module_file in "${module_files[@]}"; do
        local tmp_file
        tmp_file="$(mktemp "${TMPDIR:-/tmp}/myrepo-module-filter.XXXXXX")"

        awk -v allowed="$awk_allowed" '
            BEGIN {
                split(allowed, arr, "|");
                for (i in arr) {
                    if (arr[i] != "") keep[arr[i]] = 1;
                }
                doc_keep = 0;
                in_doc = 0;
                doc_count = 0;
                emitted_docs = 0;
            }
            function flush_doc() {
                if (doc_keep) {
                    if (emitted_docs > 0) print "---";
                    for (i = 1; i <= doc_count; i++) print doc[i];
                    emitted_docs++;
                }
                delete doc;
                doc_count = 0;
                doc_keep = 0;
                in_doc = 0;
            }
            /^---[[:space:]]*$/ {
                if (in_doc) flush_doc();
                next;
            }
            {
                if (!in_doc) {
                    in_doc = 1;
                    doc_count = 0;
                    doc_keep = 0;
                }
                doc[++doc_count] = $0;
                if ($0 ~ /^[[:space:]]*stream:[[:space:]]*/) {
                    stream_value = $0;
                    sub(/^[[:space:]]*stream:[[:space:]]*/, "", stream_value);
                    gsub(/[[:space:]]+$/, "", stream_value);
                    gsub(/"/, "", stream_value);
                    if (keep[stream_value]) doc_keep = 1;
                }
            }
            END {
                if (in_doc) flush_doc();
            }
        ' <(read_module_metadata_file "$module_file") > "$tmp_file"

        if [[ -s "$tmp_file" ]]; then
            if [[ "$module_file" == *.gz || "$module_file" == *.zst ]]; then
                local compression_command
                if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                    local compressed_tmp
                    compressed_tmp="$(mktemp "${TMPDIR:-/tmp}/myrepo-module-compressed.XXXXXX.gz")"
                    if [[ "$module_file" == *.zst ]]; then
                        compression_command="zstd -q -c"
                    else
                        compression_command="gzip -c"
                    fi
                    $compression_command "$tmp_file" > "$compressed_tmp"
                    sudo cp -a "$compressed_tmp" "$module_file"
                    sudo chmod 0644 "$module_file"
                    rm -f "$compressed_tmp"
                else
                    if [[ "$module_file" == *.zst ]]; then
                        zstd -q -f -c "$tmp_file" > "$module_file"
                    else
                        gzip -c "$tmp_file" > "$module_file"
                    fi
                    chmod 0644 "$module_file"
                fi
            elif [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                sudo cp -a "$tmp_file" "$module_file"
                sudo chmod 0644 "$module_file"
            else
                cp -a "$tmp_file" "$module_file"
                chmod 0644 "$module_file"
            fi
        else
            rm -f "$tmp_file"
        fi
    done
}

# Download RPMs referenced in module metadata artifacts that are missing from
# the local packages directory. This ensures the upstream module NEVRAs remain
# valid for DNF module resolution on air-gapped systems.
#
# For each modulemd document, the artifacts.rpms list specifies exact NEVRAs.
# If those RPMs are not present locally, we download them from the matching
# upstream DNF repo (derived from the repo directory name).

function module_artifact_negative_cache_path() {
    local repo_name="$1"
    printf '%s/%s.%s\n' "$SHARED_CACHE_PATH" "$repo_name" "$MODULE_ARTIFACT_NEGATIVE_CACHE_SUFFIX"
}

function load_module_artifact_negative_cache() {
    local repo_name="$1"
    local cache_ref_name="$2"
    local cache_file
    cache_file=$(module_artifact_negative_cache_path "$repo_name")

    [[ -f "$cache_file" ]] || return 0

    local now nevra last_checked age
    now=$(date +%s)
    while IFS='|' read -r nevra last_checked; do
        [[ -n "$nevra" && "$last_checked" =~ ^[0-9]+$ ]] || continue
        age=$((now - last_checked))
        if (( age < MODULE_ARTIFACT_NEGATIVE_CACHE_TTL )); then
            printf -v "${cache_ref_name}[$nevra]" '%s' "$last_checked"
        fi
    done < "$cache_file"
}

function write_module_artifact_negative_cache() {
    local repo_name="$1"
    local -n cache_ref="$2"
    local cache_file temp_file cache_dir
    cache_file=$(module_artifact_negative_cache_path "$repo_name")
    cache_dir=$(dirname "$cache_file")

    mkdir -p "$cache_dir" 2>/dev/null || {
        [[ $ELEVATE_COMMANDS -eq 1 ]] && sudo mkdir -p "$cache_dir" 2>/dev/null || return 0
    }

    temp_file=$(mktemp "${TMPDIR:-/tmp}/myrepo-module-negative.XXXXXX")
    local nevra
    for nevra in "${!cache_ref[@]}"; do
        printf '%s|%s\n' "$nevra" "${cache_ref[$nevra]}"
    done | sort > "$temp_file"

    if mv "$temp_file" "$cache_file" 2>/dev/null; then
        chmod "$CACHE_FILE_PERMISSIONS" "$cache_file" 2>/dev/null || true
    elif [[ $ELEVATE_COMMANDS -eq 1 ]]; then
        sudo cp "$temp_file" "$cache_file" 2>/dev/null || true
        sudo chmod "$CACHE_FILE_PERMISSIONS" "$cache_file" 2>/dev/null || true
        rm -f "$temp_file"
    else
        rm -f "$temp_file"
    fi
}

function module_artifact_download_is_permanently_missing() {
    local dnf_output="$1"
    [[ "$dnf_output" == *"No package "*" available"* ]]
}

function download_single_module_artifact() {
    local repo_name="$1"
    local dnf_repo="$2"
    local packages_path="$3"
    local nevra="$4"
    local -n negative_cache_ref="$5"

    local dnf_output
    if dnf_output=$("${DNF_CMD[@]}" download --destdir "$packages_path" \
        --disablerepo='*' --enablerepo="$dnf_repo" \
        "$nevra" 2>&1); then
        unset 'negative_cache_ref[$nevra]'
        return 0
    fi

    if module_artifact_download_is_permanently_missing "$dnf_output"; then
        # shellcheck disable=SC2034 # assignment mutates the caller's nameref array
        negative_cache_ref["$nevra"]=$(date +%s)
        log "W" "$(align_repo_name "$repo_name"): Module artifact unavailable upstream (cached for ${MODULE_ARTIFACT_NEGATIVE_CACHE_TTL}s): $nevra" 1
    else
        log "W" "$(align_repo_name "$repo_name"): Failed to download module artifact: $nevra" 1
        log "D" "$(align_repo_name "$repo_name"): dnf output: $dnf_output" 2
    fi
    return 1
}

# Extracts the set of NEVRAs (name-epoch:version-release.arch) referenced by
# artifacts: sections across all current module metadata files for a repo.
# Shared by download_module_artifact_rpms() (what to fetch) and
# cleanup_uninstalled_packages() (what to protect from removal), so both
# subsystems agree on which non-installed RPMs must stay on disk instead of
# fighting each other (cleanup deleting what module-artifact download just
# fetched, forcing it to be re-downloaded every run).
function get_module_artifact_nevras() {
    local repo_base_path="$1"
    local -a module_files=()
    local module_file

    while IFS= read -r module_file; do
        [[ -n "$module_file" ]] || continue
        module_files+=("$module_file")
    done < <(find_repository_module_metadata_files "$repo_base_path")

    [[ ${#module_files[@]} -gt 0 ]] || return 0

    for module_file in "${module_files[@]}"; do
        read_module_metadata_file "$module_file" 2>/dev/null \
            | awk '/^[[:space:]]*artifacts:/ { in_art=1; next }
                     in_art && /^[[:space:]]*rpms:/ { next }
                     in_art && /^[[:space:]]+-/ {
                         val = $0
                         gsub(/^[[:space:]]+-[[:space:]]*/, "", val)
                         gsub(/[[:space:]]+$/, "", val)
                         if (val != "") print val
                     }
                     in_art && /^[[:space:]]*[a-zA-Z]/ { in_art=0 }'
    done | sort -u
}

function download_module_artifact_rpms() {
    local repo_name="$1"
    local repo_base_path="$2"
    local packages_path="$3"

    [[ -d "$repo_base_path" ]] || return 0
    [[ -d "$packages_path" ]] || return 0

    # Extract all artifact NEVRAs from module metadata
    local artifacts_file
    artifacts_file="$(mktemp "${TMPDIR:-/tmp}/myrepo-module-artifacts.XXXXXX")"
    get_module_artifact_nevras "$repo_base_path" > "$artifacts_file"

    if [[ ! -s "$artifacts_file" ]]; then
        rm -f "$artifacts_file"
        return 0
    fi

    # Build lookup of present NEVRAs from RPMs already in packages_path
    local present_file
    present_file="$(mktemp "${TMPDIR:-/tmp}/myrepo-present-nevras.XXXXXX")"
    local rpm_file
    while IFS= read -r rpm_file; do
        [[ -n "$rpm_file" ]] || continue
        rpm -qp --qf '%{NAME}-%{EPOCH}:%{VERSION}-%{RELEASE}.%{ARCH}\n' "$rpm_file" 2>/dev/null || true
    done < <(find "$packages_path" -type f -name "*.rpm" 2>/dev/null) | sort -u > "$present_file"

    # Compute missing NEVRAs (in artifacts but not present locally)
    local missing_file
    missing_file="$(mktemp "${TMPDIR:-/tmp}/myrepo-missing-artifacts.XXXXXX")"
    comm -23 "$artifacts_file" "$present_file" > "$missing_file"

    rm -f "$artifacts_file" "$present_file"

    if [[ ! -s "$missing_file" ]]; then
        rm -f "$missing_file"
        log "D" "$(align_repo_name "$repo_name"): All module artifact RPMs already present" 2
        return 0
    fi

    local missing_count
    missing_count=$(wc -l < "$missing_file")
    log "I" "$(align_repo_name "$repo_name"): Fetching $missing_count module artifact RPM(s) for module metadata consistency (separate from the package sync summary above)" 1

    # Determine the DNF repo to download from (same name as the repo directory)
    local dnf_repo="$repo_name"
    declare -A module_artifact_negative_cache=()
    load_module_artifact_negative_cache "$repo_name" module_artifact_negative_cache

    # Download in batches
    local -a batch=()
    local downloaded=0
    local failed=0
    local skipped_negative=0
    while IFS= read -r nevra; do
        [[ -n "$nevra" ]] || continue
        if [[ -n "${module_artifact_negative_cache[$nevra]:-}" ]]; then
            ((skipped_negative++))
            log "D" "$(align_repo_name "$repo_name"): Skipping known-unavailable module artifact: $nevra" 2
            continue
        fi
        batch+=("$nevra")

        if [[ ${#batch[@]} -ge $BATCH_SIZE ]]; then
            if "${DNF_CMD[@]}" download --destdir "$packages_path" \
                --disablerepo='*' --enablerepo="$dnf_repo" \
                "${batch[@]}" >/dev/null 2>&1; then
                downloaded=$((downloaded + ${#batch[@]}))
            else
                # Fall back to individual downloads for partial failures
                local nevra_item
                for nevra_item in "${batch[@]}"; do
                    if download_single_module_artifact "$repo_name" "$dnf_repo" "$packages_path" "$nevra_item" module_artifact_negative_cache; then
                        ((downloaded++))
                    else
                        ((failed++))
                    fi
                done
            fi
            batch=()
        fi
    done < "$missing_file"

    # Download remaining batch
    if [[ ${#batch[@]} -gt 0 ]]; then
        if "${DNF_CMD[@]}" download --destdir "$packages_path" \
            --disablerepo='*' --enablerepo="$dnf_repo" \
            "${batch[@]}" >/dev/null 2>&1; then
            downloaded=$((downloaded + ${#batch[@]}))
        else
            local nevra_item
            for nevra_item in "${batch[@]}"; do
                if download_single_module_artifact "$repo_name" "$dnf_repo" "$packages_path" "$nevra_item" module_artifact_negative_cache; then
                    ((downloaded++))
                else
                    ((failed++))
                fi
            done
        fi
    fi

    rm -f "$missing_file"
    write_module_artifact_negative_cache "$repo_name" module_artifact_negative_cache

    MODULE_ARTIFACT_DOWNLOAD_TOTAL=$((MODULE_ARTIFACT_DOWNLOAD_TOTAL + downloaded))
    if [[ $skipped_negative -gt 0 ]]; then
        log "I" "$(align_repo_name "$repo_name"): Skipped $skipped_negative known-unavailable module artifact RPM(s) from negative cache" 1
    fi
    log "D" "$(align_repo_name "$repo_name"): Module artifact download complete: $downloaded downloaded, $failed failed, $skipped_negative skipped" 2
    return 0
}

# Add filtered module metadata to repomd.xml. createrepo_c does not consume
# standalone modulemd files, so preserving them on disk is not enough for DNF.
function inject_module_metadata_into_repodata() {
    local repo_base_path="$1"
    local metadata_root="${2:-$repo_base_path}"
    local repodata_path="$repo_base_path/repodata"
    local module_file=""
    local injected=0
    local -a module_files=()
    local has_external_module_file=0

    [[ -d "$repodata_path" ]] || return 0
    command -v modifyrepo_c >/dev/null 2>&1 || {
        log "W" "Module metadata found but modifyrepo_c is unavailable; modules record was not added"
        return 1
    }

    while IFS= read -r module_file; do
        [[ -n "$module_file" ]] || continue
        module_files+=("$module_file")
    done < <(find_repository_module_metadata_files "$metadata_root")

    for module_file in "${module_files[@]}"; do
        if [[ "$module_file" != "$repodata_path"/* ]]; then
            has_external_module_file=1
            break
        fi
    done

    for module_file in "${module_files[@]}"; do
        [[ -n "$module_file" ]] || continue
        if [[ $has_external_module_file -eq 1 && "$module_file" == "$repodata_path"/* ]]; then
            continue
        fi
        local metadata_input
        metadata_input="$(mktemp "${TMPDIR:-/tmp}/myrepo-module-input.XXXXXX")"
        if ! read_module_metadata_file "$module_file" > "$metadata_input"; then
            rm -f "$metadata_input"
            log "E" "Failed to read module metadata from $module_file"
            return 1
        fi
        if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
            if ! sudo modifyrepo_c --mdtype=modules --compress "$metadata_input" "$repodata_path" >/dev/null 2>&1; then
                rm -f "$metadata_input"
                log "E" "Failed to inject module metadata from $module_file into $repodata_path"
                return 1
            fi
            sudo find "$repodata_path" -maxdepth 1 -name '*modules.yaml*' -exec chmod 0644 {} +
        else
            if ! modifyrepo_c --mdtype=modules --compress "$metadata_input" "$repodata_path" >/dev/null 2>&1; then
                rm -f "$metadata_input"
                log "E" "Failed to inject module metadata from $module_file into $repodata_path"
                return 1
            fi
            find "$repodata_path" -maxdepth 1 -name '*modules.yaml*' -exec chmod 0644 {} +
        fi
        rm -f "$metadata_input"
        injected=1
    done

    [[ $injected -eq 1 ]] || return 0
    return 0
}

# Update repository metadata using createrepo_c
function update_repository_metadata() {
    local repo_name="$1"
    local repo_path="$2"  # This could be either getPackage path or direct repo path (for manual repos)
    
    # Determine if this is a manual repository or regular repository
    local is_manual_repo=false
    for manual_repo in "${MANUAL_REPOS[@]}"; do
        if [[ "$repo_name" == "$manual_repo" ]]; then
            is_manual_repo=true
            break
        fi
    done
    
    local repo_base_path
    local packages_path
    local module_backup_dir=""
    
    if [[ $is_manual_repo == true ]]; then
        # For manual repositories, repo_path is already the base path
        repo_base_path="$repo_path"
        packages_path="$repo_path"
    log "D" "$(align_repo_name "$repo_name"): Processing as manual repository" 3
    else
        # For regular repositories, we need to get the base path
        repo_base_path=$(get_repo_base_path "$repo_name")
        local get_repo_result=$?
        packages_path="$repo_path"  # This is the getPackage path
    log "D" "$(align_repo_name "$repo_name"): Processing as regular repository (getPackage structure)" 3
        
        if [[ $get_repo_result -ne 0 ]]; then
            log "E" "Failed to get repository base path for: $repo_name"
            return 1
        fi
    fi
    
    if [[ ! -d "$packages_path" ]]; then
        log "W" "Repository packages path does not exist: $packages_path"
        return 1
    fi
    
    # Check if there are any RPM files to create metadata for
    local rpm_count
    rpm_count=$(find "$packages_path" -name "*.rpm" -type f 2>/dev/null | wc -l)
    
    if [[ $rpm_count -eq 0 ]]; then
    log "D" "$(align_repo_name "$repo_name"): No RPM files found, skipping metadata update" 2
        return 0
    fi
    
    if [[ $DRY_RUN -eq 1 ]]; then
        log "I" "🔍 $(align_repo_name "$repo_name"): Would update repository metadata (createrepo_c --update on $repo_base_path)"
        return 0
    fi
    
    # Preserve any module metadata files before repodata regeneration so modular
    # repo views do not disappear when repodata is rebuilt from a filtered subset.
    module_backup_dir=$(preserve_module_metadata "$repo_base_path") || return 1
    if [[ -n "$module_backup_dir" ]]; then
        log "D" "$(align_repo_name "$repo_name"): Preserved modular metadata under $module_backup_dir" 2
    fi

    # Replace the preserved copy with what build_repo_cache() harvested from
    # DNF's own cache this run, if any, so new upstream module builds are
    # picked up instead of carrying forward a stale preserved copy forever.
    if [[ -n "$module_backup_dir" && "$is_manual_repo" != true ]]; then
        refresh_module_metadata_from_dnf_cache "$repo_name" "$module_backup_dir"
    fi

    # Download any module artifact RPMs that are referenced in the upstream
    # module metadata but missing from the local packages directory. This keeps
    # the upstream NEVRAs valid so DNF module resolution works on air-gapped
    # systems even when newer standalone builds of the same packages exist.
    if [[ -n "$module_backup_dir" && "$is_manual_repo" != true ]]; then
        download_module_artifact_rpms "$repo_name" "$repo_base_path" "$packages_path"
    fi

    # Optional stream-aware filtering for modular repos. If MODULE_STREAMS is not
    # set, infer the relevant stream(s) from the RPM names currently selected for
    # this repository and filter the module metadata to those streams only.
    local inferred_module_streams=""
    if [[ -n "${MODULE_STREAMS:-}" ]]; then
        inferred_module_streams="$MODULE_STREAMS"
    else
        inferred_module_streams="$(infer_module_streams_for_repo "$repo_base_path" "$packages_path")"
    fi
    if [[ -n "$inferred_module_streams" ]]; then
        filter_module_metadata_for_streams "$repo_base_path" "$inferred_module_streams"
        if [[ -n "$module_backup_dir" ]]; then
            filter_module_metadata_for_streams "$module_backup_dir" "$inferred_module_streams"
        fi
        log "I" "$(align_repo_name "$repo_name"): Filtered module metadata to streams: $inferred_module_streams" 2
    fi

    # createrepo_c --update reads the *previous* repomd.xml and auto-copies
    # forward any non-standard metadata record it references (e.g. "modules"),
    # even before we get a chance to re-inject the correct/filtered content.
    # Deleting the live module file here used to make that copy-forward fail
    # ("Cannot open file ...-modules.yaml.zst") since createrepo_c still tried
    # to copy a file we had just removed. Leaving it in place lets createrepo_c
    # carry the old copy forward harmlessly; inject_module_metadata_into_repodata()
    # unconditionally overwrites it afterward with the correct filtered content.
    
    if [[ $is_manual_repo == true ]]; then
    log "I" "🔄 $(align_repo_name "$repo_name"): Updating manual repository metadata..." 2
    else
    log "I" "🔄 $(align_repo_name "$repo_name"): Updating repository metadata (repodata at repository level)..." 2
    fi
    
    # Ensure the repository base directory exists
    if [[ ! -d "$repo_base_path" ]]; then
        mkdir -p "$repo_base_path" 2>/dev/null || {
            if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
                sudo mkdir -p "$repo_base_path"
                sudo chown "$USER:$USER" "$repo_base_path" 2>/dev/null || true
                chmod "$DEFAULT_DIR_PERMISSIONS" "$repo_base_path" 2>/dev/null || true
            fi
        }
    fi
    
    # Automatically fix permissions when needed (improved from original script)
    if [[ $ELEVATE_COMMANDS -eq 1 && -n "$USER" ]]; then
        if [[ -d "$repo_base_path/repodata" ]]; then
            sudo chown -R "$USER:$USER" "$repo_base_path/repodata" 2>/dev/null || true
        fi
        sudo chown "$USER:$USER" "$repo_base_path" 2>/dev/null || true
        chmod "$DEFAULT_DIR_PERMISSIONS" "$repo_base_path" 2>/dev/null || true
    fi
    
    # Build createrepo command with parallel compression
    local createrepo_cmd=""
    if command -v createrepo_c >/dev/null 2>&1; then
        createrepo_cmd="createrepo_c --update"
        # Use parallel workers if enabled and available
        if [[ $USE_PARALLEL_COMPRESSION -eq 1 ]]; then
            createrepo_cmd+=" --workers $PARALLEL"
        fi
    elif command -v createrepo >/dev/null 2>&1; then
        log "W" "createrepo_c not found, falling back to createrepo (slower)"
        createrepo_cmd="createrepo --update"
    else
        log "E" "Neither createrepo_c nor createrepo found - cannot update repository metadata"
        restore_preserved_module_metadata "$repo_base_path" "$module_backup_dir"
        return 1
    fi
    
    # IMPORTANT: Run createrepo on the repository base path
    # For regular repos: this ensures repodata is created at repository level, not inside getPackage
    # For manual repos: this is the same as the packages path
    createrepo_cmd+=" \"$repo_base_path\""
    
    # Add sudo if elevation is enabled
    if [[ $ELEVATE_COMMANDS -eq 1 ]]; then
        createrepo_cmd="sudo $createrepo_cmd"
    fi
    
    log "D" "Running: $createrepo_cmd" 2
    
    # Execute createrepo command
    local createrepo_output
    if createrepo_output=$(eval "$createrepo_cmd" 2>&1); then
        if ! inject_module_metadata_into_repodata "$repo_base_path" "$module_backup_dir"; then
            restore_preserved_module_metadata "$repo_base_path" "$module_backup_dir"
            log "E" "❌ $(align_repo_name "$repo_name"): Failed to add module metadata to repodata"
            return 1
        fi
        restore_preserved_module_metadata "$repo_base_path" "$module_backup_dir"
        if [[ $is_manual_repo == true ]]; then
            log "I" "✅ $(align_repo_name "$repo_name"): Manual repository metadata updated successfully" 2
        else
            log "I" "✅ $(align_repo_name "$repo_name"): Repository metadata updated successfully (repodata created at repository level)" 2
        fi
        return 0
    else
        restore_preserved_module_metadata "$repo_base_path" "$module_backup_dir"
        log "E" "❌ $(align_repo_name "$repo_name"): Failed to update repository metadata"
        [[ -n "$createrepo_output" ]] && log "E" "   createrepo output: $createrepo_output"
        return 1
    fi
}

# Check available disk space under LOCAL_REPO_PATH and abort if below minimum threshold.
# Configurable via MIN_FREE_SPACE_MB (default: 2048 MB = 2 GB).
# shellcheck disable=SC2120
function check_disk_space() {
    local path="${1:-$LOCAL_REPO_PATH}"
    local min_mb="${MIN_FREE_SPACE_MB:-2048}"

    # Ensure the path exists before querying
    if [[ ! -d "$path" ]]; then
        log "W" "Disk space check skipped: path does not exist: $path"
        return 0
    fi

    local avail_mb
    avail_mb=$(df --output=avail -m "$path" 2>/dev/null | tail -1 | tr -d ' ')

    if [[ -z "$avail_mb" || ! "$avail_mb" =~ ^[0-9]+$ ]]; then
        log "W" "Could not determine available disk space for $path - skipping check"
        return 0
    fi

    local avail_gb
    avail_gb=$(awk "BEGIN {printf \"%.1f\", $avail_mb / 1024}")

    if [[ $avail_mb -lt $min_mb ]]; then
        log "E" "❌ Insufficient disk space on $path"
        log "E" "   Available: ${avail_mb} MB (${avail_gb} GB)"
        log "E" "   Required:  ${min_mb} MB ($(awk "BEGIN {printf \"%.1f\", $min_mb / 1024}") GB)"
        log "E" "   Free up space or lower MIN_FREE_SPACE_MB (current: ${min_mb}) to override."
        exit 1
    fi

    log "I" "✅ Disk space OK: ${avail_mb} MB (${avail_gb} GB) available on $path (min: ${min_mb} MB)"
}

# Validate requirements and handle special execution modes
function validate_and_handle_modes() {
    # Validate basic requirements
    if [[ ! -d "$LOCAL_REPO_PATH" ]]; then
        log "E" "Local repository path does not exist: $LOCAL_REPO_PATH"
        exit 1
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        log "I" "DRY RUN mode enabled - no changes will be made"
    fi

    case "$SYNC_MODE" in
        local|remote) ;;
        *)
            log "E" "Invalid sync mode: $SYNC_MODE (allowed: local, remote)"
            exit 1
            ;;
    esac

    # Handle sync-only mode (exits early if enabled)
    if [[ $SYNC_ONLY -eq 1 ]]; then
        log "I" "SYNC ONLY mode - skipping package processing, sync mode: $SYNC_MODE"
        local sync_exit_code=0
        sync_to_shared_repos || sync_exit_code=$?
        if [[ $sync_exit_code -ne 0 ]]; then
            log "E" "Sync failed with exit code $sync_exit_code"
            exit "$sync_exit_code"
        fi
        log "I" "Sync completed successfully"
        exit 0
    fi

    # Show package limits if configured
    if [[ $MAX_PACKAGES -gt 0 ]]; then
        log "I" "Package limit: $MAX_PACKAGES packages"
    fi

    # Show changed package limit with new logic: 0=none, -1=unlimited, >0=specific limit
    if [[ $MAX_CHANGED_PACKAGES -eq 0 ]]; then
        log "I" "Changed packages limit: No changed packages allowed"
    elif [[ $MAX_CHANGED_PACKAGES -gt 0 ]]; then
        log "I" "Changed packages limit: $MAX_CHANGED_PACKAGES packages (new + updates)"
    fi
    # -1 or negative means unlimited, no message needed
}

# Validate repository structure and detect common issues
function validate_repository_structure() {
    log "D" "Validating repository structure..." 2
    
    # Check for invalid getPackage directory directly under LOCAL_REPO_PATH
    if [[ -d "$LOCAL_REPO_PATH/getPackage" ]]; then
        log "W" "⚠️  DETECTED BUG: Invalid getPackage directory found at $LOCAL_REPO_PATH/getPackage"
        log "W" "   This is incorrect - getPackage should only exist as subdirectories under repository directories"
        log "W" "   Example: $LOCAL_REPO_PATH/ol9_appstream/getPackage/ (correct)"
        log "W" "   NOT: $LOCAL_REPO_PATH/getPackage/ (incorrect - this is the detected issue)"
        
        # Count files in the invalid directory
        local file_count=0
        if [[ -d "$LOCAL_REPO_PATH/getPackage" ]]; then
            file_count=$(find "$LOCAL_REPO_PATH/getPackage" -name "*.rpm" -type f 2>/dev/null | wc -l)
            if [[ $file_count -gt 0 ]]; then
                log "W" "   The invalid directory contains $file_count RPM files that may need to be moved"
                log "W" "   Manual intervention required to fix this issue"
            else            
                log "I" "   The invalid directory appears to be empty - safe to remove"
            fi
        fi
        
        return 1  # Structure validation failed
    fi
    
    log "D" "Repository structure validation passed" 2
    return 0
}


### Main execution section (guarded so the script can be sourced for tests) ###
if [[ "${BASH_SOURCE[0]}" == "${0}" && "${MYREPO_SOURCE_ONLY:-0}" -ne 1 ]]; then
    SCRIPT_START_TIME=$(date +%s)
    # Initialize DNF command array early
    get_dnf_cmd
    load_config
    parse_args "$@" || exit 1
    configure_os_major_boundary || exit 1
    if [[ ${WRITE_DEFAULT_CONFIG:-0} -eq 1 ]]; then
        write_default_config_file || true
        exit 0
    fi
    if [[ $SELF_TEST -eq 1 ]]; then
        run_self_test
    fi
    check_command_elevation
    validate_repository_structure
    show_runtime_status
    validate_and_handle_modes
    print_phase_banner 1 4 "Preparation"
    # Run cleanup before the disk-space gate so a low-space condition can be
    # self-healed by removing uninstalled packages, retaining upgrade candidates.
    if [[ $CLEANUP_UNINSTALLED -eq 1 ]]; then
        cleanup_uninstalled_packages || exit 1
    else
        log "I" "Package cleanup disabled (both stages)"
    fi
    check_disk_space
    full_rebuild_repos
    cleanup_old_cache_directories
    build_repo_cache
    process_packages || exit 1
    sync_to_shared_repos
    report_failed_downloads
    report_unknown_packages
    _touch_internal_state_refs

    SCRIPT_END_TIME=$(date +%s)
    SCRIPT_DURATION=$((SCRIPT_END_TIME - SCRIPT_START_TIME))
    if [[ $SCRIPT_DURATION -lt 60 ]]; then
            DURATION_HUMAN="${SCRIPT_DURATION}s"
    else
            mins=$((SCRIPT_DURATION / 60))
            secs=$((SCRIPT_DURATION % 60))
            DURATION_HUMAN="${mins}m${secs}s"
    fi
    log "I" "${0##*/} v${VERSION} completed successfully in ${DURATION_HUMAN}"
    if [[ $JSON_SUMMARY -eq 1 ]]; then
        emit_json_summary > "${LOG_DIR%/}/myrepo-summary.json" 2>/dev/null || emit_json_summary
    fi
fi
