# Repo Handler Script (v2.4.37)

Author: Dániel Némethy (<nemethy@moderato.hu>)

## Purpose

`myrepo.sh` builds and maintains lean local RPM repositories that mirror only the packages actually installed on a host (plus any manually managed repositories). It can then update repository metadata and optionally sync the result to a shared location. Intended for disconnected / controlled environments where you need a reproducible subset of upstream repositories.

## Workflow Diagram

The high‑level flow (golden system -> curated local repos -> optional sync) is illustrated below:

![MyRepo Workflow](images/MyRepo.png)

Legend:

- Golden / source system: authoritative list of currently installed RPMs.
- Repo handler (`myrepo.sh`): classifies packages (NEW / UPDATE / EXISTS), downloads only what is missing or newer, prunes removed ones, regenerates metadata.
- Local lean repositories: minimal per‑repository trees containing just required RPMs + `repodata/`.
- (Optional) Shared / exported repository location: synchronized mirror for other consumers or air‑gapped hosts.

Result: You retain only the subset of upstream content actually in use, drastically shrinking storage and transfer footprint while preserving reproducibility.

### Single-File Design Philosophy

This project is intentionally delivered as **one self‑contained Bash script** (plus an optional config file):

Why one file:

1. Zero install friction – copy `myrepo.sh` to a host and run.
2. Easier auditing – security / change reviews can diff a single artifact.
3. Air‑gapped friendliness – no module resolution or path dependencies.
4. Rapid field patching – emergency edits can be applied in place, then replaced later with a clean upstream copy.

What this means:

- No sourcing of external helper libraries is required (and we keep it that way).
- `myrepo.cfg` is **optional**; absence falls back to safe internal defaults.
- Any future feature must justify extraction; preference is structured sections inside the same file with clear comment banners.

Non‑goals (by design):

- Splitting into many shell modules.
- Introducing a build / packaging step.
- Requiring installation of the project into system paths to function.

Implemented convenience: `--write-default-config` writes a commented template `myrepo.cfg` if none exists (will not overwrite).

## What It Actually Does (Current Implementation)

1. Loads defaults and (if present) `myrepo.cfg` located beside the script.
2. Auto‑detects privilege mode (root / sudo / user) and uses `dnf` directly or via `sudo`.
3. Builds / reuses a shared metadata cache of repository package lists (only for installed packages) under `SHARED_CACHE_PATH`.
4. Removes RPMs whose name + architecture are no longer installed (`cleanup_uninstalled_packages`), before the disk-space check. Previous versions of installed packages and required module artifacts are retained.
5. Checks available disk space under `LOCAL_REPO_PATH` (`MIN_FREE_SPACE_MB`) and aborts if still below the minimum after cleanup.
6. Queries all installed packages with repository info using `dnf repoquery`.
7. Filters, normalizes and deduplicates the package list (skips invalid repos, collapses duplicates, optional name regex filter).
8. Determines the source repository for each package (resolving `@System` packages using cached metadata, fallback heuristics and manual repo scan).
9. Classifies each package as NEW / UPDATE / EXISTS per repository using the stored RPM epoch and existing version/release compatibility rules. A same-filename older-epoch collision stops the build rather than overwriting the retained RPM.
10. Copies RPMs from configured local source directories first (avoids redownloading already available artifacts).
11. Batches remaining NEW and UPDATE downloads per repository using `dnf download`, with fallback to smaller batches and individual retries; tracks failed downloads.
12. Prunes superseded versions after verifying a replacement: normal repositories require an exact installed NEVRA; manual repositories retain the highest RPM epoch/version/release per name and architecture, regardless of installed state. Module artifacts and configured exact exceptions remain protected. Then generates repository metadata (`createrepo_c --update`) at the repository base directory (not inside `getPackage`), including manual repositories when changed.
13. (Optional) Syncs the local repository tree to a shared path, skipping disabled repos.
14. Produces: colored per‑package log lines, a per‑repository summary table, failed download report, unknown package report.

With `--os-major`, foreign-major Oracle packages left installed after an OS
upgrade are mirrored using the highest same-name, same-architecture candidate
in the selected major's eligible Oracle metadata, even if its version is lower
than the installed foreign-major version. Epoch, version and release determine
candidate order. Missing or equally ranked cross-repository candidates stop
package processing with an error; repository filters and manual repositories
remain authoritative. Native packages, exact eligible metadata matches,
third-party packages and runs without `--os-major` retain installed-NEVRA
selection. Explicit-major source lookup does not guess OL9 repositories from
vendor/name heuristics. This only selects mirror payload: it does not replace
installed packages or authorize a build, publication or target installation.

## Repository Layout

```text
LOCAL_REPO_PATH/
   <repo_name>/
      repodata/              (generated here)
      getPackage/            (RPM files stored here)
         pkgA-ver-rel.arch.rpm
         ...
   <manual_repo>/
      repodata/
      getPackage/ (same structure)
```

Manual repositories are listed in `MANUAL_REPOS` and are NOT downloaded from DNF; only existing or locally supplied RPMs are included. The script will not attempt to fetch missing RPMs for manual repos.

## Key Features Implemented

- NEW / UPDATE / EXISTS classification with filename pattern + version comparison (RPM vercmp + numeric fallback).
- Local RPM reuse: scans `LOCAL_RPM_SOURCES` before downloading.
- Batch + fallback download strategy with progress output and centralized threshold-based logging (log LEVEL "message" [debug_threshold]).
- Shared repository metadata cache with age invalidation (`CACHE_MAX_AGE`).
- Two-stage cleanup: remove uninstalled names/architectures from normal repositories, then prune superseded versions after verifying replacements in normal and manual repositories; protects module artifacts and configured exceptions.
- Metadata generation via `createrepo_c` with optional parallel workers.
- Modular metadata handling: preserves `modules.yaml` / `modules.yml` before repodata refresh, restores them afterwards, and can filter the repo to a selected DNF module stream via `MODULE_STREAMS` or automatic stream inference from the contained RPM set. Preservation and removal use the configured elevation path, so root-owned module files do not cause silent metadata-update failures when the script runs as a normal user. `build_repo_cache()` also harvests the freshly-synced upstream `modules.yaml` from DNF's own repo cache while it queries each repo, so `update_repository_metadata()` can refresh modular repodata with the same upstream sync instead of only ever carrying forward a stale preserved copy (v2.4.24).
- Auto privilege detection (`ELEVATE_COMMANDS`=auto) – uses sudo only when needed.
- Filtering: include (`--repos`), exclude (`--exclude-repos`), name regex (`--name-filter`).
- Limits: `--max-packages` (overall processed), `--max-changed-packages` (new + update downloads; 0=none, -1=unlimited).
- Dry run mode (`--dry-run`) showing intended actions without changes.
- Manual repository metadata refresh detection (timestamp + presence logic).
- Summary table and reports (failed downloads, unknown packages).
- Plain / no-emoji output mode (`--plain` / `--no-emoji`) for parser-friendly logs.

## Modular repository metadata handling

Some Oracle Linux / RHEL-style repositories expose DNF module streams through `modules.yaml` or `modules.yml` files in the repository metadata. When a curated subset repo is rebuilt, `myrepo.sh` now preserves and restores those module metadata files before and after repodata regeneration so the filtered repository keeps module information instead of silently dropping it.

If the repo contains only a subset of streams, the script can also narrow the metadata to the relevant stream(s):

- `MODULE_STREAMS="1.26"` explicitly retains only the selected stream.
- If `MODULE_STREAMS` is unset, the script tries to infer the right stream automatically from the RPMs present in the repo.

This is important for subset repos that mirror only selected package versions, because DNF otherwise may show an incomplete or misleading module stream list after metadata regeneration.

## Configuration (`myrepo.cfg`)

Place `myrepo.cfg` next to `myrepo.sh`. Any shell assignments override defaults. Example snippet:

```bash
LOCAL_REPO_PATH="/repo"
SHARED_REPO_PATH="/mnt/hgfs/ForVMware/ol9_repos"
MANUAL_REPOS=("ol9_edge")
LOCAL_RPM_SOURCES=("$HOME/rpmbuild/RPMS" "/var/cache/dnf")
MAX_CHANGED_PACKAGES=-1
DEBUG_LEVEL=1
```

You may also supply `MANUAL_REPOS` as a comma list via CLI (`--manual-repos ol9_edge,custom_repo`).

### Tunables Reference (All Adjustable Variables & Flags)

| Category | Name / Flag | Type | Default | How to Set | Effect |
| -------- | ----------- | ---- | ------- | ---------- | ------ |
| Paths | LOCAL_REPO_PATH | path | /repo | cfg/env | Root of local repo tree |
| Paths | SHARED_REPO_PATH | path | /mnt/hgfs/ForVMware/ol9_repos | cfg/env | rsync target |
| Paths | SHARED_CACHE_PATH | path | /var/cache/myrepo | cfg/env | Shared metadata cache |
| Repos | MANUAL_REPOS | list | (ol9_edge) | cfg/CLI | Manual repos (no DNF fetch) |
| Repos | EXCLUDE_REPOS --exclude-repos | list | (empty) | cfg/CLI | Skip listed repos |
| Filters | NAME_FILTER --name-filter | regex | (none) | cfg/CLI | Limit packages by name |
| Filters | REPOS --repos | list | (all enabled) | env/CLI | Only process listed repos |
| Filters | REPO_OS_MAJOR --os-major | 9 or 10 | (unset) | cfg/env/CLI | Select only matching `olN_*` repositories, isolate caches and reject cross-major publication paths |
| Limits | MAX_PACKAGES --max-packages | int | 0 | cfg/CLI | Cap total processed (0=∞) |
| Limits | MAX_CHANGED_PACKAGES --max-changed-packages | int | -1 | cfg/CLI | Cap downloads (new+update) |
| Behavior | CLEANUP_UNINSTALLED --cleanup-uninstalled | bool | 1 | cfg/CLI | Remove uninstalled packages and safely prune superseded versions |
| Behavior | CLEANUP_KEEP_PACKAGES | array | empty | cfg | Preserve exact `repo\|name\|epoch\|version\|release\|arch` RPM identities during cleanup |
| Behavior | SYNC_MODE --sync-mode | enum | local | cfg/CLI/env | Sync strategy: local copy or built-in remote rsync |
| Behavior | REMOTE_SYNC_HOST --remote-sync-host | string | (empty) | cfg/CLI/env | Remote host in remote sync mode |
| Behavior | REMOTE_SYNC_USER --remote-sync-user | string | (empty) | cfg/CLI/env | Remote SSH user in remote sync mode |
| Behavior | REMOTE_SYNC_SOURCE_BASE --remote-sync-source-base | path | SHARED_REPO_PATH | cfg/CLI/env | Source base directory for remote sync |
| Behavior | REMOTE_SYNC_TARGET_BASE --remote-sync-target-base | path | (empty) | cfg/CLI/env | Remote destination base path |
| Behavior | REMOTE_SYNC_MAPPING_FILE --remote-sync-mapping-file | path | (none) | cfg/CLI/env | Optional repo mapping file |
| Behavior | REMOTE_SYNC_TARGET_STYLE --remote-sync-target-style | enum | gitbash | cfg/CLI/env | Remote rsync path style (gitbash/cygwin/unix) |
| Behavior | REMOTE_SYNC_REMOTE_OS --remote-sync-remote-os | enum | windows | cfg/CLI/env | Remote host type (windows/unix) |
| Behavior | REMOTE_SYNC_TIMEOUT --remote-sync-timeout | int | 300 | cfg/CLI/env | Rsync timeout in seconds (0=none) |
| Behavior | REMOTE_SYNC_PROTOCOL --remote-sync-protocol | int | (auto) | cfg/CLI/env | Rsync protocol version (empty=auto) |
| Behavior | REMOTE_SYNC_MAX_RETRIES --remote-sync-max-retries | int | 2 | cfg/CLI/env | Retry count for transient rsync failures |
| Behavior | NO_SYNC --no-sync | bool | 0 | env/CLI | Skip rsync stage |
| Behavior | SYNC_ONLY -s\|--sync-only | bool | 0 | CLI | Only sync, skip processing |
| Behavior | NO_METADATA_UPDATE --no-metadata-update | bool | 0 | env/CLI | Skip createrepo_c |
| Behavior | FULL_REBUILD --full-rebuild | bool | 0 | cfg/CLI | Purge repos then rebuild |
| Behavior | FORCE_REDOWNLOAD | bool | 0 | cfg/env | Remove existing before download |
| Performance | PARALLEL --parallel | int | 6 | cfg/CLI | Worker hint (metadata compression) |
| Performance | USE_PARALLEL_COMPRESSION --parallel-compression | bool | 1 | cfg/CLI | Enable parallel createrepo |
| Performance | CACHE_MAX_AGE --cache-max-age | seconds | 14400 | cfg/CLI | Repo metadata cache TTL |
| Performance | DNF_SERIAL --dnf-serial | bool | 0 | cfg/CLI | Force serial DNF ops |
| Performance | PROGRESS_UPDATE_INTERVAL | seconds | 30 | cfg/env | Large download progress cadence |
| Privilege | ELEVATE_COMMANDS | bool | 1 | cfg/env | Auto sudo when non-root |
| Output | DEBUG_LEVEL --debug | int | 1 | cfg/CLI/env | Verbosity (0–3) |
| Output | PLAIN_MODE --plain/--no-emoji | bool | 0 | cfg/CLI/env | Disable emojis & color |
| Output | JSON_SUMMARY --json-summary | bool | 0 | CLI/env | Emit JSON run summary |
| Output | SELF_TEST --self-test | bool | 0 | CLI | Environment diagnostics JSON & exit |
| Output | WRITE_DEFAULT_CONFIG --write-default-config | bool | 0 | CLI | Generate template cfg then exit |
| Timeouts | DNF_QUERY_TIMEOUT | seconds | 60 | cfg/env | Repoquery/basic ops timeout |
| Timeouts | DNF_CACHE_TIMEOUT | seconds | 120 | cfg/env | Cache build repoquery timeout |
| Timeouts | DNF_DOWNLOAD_TIMEOUT | seconds | 1800 | cfg/env | Download operation timeout |
| Timeouts | SUDO_TEST_TIMEOUT | seconds | 5 | cfg/env | Non-blocking sudo probe |
| Module metadata | MODULE_ARTIFACT_NEGATIVE_CACHE_TTL | seconds | 604800 | cfg/env | How long to skip confirmed-unavailable module artifact RPMs |
| Module metadata | MODULE_ARTIFACT_NEGATIVE_CACHE_SUFFIX | string | module-artifact-missing.cache | cfg/env | Per-repo negative-cache filename suffix under SHARED_CACHE_PATH |
| Test Hooks | MYREPO_TEST_BREAK_VERSION(_COUNT) | bool/int | 0 / 5 | env | Step debugger in version compare |
| Test Hooks | MYREPO_TEST_BREAK_DETERMINE(_COUNT) | bool/int | 0 / 5 | env | Step debugger for source determination |
| Test Hooks | MYREPO_TEST_ENABLE_SELECTIVE | bool | 0 | env | Force selective metadata path |

Precedence: CLI > Environment > myrepo.cfg > internal default.

Test hooks are for development only—do not enable them in production automation.

## Command Line Options (Implemented)

```text
--cache-max-age SEC              Max age for cached repo metadata
--shared-cache-path PATH         Cache directory (default: /var/cache/myrepo)
--cleanup-uninstalled | --no-cleanup-uninstalled
--parallel-compression | --no-parallel-compression
--debug [LEVEL]                  If no LEVEL, defaults to 2
--dry-run                        No filesystem or download changes
--exclude-repos list             Comma-separated
--full-rebuild                   Purge all RPMs + repodata first
--local-repo-path PATH
--log-dir PATH                   (currently informational)
--manual-repos list              Comma-separated (overrides config)
--max-packages INT               Limit packages processed (0 = unlimited)
--max-changed-packages INT       Limit NEW+UPDATE downloads (0=none, -1=unlimited)
--name-filter REGEX              Process only matching package names
--parallel INT                   Worker hint for compression / future parallelism
--repos list                     Only these repositories
--os-major 9|10                  Enforce Oracle Linux major-version boundaries
--refresh-metadata               Force rebuild of cache timestamp + dnf metadata clean
--set-permissions                (basic permission normalization)
--shared-repo-path PATH          Target sync destination
--sync-mode MODE                 Sync mode: local|remote
--remote-sync-host HOST          Remote host for remote sync mode
--remote-sync-user USER          Remote SSH user for remote sync mode
--remote-sync-source-base PATH   Source base for remote sync (default: SHARED_REPO_PATH)
--remote-sync-target-base PATH   Remote target base path
--remote-sync-mapping-file FILE  Optional mapping file (PowerShell format)
--remote-sync-target-style STYLE Remote path style: gitbash|cygwin|unix
--remote-sync-remote-os OS       Remote OS type: windows|unix
--remote-sync-timeout SEC        Rsync timeout in seconds (default: 300, 0=none)
--remote-sync-protocol VER       Rsync protocol version (default: auto-negotiate)
--remote-sync-max-retries N      Retry count for transient rsync failures (default: 2)
-s | --sync-only                 Skip processing; just sync
--no-sync                        Skip sync stage
--no-metadata-update             Skip createrepo_c
--dnf-serial                     Hint to avoid parallel DNF (currently advisory)
--self-test                      Run environment diagnostics and output JSON then exit
--json-summary                   Emit machine-readable run summary (JSON file/stdout)
--plain / --no-emoji             Disable emojis & colors; use plain tokens (ERR/WARN/INFO/OK/DBG)
-v | --verbose                   Set debug level 2
-h | --help                      Show help
```

## Environment / Important Variables

| Variable | Meaning |
| ---------- | ------- |
| LOCAL_REPO_PATH | Root of local repositories |
| SHARED_REPO_PATH | Sync destination (rsync target) |
| SYNC_MODE | Sync strategy (`local` or `remote`) |
| REMOTE_SYNC_HOST | Remote host for built-in remote sync |
| REMOTE_SYNC_USER | Remote SSH user for built-in remote sync |
| REMOTE_SYNC_SOURCE_BASE | Source base directory for remote sync |
| REMOTE_SYNC_TARGET_BASE | Remote destination base path |
| REMOTE_SYNC_MAPPING_FILE | Optional mapping file for repo-to-path sync |
| REMOTE_SYNC_TARGET_STYLE | Remote rsync path style (`gitbash`, `cygwin`, `unix`) |
| REMOTE_SYNC_REMOTE_OS | Remote OS mode (`windows` or `unix`) |
| REMOTE_SYNC_TIMEOUT | Rsync timeout in seconds (default: 300, 0=none) |
| REMOTE_SYNC_PROTOCOL | Rsync protocol version (empty=auto-negotiate) |
| REMOTE_SYNC_MAX_RETRIES | Retry count for transient rsync failures (exit 12,23,24,25) |
| MANUAL_REPOS | Array of manual repositories (no DNF fetch) |
| LOCAL_RPM_SOURCES | Directories scanned for existing RPMs first |
| CACHE_MAX_AGE | Seconds before repo metadata cache refresh |
| MAX_CHANGED_PACKAGES | Cap on new+updated downloads (-1 unlimited, 0 forbid) |
| ELEVATE_COMMANDS | 1 (auto) or 0 (never sudo) |
| FORCE_REDOWNLOAD | 1 remove existing before download, 0 keep until success |
| DEBUG_LEVEL | 0–3 impact verbosity (with threshold-aware log function) |

### Logging System (v2.4.0)

Unified logging helper:

```text
log LEVEL "message" [threshold]
```

Where:

- LEVEL: E (error), W (warn), I (info), D (debug)
- threshold (optional numeric): Minimum DEBUG_LEVEL required to emit this message (applies to D and I levels; E/W always shown unless DEBUG_LEVEL=0 and externally suppressed)

Examples:

```bash
log "D" "Using cache directory: $cache_dir" 2   # Shown when DEBUG_LEVEL >=2
log "I" "   Skipping manual repo: $pkg" 1        # Info gated at level 1+
log "E" "Failed to build cache"                # Always shown
```

Legacy inline patterns like `[[ $DEBUG_LEVEL -ge 2 ]] && ...` have been replaced for consistency, reducing conditional clutter and centralizing verbosity control. Former level 4 (TRACE) output has been folded into level 3 (VERBOSE); maximum DEBUG_LEVEL is now 3.

#### Plain / No-Emoji Mode

Some CI systems or minimal terminals render emojis poorly or strip ANSI colors. Enable plain mode with `--plain` (alias: `--no-emoji`) to output ASCII tokens instead of emojis and omit color escapes.

Token mapping:

| Emoji Context | Plain Token |
|---------------|-------------|
| ❌ error      | ERR         |
| ⚠️ warning    | WARN        |
| ✅ success    | OK          |
| ⏳ / 📘 info  | INFO        |
| (debug)       | DBG         |

Example:

```bash
./myrepo.sh --plain --dry-run --name-filter '^bash$'
```

Environment variable alternative:

```bash
export PLAIN_MODE=1
./myrepo.sh
```

Plain mode also removes ANSI color sequences for maximum log parser friendliness.

### Test / Development Hooks

These environment variables are intended strictly for testing and development. Do **not** enable them in production workflows.

Current (namespaced) forms:

| Variable | Purpose | When Honored |
| ---------- | --------- | -------------- |
| MYREPO_TEST_ENABLE_SELECTIVE=1 | Force-mark one repo as changed to exercise selective metadata update path during tests. | During package status evaluation; ignored if `CHANGED_REPOS` already populated. |
| MYREPO_TEST_BREAK_VERSION=1 | Interactive step prompts inside `version_is_newer` for the first N comparisons (see count var). | Each version comparison until counter hits 0. |
| MYREPO_TEST_BREAK_VERSION_COUNT=5 | Remaining interactive steps for `version_is_newer`. Decremented automatically. | Set before run to adjust step budget. |
| MYREPO_TEST_BREAK_DETERMINE=1 | Interactive step prompts inside `determine_repo_source`. | Each determine invocation until counter hits 0. |
| MYREPO_TEST_BREAK_DETERMINE_COUNT=5 | Remaining interactive steps for `determine_repo_source`. | Set before run. |

Legacy backward-compatible aliases (still accepted, mapped automatically if the new ones are unset): `ENABLE_TEST_SELECTIVE`, `MYREPO_BREAK_VERSION(_COUNT)`, `MYREPO_BREAK_DETERMINE(_COUNT)`.

Interactive breakpoint usage example (safe dry‑run):

```bash
MYREPO_TEST_BREAK_VERSION=1 MYREPO_TEST_BREAK_VERSION_COUNT=3 \
MYREPO_TEST_BREAK_DETERMINE=1 MYREPO_TEST_BREAK_DETERMINE_COUNT=2 \
DRY_RUN=1 DEBUG_LEVEL=2 ./myrepo.sh --dry-run --name-filter '^bash$'
```

Enter (newline) to step, `c` to continue (disable further breaks), `q` to abort. These are *development only* diagnostics and should not be enabled in production automation.

Notes:

- The selective metadata optimization updates metadata only for repositories whose RPM contents changed (added / updated / removed). If `CHANGED_REPOS` ends empty we conservatively scan all.
- All test hook variables are *debugging aids*; avoid in production runs.

All can be overridden via `myrepo.cfg` or CLI; CLI wins.

## Typical Workflow

1. Place script + config: `/opt/tools/myrepo.sh`, `/opt/tools/myrepo.cfg`.
2. Ensure `LOCAL_REPO_PATH` exists (e.g. `/repo`).
3. Run once to build cache & populate repos: `./myrepo.sh --debug 2`.
4. Add new packages (install them on system or drop into manual repo) and rerun.
5. Sync results: either automatic (default) or later with `./myrepo.sh -s`.

## Examples

Download only changed packages for selected repos:

```bash
./myrepo.sh --repos ol9_baseos_latest,ol9_appstream --max-changed-packages 100
```

Dry run with filtering:

```bash
./myrepo.sh --dry-run --name-filter '^(kernel|openssl)'
```

Full rebuild (purge + repopulate) without syncing yet:

```bash
./myrepo.sh --full-rebuild --no-sync
```

Manual repositories only (metadata refresh):

```bash
./myrepo.sh --repos ol9_edge --refresh-metadata
```

Sync only (no processing):

```bash
./myrepo.sh --sync-only
```

## Exit Status

0 = success / completed script path
>0 = failure during early validation or critical operation (cache build, dnf query, etc.)

## Requirements

- Oracle / RHEL compatible system with `dnf`
- `createrepo_c` (preferred) or fallback `createrepo`
- `rsync` (recommended for efficient syncing)
- Bash 4+

## Notes / Guarantees

- Does not attempt to “guess” missing packages for manual repos—silently skips downloads there unless RPM supplied locally.
- Will not place `repodata/` inside `getPackage`; ensures metadata resides at repository root.
- Protects against accidental creation of a naked `$LOCAL_REPO_PATH/getPackage` directory (warns if detected).
- Uses only enabled repositories for downloads; disabled repos are temporarily enabled per batch when needed.
- Recognises RPMs stored under non-NEVRA filenames (see below), so they are not re-downloaded on every run.

### Non-NEVRA Filenames (v2.4.22)

Most repositories publish RPMs as `name-version-release.arch.rpm`, and status detection matches on that
filename. Some third-party repositories instead serve their upstream artifact name — for example the GitHub
CLI repo publishes `gh_2.98.0_linux_amd64.rpm` rather than `gh-2.98.0-1.x86_64.rpm`. Filename matching never
succeeds for those, so the package was classified `NEW` on every run and re-downloaded indefinitely.

Two code paths now fall back to the RPM header instead of the filename:

- `get_package_status()` consults `index_noncanonical_rpms()`, which reads `%{NAME}`, `%{VERSION}`,
  `%{RELEASE}` and `%{ARCH}` from files whose name does not end in a known `.<arch>.rpm` suffix. The index is
  built once per repository per run, so the `rpm -qp` cost stays proportional to the handful of odd-named
  files rather than the whole repository.
- `cleanup_uninstalled_packages()` maps batch metadata back to file paths positionally (with a per-file
  fallback if the batch query returns fewer lines than inputs), so superseded copies of such packages are
  removed correctly.

No configuration is required; detection is automatic.

### Module Metadata Permissions (v2.4.23)

Module metadata (`modules.yaml`) files are rewritten via temp files created with `mktemp`, which default to
mode `600`. `filter_module_metadata_for_streams()`, `restore_preserved_module_metadata()`, and
`inject_module_metadata_into_repodata()` now `chmod 0644` the resulting file in `repodata/` after every write,
so it stays world-readable like the rest of the repodata (previously a `600` file could be silently skipped
by non-root remote sync, leaving air-gapped mirrors without modular stream data for packages such as nginx).

### Module Metadata Upstream Refresh (v2.4.24)

The preserve/restore pair above only ever carried forward whatever modulemd documents were already sitting in
`repodata/` from a previous run — it never learned about module builds that appeared later upstream. A package
NEVRA could then be downloaded (via `dnf download`) with no matching modulemd document, and DNF would refuse to
install it (`No available modular metadata for modular package ...`). `build_repo_cache()` now records, per
repo, the location of the `modules.yaml` DNF just synced into its own cache (`find_dnf_cache_module_metadata_file()`),
as a side effect of the repoquery it already runs against upstream. `update_repository_metadata()` consumes that
recorded path (`refresh_module_metadata_from_dnf_cache()`) to replace the preserved copy before filtering/injection,
so modular metadata stays aligned with whatever was actually downloaded. The discovery lives in the same place the
rest of the run already talks to upstream, rather than as a separate lookup bolted onto the metadata-update step.

### Out-of-Scope Repo Cache Preservation (v2.4.24)

Running with `--repos` used to unconditionally wipe every repository's per-package cache file when rebuilding
(`rm -f "$cache_dir"/*.cache`), even though only the filtered subset was rebuilt that run. Packages installed from
repos outside the `--repos`/`--exclude-repos` scope then had no cached repo association for the rest of that run,
forcing slow individual `dnf` fallback queries per package. The cache-clear step is now scoped to only the repos
being rebuilt, and repos outside that scope have their existing on-disk cache loaded into memory instead of being
discarded, avoiding the fallback entirely.

### Module Artifact Download Reporting (v2.4.25)

The package-sync summary (`New`/`Update`/`Exists`) only ever counted installed-package reconciliation, not the
module artifact RPMs `download_module_artifact_rpms()` fetches afterward to keep old modulemd artifact NEVRAs
resolvable. A run could print "0 new" and then, moments later, "Downloading 70 missing module artifact RPM(s)",
which reads as contradictory. The per-repo log line now states explicitly that this is a separate module
consistency step, and the final `Metadata update: N updated, ...` line appends a total artifact-RPM count when
any were fetched, so the two accounting paths are clearly distinguished instead of looking like one broken count.

### Module Artifact Negative Cache (v2.4.28)

Oracle's unsupported repos can publish module metadata that still references old artifact NEVRAs after the matching
RPM files have been pruned upstream. `myrepo.sh` still attempts to fetch every artifact listed in live modulemd,
because available artifacts are required for internally consistent modular repos. When DNF confirms a missing artifact
with `No package ... available`, the NEVRA is written to a per-repo negative cache under `SHARED_CACHE_PATH`:

```text
${SHARED_CACHE_PATH}/${repo_name}.${MODULE_ARTIFACT_NEGATIVE_CACHE_SUFFIX}
```

Each cache entry stores `NEVRA|last_checked_epoch`. Entries younger than `MODULE_ARTIFACT_NEGATIVE_CACHE_TTL`
(default: `604800`, 7 days) are skipped on later runs, preventing repeated warning floods and wasted DNF calls.
Expired entries are retried automatically, so an upstream re-publish or metadata correction self-heals. Transient
download failures are not cached; only confirmed unavailable artifacts enter this cache.

### Upgrade-Safe Cleanup (v2.4.29)

Cleanup previously matched the full installed NEVRA before package classification. Following a host
upgrade, it deleted the older mirrored RPM first, making the replacement appear as `NEW` instead of
`UPDATE` and leaving no previous copy if downloading failed.

With `CLEANUP_UNINSTALLED=1` (the default), cleanup now runs in two stages:

- **Before downloads:** remove RPMs only when their name + architecture are no longer installed.
  Retain different versions and epochs of installed packages so classification can still report `UPDATE`.
- **After downloads/local copies, before metadata generation:** prune non-installed versions only
  when an exact installed NEVRA exists in the same repository and passes `rpm -K --nosignature`.
  RPM header metadata, not filenames, identifies replacements, including noncanonical filenames.
  Digest checks run only for installed RPMs with superseded copies that need pruning.

In manual repositories, uninstalled-name cleanup remains disabled; the second stage compares RPM
epoch, version and release and removes older versions only when a newest same-name/architecture RPM
passes an integrity check. Unreadable manual RPM metadata or a failed comparison aborts cleanup.
Module artifacts remain protected in either kind of repository. `CLEANUP_KEEP_PACKAGES` can protect an
exact repository-specific RPM identity in both stages, for example
`CLEANUP_KEEP_PACKAGES=("custom_repo|example|0|1.0|1.el9|x86_64")`.

Failed downloads, corrupt replacements, and missing replacements skipped by filters or package limits
leave previous RPMs intact. All exact installed versions in normal repositories (including install-only
kernels), module-artifact NEVRAs and configured exceptions remain protected. Repository filters still
apply. Dry runs do not remove anything or assume a planned download succeeded.
`--no-cleanup-uninstalled` disables both stages. `--full-rebuild` remains an explicit destructive rebuild.
Failed or malformed installed-package queries abort cleanup rather than risk deleting needed RPMs.

This requires a second metadata scan of eligible repositories; only the post-download scan can safely
decide which replacements are actually present. Removal marks the repository changed so metadata is
regenerated before synchronization.

Isolated regression coverage (mocked DNF/RPM, no network or real repository changes):

```bash
bash tests/test_upgrade_cleanup.sh
```

### OS-Major Boundary Protection (v2.4.30)

Use `--os-major 9` or `--os-major 10` when OL9 and OL10 repositories coexist.
The equivalent configuration/environment variable is `REPO_OS_MAJOR`. This is an
opt-in safety boundary: omitting it preserves the legacy all-repository behavior.

- Versioned Oracle repositories must use the exact `ol9_*` or `ol10_*` prefix
   for the selected major; `--repos` cannot admit another Oracle major.
   Unversioned third-party repository IDs such as `code`, `gh-cli`, WezTerm COPR,
   `pgdg16` and Kubernetes remain eligible on both OL9 and OL10. Automatic
   package selection still mirrors only installed packages, not the whole repo.
   Eligibility is based on the repository ID, not `noarch` or an RPM release tag;
   it does not certify that a third-party package supports the selected OS.
- The common filter applies to cleanup, package selection, metadata updates,
   full rebuild and both local and remote synchronization. Both sync modes also
   honor `--exclude-repos`, including remote mapping entries.
- Normal processing requires the running Oracle Linux major to match the selected
   major, since package selection and pruning use installed RPMs. `--sync-only`
   may publish preserved repositories from another major; it does not maintain
   their package selection or fetch future updates.
- Shared caches are namespaced beneath `SHARED_CACHE_PATH/ol9` or `/ol10`.
- Paths containing an explicit conflicting `OL9`/`OL10` component (also names
   such as `ol9_repos`), or parent traversal, are rejected. Publication destinations
   must identify the selected major. All selected remote mappings are checked
   before the first transfer; mapping destinations may not cross the boundary.

For example, the existing OL9 remote mapping/target can be used with `--os-major 9`.
Before any OL10 publication, configure its own target root and mapping file; the
existing `D:/repo/OracleLinux/OL9` target is deliberately rejected for OL10. A local
OL10 preparation run can use `--no-sync` while publication is being configured.

```bash
./myrepo.sh --os-major 9 --no-sync
./myrepo.sh --os-major 10 --no-sync
./myrepo.sh --os-major 9 --sync-only
```

These are alternative workflows, not a sequence to run on one unchanged host.
Third-party repositories retain the existing installed-package workflow on each
major; review their upstream OS compatibility separately. Allowing a repository
for local maintenance does not add it to the remote sync mapping: with a mapping
file configured, only its active entries are published. Repositories intended only
for the golden-copy host can stay unmapped and remain outside the closed system.
The boundary does not certify package OS compatibility, inspect every RPM's release
tag, resolve filesystem symlink aliases, or create an independent OL9 update source.
Keep separate major-version publication mappings and do not point them at the same
physical destination. No live configuration is automatically changed by this release.

Isolated regression coverage (temporary repositories, mocked DNF/RPM/rsync):

```bash
bash tests/test_os_major_boundary.sh
bash tests/test_upgrade_cleanup.sh
```

### Portable Source Queries and Fail-Fast Publication (v2.4.31)

Released 2026-10-31.

- Installed-package queries now use the supported `repoid` field on both OL9
   and OL10. Installed `@System` markers enter the existing source resolver,
   avoiding literal unsupported `ui_from_repo` values or empty `from_repo` history.
- Recorded package-download failures and repository metadata-update failures
   return nonzero, preventing synchronization after an unsuccessful real build.
- Remote dry runs no longer create destination directories. Destination-creation
   failures and unsuccessful rsync transfers, including statuses 23 and 24, return
   nonzero after any configured retries so ordered command chains stop on failure.

Focused regression checks use isolated fixtures and mocked external commands:

```bash
bash tests/test_system_repo_filter.sh
bash tests/test_build_failure_status.sh
bash tests/test_os_major_boundary.sh
```

### Locally Installed Package Origins (v2.4.32)

Released 2026-11-01.

- Normalize leading `@` markers in installed-package origin values before
   repository selection. DNF can report locally installed RPMs as `@@commandline`.
- Treat `System`, `commandline` and `Invalid` as origin markers, not real
   repositories, so cache misses continue through the existing source fallback
   instead of silently excluding packages from a repository allowlist.
- Regression coverage includes `commandline`, `@commandline`, `@@commandline`
   and `@System`. This does not change cache-expiration policy or certify a
   subsequent mirror build/publication.

```bash
bash tests/test_system_repo_filter.sh
```

### Manual Repository Package Origin (v2.4.33)

Released 2026-11-01.

- An exact `name-version-release.arch.rpm` file in a configured and selected
   manual repository now determines the package origin before the vendor
   heuristic. Manual repositories have no upstream, so their packages must never
   be routed to a downloadable repository: libarrow-9.0.0-14.el9 exists only in
   `ol9_edge` while upstream EPEL carries a different release, and the vendor
   fallback alone misrouted it to `ol9_appstream`.
- Non-sync regression tests set `NO_SYNC=1` so the OS-major boundary guard is
   not tripped by the live configuration's remote sync target.

```bash
bash tests/test_system_repo_filter.sh
```

### Third-Party Repositories Across OS Majors (v2.4.34)

Released 2026-11-05.

- Restore unversioned third-party repository eligibility on both OL9 and OL10
   while retaining installed-package selection, explicit include/exclude filters,
   and the boundary between versioned Oracle repositories.
- Keep remote publication mapping-driven: locally maintained third-party repos
   are not automatically added to the closed-system sync configuration.
- Regression coverage verifies both majors, resolved `@System` package selection,
   rebuild behavior, path guards and mapped/unmapped synchronization.
- Validated with a successful native `mr10` build (`--os-major 10 --no-sync`):
   Code, WezTerm and GitHub CLI were active, with no download or metadata failures.

## Limitations (Known, Accepted)

- No signature verification of RPMs (assumes trusted environment); replacement RPM digest integrity is checked before pruning superseded copies.
- Metadata change detection for manual repos is timestamp-based (not content hashing).
- Parallel DNF download concurrency limited by DNF itself; `--parallel` mainly influences metadata compression workers.
- No built-in lock for multi-host concurrent writes to the same shared path.

## License

MIT License. See `LICENSE` file.

## Quality & Maintenance (Condensed History)

Implemented improvements (chronological highlights):

1. Batch formatting restored; core decomposed into focused functions.
2. Centralized logging with emoji + plain mode fallback (`--plain`).
3. Adaptive download fallback / regrow logic; counter clamps for safety.
4. Helper trio (manual repo ensure, epoch parsing, directory validation).
5. Performance indexing (O(1) lookups) and metadata update minimization.
6. Bash version guard + `safe_rm_rf` path confinement.
7. Version comparison tests for edge cases.
8. Self-test diagnostics (`--self-test`).
9. Namespaced test hooks `MYREPO_TEST_*` (legacy alias support).
10. JSON run summary (`--json-summary`).
11. Plain / no-emoji mode.
12. Tunables reference table & default config writer (`--write-default-config`).
13. Content-based status detection for RPMs published under non-NEVRA filenames (v2.4.22).
14. Module metadata files written to repodata now forced to `0644` to survive non-root remote sync (v2.4.23).
15. Module metadata refreshed from DNF's own upstream cache instead of only ever preserving a stale copy; out-of-scope repo caches no longer wiped by `--repos` runs (v2.4.24).
16. Module artifact download counts now reported separately from the package sync summary, instead of appearing to contradict a "0 new" result (v2.4.25).
17. `cleanup_uninstalled_packages()` and `download_module_artifact_rpms()` now share the same module-artifact NEVRA set, so cleanup no longer deletes RPMs kept only for module metadata consistency (previously they were removed and re-downloaded every single run) (v2.4.26).
18. `--repos`-scoped metadata updates are now gated on actual package changes (`CHANGED_REPOS`) or an explicit `--refresh-metadata`, instead of unconditionally rebuilding repodata for every named repo on every run (v2.4.26).
19. The run is now split into 4 explicit, banner-announced phases (Preparation, Package Synchronization, Repository Metadata Update, Shared/Remote Sync), each with its own summary; skipped phases still announce themselves with the skip reason (v2.4.26).
20. Fixed a `createrepo_c --update` failure ("Cannot open file ...-modules.yaml.zst") that could mark an otherwise-healthy repo as `Failed`: createrepo_c reads the *previous* repomd.xml and auto-copies forward any custom metadata record (like `modules`), so pre-emptively deleting the live module file before running createrepo_c made that copy-forward fail. The file is no longer deleted beforehand; the correct filtered content is still unconditionally re-injected afterward (v2.4.27).
21. `update_repository_metadata()` now captures and logs `createrepo_c`'s actual stderr on failure instead of discarding it, so future failures are diagnosable without re-running by hand (v2.4.27).
22. Confirmed-unavailable module artifact RPMs now use a per-repo negative cache with configurable TTL, so retired upstream module artifacts are retried periodically but not warned/retried every run (v2.4.28).
23. Cleanup now retains upgrade candidates until a verified replacement is available, preserving UPDATE classification and previous RPMs after failed or skipped downloads; module artifacts remain protected (v2.4.29).

Final decisions:

- Modular split explicitly declined to preserve single-file auditability & zero-install UX.
- Legacy comment cleanup performed; residual cosmetic notes intentionally retained for historical context.

Conventions: lifecycle function grouping; standardized emoji set (📘 ⚠️ ❌ ⏳ ✅) with ASCII tokens in plain mode; all future debugging hooks prefixed `MYREPO_TEST_`. Improvement journey concluded.

- **Error Handling Flexibility**: Provides configurable behavior to either halt immediately on critical download errors or continue running despite them (CONTINUE_ON_ERROR setting).
- **Repository Exclusions**: Allows excluding repositories that should not be included in the local/shared mirror.

## Architecture Overview

The script manages a repository structure within **LOCAL_REPO_PATH** (typically `/repo`) that contains:

### 1. **Internet-sourced repositories**

These are automatically managed repositories that mirror official internet repositories, but contain only packages that are installed on the local "golden copy" system. This dramatically reduces repository size compared to full upstream mirrors.

### 2. **Manual repositories** (MANUAL_REPOS)

These are additional repositories (e.g., `ol9_edge`) that:

- Are replicated and synchronized regardless of local installation status
- Allow for manual package deployment and custom repository management  
- Enable air-gapped environments to maintain custom package collections
- Can be manually populated with RPMs outside the script's automatic processing

An edge repository can be reserved for packages unavailable from standard
upstream or vendor repositories, or deliberately customized builds.
An upstream package with the same name and architecture is a candidate for
review, not proof that a customized edge build is equivalent. When the edge
package is newer, retain it until upstream catches up. This is a
repository-content policy; the script does not automatically classify or
remove cross-repository duplicates.

**Key concepts:**

- **LOCAL_REPO_PATH**: Base directory (`/repo`) containing the complete repository tree structure
- **MANUAL_REPOS**: Specific repository names within LOCAL_REPO_PATH that receive special manual management treatment
- **getPackage**: Subdirectory within each repository where RPM packages are stored

## Installation Requirements

Before running `myrepo.sh`, ensure the following requirements are met:

### System Requirements

- **Linux Distribution**: Red Hat-based distributions (RHEL, CentOS, Oracle Linux, etc.)
- **Package Manager**: DNF (Dandified YUM)
- **Tools**: `createrepo_c`, `rsync`, `bash` (version 4.0+)

### Automatic Privilege Detection

The script now **automatically detects** whether it's running as root or as a regular user and adapts accordingly:

**When running as regular user** (`./myrepo.sh`):

- **Automatic Sudo Usage**: The script automatically prefixes necessary commands with `sudo`
- **User runs script normally**: `./myrepo.sh` (without sudo)
- The script detects EUID≠0 and internally uses `sudo` when needed for operations like:
  - Running DNF commands (`sudo dnf download`, `sudo dnf list`, etc.)
  - Creating and updating repository metadata (`sudo createrepo_c`)
  - Writing to system directories and fixing permissions

**When running as root** (`sudo ./myrepo.sh`):

- **Direct Command Usage**: Script runs commands directly without `sudo`
- **User runs script as root**: `sudo ./myrepo.sh`
- The script detects EUID=0 and assumes it already has elevated privileges
- All operations run with the elevated permissions of the root session

**Configuration Override**: You can still override this behavior by setting `ELEVATE_COMMANDS=0` in `myrepo.cfg` to disable automatic sudo usage (advanced users only).

### Installation of Required Tools

```bash
# Install required packages (requires sudo)
sudo dnf install createrepo_c rsync dnf-utils
```

**Important**: If you don't have sudo access on your system, you cannot run this script as a regular user. The script requires sudo privileges when not running as root - it will automatically detect your privilege level and adapt accordingly.

## Configuration

### Using `myrepo.cfg`

The `myrepo.cfg` file provides a convenient way to configure `myrepo.sh` without modifying the script itself. All default configuration options are listed in the file, commented out. To customize the script:

1. **Open `myrepo.cfg`**:

   ```bash
   nano myrepo.cfg
   ```

2. **Uncomment and Modify Desired Options**:

   For example, to change the `DEBUG_LEVEL` to `3`:

   ```bash
   # Set verbosity level (0=critical, 1=important, 2=normal, 3=verbose)
   DEBUG_LEVEL=3
   ```

3. **Save and Close the File**.

### Configuration Options

```ini
# myrepo.cfg - Configuration file for myrepo.sh v2.4.0
# The default values are given below, commented out.
# To configure, uncomment the desired lines and change the values.

# Set the repository base path (directory containing both internet-sourced and manual repositories)
# LOCAL_REPO_PATH="/repo"

# Set the shared repository path
# SHARED_REPO_PATH="/mnt/hgfs/ForVMware/ol9_repos"

# Define manual repositories (individual repos within LOCAL_REPO_PATH, comma-separated)
# MANUAL_REPOS="ol9_edge"

# Define local RPM source directories (comma-separated list)
# LOCAL_RPM_SOURCES="/home/nemethy/rpmbuild/RPMS,/var/cache/dnf,/var/cache/yum,/tmp"

# Set verbosity level (0=critical, 1=important, 2=normal, 3=verbose)
# DEBUG_LEVEL=1

# Set maximum number of packages to process (0 = no limit)
# MAX_PACKAGES=0

# Set maximum number of changed packages to download (-1 = no limit, 0 = none)
# MAX_CHANGED_PACKAGES=-1

# Set the number of parallel processes (optimized default: 6)
# PARALLEL=6

# Enable dry run (1 = enabled, 0 = disabled)
# DRY_RUN=0

# Run full rebuild - removes all packages first (1 = enabled, 0 = disabled)
# FULL_REBUILD=0

# Define repositories that should be excluded from processing
# EXCLUDE_REPOS=""

# Cache validity in seconds (default: 14400 = 4 hours)
# CACHE_MAX_AGE=14400

# Shared cache directory path (default: /var/cache/myrepo)
# SHARED_CACHE_PATH="/var/cache/myrepo"

# Enable uninstalled-package cleanup and verified superseded-version pruning (1 = enabled, 0 = disabled)
# CLEANUP_UNINSTALLED=1

# Enable parallel compression for createrepo (1 = enabled, 0 = disabled)
# USE_PARALLEL_COMPRESSION=1

# Force refresh of DNF metadata cache (1 = enabled, 0 = disabled)
# REFRESH_METADATA=0

# Use serial DNF mode to prevent database lock contention (1 = enabled, 0 = disabled)
# DNF_SERIAL=0

# Automatic privilege detection (1 = auto-detect, 0 = never use sudo)
# ELEVATE_COMMANDS=1

# Progress update interval for download operations (in seconds, default: 30)
# PROGRESS_UPDATE_INTERVAL=30

# Timeout settings (in seconds)
# DNF_QUERY_TIMEOUT=60
# DNF_CACHE_TIMEOUT=120
# DNF_DOWNLOAD_TIMEOUT=1800
# SUDO_TEST_TIMEOUT=10

# (Legacy adaptive / load-balancing tuning variables removed; remaining performance-related variables above are sufficient.)

```

### Log Level Control

The logging system uses two concepts:

1. **Verbosity Level** (`DEBUG_LEVEL`): Controls how much output is shown
2. **Message Types**: Determine the display symbol and semantic meaning

#### Verbosity Levels

The `DEBUG_LEVEL` option controls the verbosity of log output (0–3):

- `0` (Critical): Only critical errors that prevent script execution
- `1` (Important): Warnings, key progress, success notifications
- `2` (Normal): Standard informational messages (default)
- `3` (Verbose): Detailed debugging information (absorbs former ultra‑verbose traces)

#### Message Types and Display Symbols

Messages are displayed with symbols that indicate their semantic meaning:

- `[E]` Error: Critical issues that may stop execution
- `[W]` Warning: Issues that need attention but don't stop execution  
- `[I]` Info: General informational messages
- `[D]` Debug: Detailed debugging information

#### Verbosity Configuration

To set the verbosity level, modify the `DEBUG_LEVEL` option in `myrepo.cfg`:

```bash
# Set verbosity level (0=critical, 1=important, 2=normal, 3=verbose)
DEBUG_LEVEL=2
```

You can also set it via command line using `--debug LEVEL`.

### Repository Exclusion Feature

Some repositories may contain packages installed on the golden-copy machine but are **not intended to be mirrored**. The `EXCLUDE_REPOS` setting ensures that these repositories are:

1. **Skipped during processing** (packages from these repositories will not be added to the local repo).
2. **Removed from the local repository path if already present**.

This feature is useful for temporary or special-purpose repositories, such as **Copr repositories**.

### Package Name Filtering Feature

The `--name-filter` option allows you to process only specific packages based on their name patterns, making the script more efficient for targeted operations. This feature applies regex pattern matching to package names during the installed package fetching phase.

#### Use Cases

- **Testing**: Process only specific packages to test repository functionality
- **Selective Mirroring**: Mirror only packages matching certain naming patterns (e.g., all `nodejs*` packages)
- **Debugging**: Isolate specific packages for troubleshooting
- **Performance**: Reduce processing time when only certain packages are needed

#### Filtering Examples

```bash
# Process only Firefox packages
./myrepo.sh --name-filter "firefox"

# Process all NodeJS-related packages
./myrepo.sh --name-filter "nodejs"

# Process packages starting with "lib" (using regex)
./myrepo.sh --name-filter "^lib"

# Combine with repository filtering for precise control
./myrepo.sh --repos ol9_appstream --name-filter "firefox|chrome"
```

#### Configuration File Support

You can also set the name filter in `myrepo.cfg`:

```bash
# Filter packages by name using regex pattern
NAME_FILTER="firefox"
```

#### Important Notes

- **Regex Support**: The pattern supports extended regular expressions (ERE)
- **Efficient Processing**: Filtering is applied at the DNF query level, not after fetching all packages
- **Graceful Handling**: If no packages match the filter, the script continues normally without errors
- **Case Sensitive**: Pattern matching is case-sensitive by default
- **Combines with Repository Filtering**: Works together with `--repos` for fine-grained control

### Priority of Settings

- **Command-Line Arguments**: Highest priority. They override both the configuration file and default values.
- **Configuration File (`myrepo.cfg`)**: Overrides default values in the script.
- **Default Values**: Used when neither command-line arguments nor configuration file settings are provided.

## Permissions and Directory Setup

### Directory Requirements

The script requires proper write access to all configured directory paths. Directory permissions are validated during startup to ensure proper operation.

#### Required Directories

1. **LOCAL_REPO_PATH** (Critical)
   - Main local repository directory
   - Must exist and be writable
   - All subdirectories must be writable
   - Validation includes practical write tests

2. **SHARED_REPO_PATH** (Warning if missing)
   - Shared/synchronization repository directory
   - Write access required for synchronization
   - Missing access generates warnings but doesn't stop execution

3. **SHARED_CACHE_PATH** (Auto-created)
   - Directory for shared cache files
   - Created automatically if missing
   - Must be writable for cache operations

#### Permission Validation

The script performs comprehensive permission validation during startup:

1. **Directory Existence Check**
   - Verifies all configured paths exist and are directories
   - Reports missing directories as errors (LOCAL_REPO_PATH) or warnings (others)

2. **Write Permission Check**
   - Tests basic write permissions using filesystem flags
   - Performs practical write tests by creating temporary files
   - Validates access to repository subdirectories (getPackage, repodata)

3. **Command Elevation vs Direct Mode**
   - `ELEVATE_COMMANDS=1` (Default): User runs script normally (`./myrepo.sh`), script uses `sudo` internally for elevated operations
   - `ELEVATE_COMMANDS=0` (Advanced): User runs entire script as root (`sudo ./myrepo.sh --no-elevate`), script assumes elevated privileges

4. **Error Handling**
   - LOCAL_REPO_PATH permission errors will cause script exit (critical)
   - SHARED_REPO_PATH permission errors generate warnings only (non-critical)
   - Subdirectory permission errors are reported with fix suggestions

#### Setting Up Permissions

**For Default Mode (ELEVATE_COMMANDS=1) - Recommended:**

```bash
# Simply ensure your user has sudo privileges
# The script will automatically use sudo for necessary operations
./myrepo.sh
```

**For Direct Mode (ELEVATE_COMMANDS=0) - Advanced:**

```bash
# Run the entire script as root
sudo ./myrepo.sh --no-elevate

# Or configure sudoers for passwordless sudo and run as root
echo "$(whoami) ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/myrepo-user
```

## Usage

### Prerequisites

**Important**: The script requires sudo privileges to run DNF operations and manage repository directories. You must have sudo access to run the script.

### Running `myrepo.sh`

You can customize and run the `myrepo.sh` script to handle your local repository:

```bash
./myrepo.sh [options]
```

##  CLI Options

| Option                      | Values   | Default                         | Description                                                                 |
| --------------------------- | -------- | ------------------------------- | --------------------------------------------------------------------------- |
| `--cache-max-age`           | *INT*    | `14400`                         | Cache validity in seconds (14400 = 4 hours).                                |
| `--shared-cache-path`       | *PATH*   | `/var/cache/myrepo`             | Shared cache directory path.                                                |
| `--cleanup-uninstalled`     | *(flag)* | *on*                            | Enable uninstalled-package cleanup and verified superseded-version pruning. |
| `--no-cleanup-uninstalled`  | *(flag)* | *off*                           | Disable both package cleanup stages.                                        |
| `--parallel-compression`    | *(flag)* | *on*                            | Enable parallel compression for createrepo.                                 |
| `--no-parallel-compression` | *(flag)* | *off*                           | Disable parallel compression for createrepo.                                |
| `--debug`                   | *0‒3*    | `1`                             | Verbosity level (0=critical, 1=important, 2=normal, 3=verbose).             |
| `--dry-run`                 | *(flag)* | *off*                           | Perform a dry run without making changes.                                   |
| `--exclude-repos`           | *CSV*    | *empty*                         | Comma-separated list of repos to exclude.                                   |
| `--full-rebuild`            | *(flag)* | *off*                           | Perform a full rebuild of the repository.                                   |
| `--local-repo-path`         | *PATH*   | `/repo`                         | Set local repository path.                                                  |
| `--manual-repos`            | *CSV*    | `ol9_edge`                      | Comma‑separated list of manual repositories.                                |
| `--max-packages`            | *INT*    | `0`                             | Limit total number of packages processed (0 = no limit).                    |
| `--max-new-packages`        | *INT*    | `-1`                            | Limit number of new packages to download (-1 = no limit, 0 = none).         |
| `--name-filter`             | *REGEX*  | *empty*                         | Filter packages by name using regex pattern.                                |
| `--parallel`                | *INT*    | `6`                             | Maximum concurrent download or processing jobs.                             |
| `--repos`                   | *CSV*    | *all enabled*                   | Comma-separated list of repositories to process.                            |
| `--shared-repo-path`        | *PATH*   | `/mnt/hgfs/ForVMware/ol9_repos` | Set shared repository path.                                                 |
| `--sync-only`               | *(flag)* | *off*                           | Skip download/cleanup; only run sync to shared repos.                       |
| `--no-sync`                 | *(flag)* | *off*                           | Skip synchronization to shared location entirely.                           |
| `--no-metadata-update`      | *(flag)* | *off*                           | Skip repository metadata updates (createrepo_c).                            |
| `--refresh-metadata`        | *(flag)* | *off*                           | Force refresh of DNF metadata cache and rebuild repo cache.                 |
| `--dnf-serial`              | *(flag)* | *off*                           | Use serial DNF mode to prevent database lock contention.                    |
| `-v, --verbose`             | *(flag)* | *off*                           | Set debug level to 2 (normal verbosity).                                    |
| `-h, --help`                | *(flag)* | *off*                           | Show help message and exit.                                                 |

### CLI Usage Examples

```bash
# Basic usage with debugging
./myrepo.sh --debug 2 --repos ol9_edge,ol9_appstream --local-repo-path /custom/repo

# Process only Firefox packages from ol9_appstream repository
./myrepo.sh --repos ol9_appstream --name-filter "firefox" --debug 2

# Process all NodeJS packages with dry-run to see what would happen
./myrepo.sh --name-filter "nodejs" --dry-run --debug 2

# Test with limited packages and show performance
./myrepo.sh --max-packages 50 --dry-run --debug 2

# Limit new package downloads to manage bandwidth/storage  
./myrepo.sh --max-new-packages 100 --debug 2

# Use shorter cache validity for frequently changing repositories
./myrepo.sh --cache-max-age 3600 --debug 2  # 1 hour cache

# Sync-only mode for fast rsync without package processing
./myrepo.sh --sync-only

# Skip synchronization (useful for testing or development)
./myrepo.sh --no-sync --name-filter "geos*"

# Skip metadata updates (useful for development/testing)
./myrepo.sh --no-metadata-update --no-sync --name-filter "geos*"

# Full rebuild with verbose debugging
./myrepo.sh --full-rebuild --debug 3

# Force metadata refresh before processing (clears cache)
./myrepo.sh --refresh-metadata --debug 2

# Serial DNF mode for systems with database locking issues
./myrepo.sh --dnf-serial --debug 2

# Process specific repositories with custom parallel settings and batch size
./myrepo.sh --repos ol9_appstream,ol9_baseos --parallel 4

# Use custom batch size for better performance on slower systems
./myrepo.sh --debug 2

# Use shared cache path and enable cleanup
./myrepo.sh --shared-cache-path /tmp/myrepo_cache --cleanup-uninstalled

# Disable cleanup and use custom cache settings
./myrepo.sh --no-cleanup-uninstalled --cache-max-age 7200

# Run with parallel compression enabled (default behavior)
./myrepo.sh --parallel-compression --debug 2

# Quick environment diagnostic producing JSON (no repository work)
./myrepo.sh --self-test

# Self-test then run normal operation (separate runs)
./myrepo.sh --self-test && ./myrepo.sh --debug 2 --repos ol9_appstream
```

### How It Works

The script implements a sophisticated workflow that efficiently manages local package repositories with intelligent metadata handling:

1. **Fetching Installed Packages**: Retrieves the list of installed packages from the system using DNF/YUM queries, with optional filtering by repository or package name patterns.

2. **Determining Package Status**: For each package, determines whether it's NEW (needs to be added), EXISTS (already present), UPDATE (newer version available), or should be skipped.

3. **Processing Packages**: Processes packages in optimized batches using adaptive performance tuning. Local packages are handled differently from remote packages to account for manual deployment scenarios.

4. **Cleaning Up**: Removes uninstalled names/architectures from normal repositories before downloads; prunes superseded versions after checking an installed replacement in normal repositories or the newest replacement in manual repositories. Module artifacts and configured exceptions remain protected.

5. **Dual-Tier Metadata Updates**:
   - **Regular Repositories**: Updates metadata only when packages are processed during the current run
   - **Manual Repositories**: Checks for manual changes (using configurable FAST/ACCURATE methods) and updates metadata accordingly, even if no packages were processed automatically

6. **Synchronization**: Uses rsync to efficiently synchronize the local repositories with shared storage, ensuring consistency across environments.

7. **Performance Optimization**: Continuously monitors and adjusts processing parameters (batch size, parallelism) based on real-time performance metrics to maximize throughput.

## Self-Test Mode (`--self-test`)

The `--self-test` flag performs a fast, side‑effect free diagnostic of the runtime environment and prints a single JSON object, then exits (0 on success, 2 on failure). This is ideal for CI health checks or pre‑flight validation before scheduling large runs.

Checks performed:

- Bash version (requires 4+)
- Presence of required commands (`dnf`, `rpm`, `createrepo_c` or fallback `createrepo`, `rsync`, core text utils)
- Basic `dnf repolist` query (verifies DNF operational)
- Writable status (with actual write probe) for `LOCAL_REPO_PATH` and `SHARED_CACHE_PATH`
- Sudo capability detection (`root`, `sudo-nopass`, `sudo-pass`, or `no-sudo`)

Sample output (pretty-printed for readability):

```json
{
   "version": "2.4.0",
   "ok": 1,
   "bash_ok": 1,
   "dnf_query_ok": 1,
   "sudo_mode": "sudo-nopass",
   "commands": [
      { "name": "dnf", "present": 1 },
      { "name": "rpm", "present": 1 }
   ],
   "paths": [
      { "path": "/repo", "exists": 1, "writable": 1 },
      { "path": "/var/cache/myrepo", "exists": 1, "writable": 1 }
   ],
   "failures": []
}
```

Failure entries (e.g. `missing_command:dnf`, `not_writable:/repo`, `dnf_query_failed`) appear in the `failures` array and set `ok` to 0. Exit status is 2 when any failures are present.

Typical CI usage:

```bash
if ./myrepo.sh --self-test > selftest.json; then
   echo "Environment OK";
else
   echo "Environment NOT OK"; cat selftest.json; exit 1;
fi
```

## JSON Run Summary (`--json-summary`)

The `--json-summary` flag emits a machine‑readable aggregate of the run at normal completion. This allows automation or CI to parse results without scraping colored table output.

Behavior:

- On success or failure (post-processing path), a single JSON object is produced.
- Default target: `LOG_DIR/myrepo-summary.json` (if `LOG_DIR` is writable). If file creation fails, JSON is written to stdout.
- Includes per‑repository counts, list of repos whose contents changed, failed downloads, and unknown packages (those whose source repo could not be determined).

Schema (keys always present; arrays may be empty):

```json
{
   "version": "2.4.0",
   "duration_sec": 135,
   "repos": [
      { "name": "ol9_appstream", "new": 2, "updated": 1, "exists": 173 },
      { "name": "ol9_baseos_latest", "new": 0, "updated": 0, "exists": 220 }
   ],
   "changed_repos": ["ol9_appstream"],
   "failed": [
      { "pkg": "foo-1.2.3-1.x86_64", "repo": "ol9_appstream", "reason": "dnf download timeout" }
   ],
   "unknown": [
      { "pkg": "custompkg-0.1-1.x86_64", "source": "(none)", "reason": "not in enabled repos" }
   ]
}
```

Notes:

- `repos` entries appear only for repositories encountered during classification (counts default to 0 where unset).
- `changed_repos` is derived from the internal change tracking used for selective metadata updates.
- `failed` lists only packages whose downloads definitively failed after all retries.
- `unknown` mirrors the human-readable unknown package report.
- Duration covers the whole script wall time from process start until emission.

Example dry run usage capturing stdout fallback:

```bash
./myrepo.sh --dry-run --max-packages 0 --json-summary > summary.json
jq '.changed_repos' summary.json
```

Automation idea (fail build if any downloads failed):

```bash
./myrepo.sh --json-summary || true
summary_file="${LOG_DIR%/}/myrepo-summary.json"
[[ -f $summary_file ]] || summary_file=<(./myrepo.sh --dry-run --json-summary)
fails=$(jq '.failed | length' "$summary_file")
if (( fails > 0 )); then echo "Run had $fails failed downloads"; exit 1; fi
```

Combine with `--self-test` in CI:

```bash
./myrepo.sh --self-test > env.json && ./myrepo.sh --json-summary
```

## Tips

- **Dry Run Mode**: Use the `--dry-run` option to simulate the script's actions without making any changes.
- **Debugging**: Increase the `DEBUG_LEVEL` to get more detailed output, which can help in troubleshooting.
- **Verbosity Control**: Adjust the `DEBUG_LEVEL` to control how much output is shown (0=critical, 1=important, 2=normal, 3=verbose).
- **Repository Exclusion**: Ensure that unwanted repositories are listed in `EXCLUDE_REPOS` to prevent unnecessary replication.
- **Efficient Filtering**: Use `--name-filter` combined with `--repos` for precise control over package processing and improved performance.
- **Testing Filters**: Always test new name filter patterns with `--dry-run` first to verify they match the expected packages.
- **Performance**: The script uses fixed optimal settings (batch size: 50, parallel: 6) for best performance.
- **Sync-Only Mode**: Use `--sync-only` for fast repository synchronization when no package processing is needed.
- **Skip Sync Mode**: Use `--no-sync` for development and testing scenarios where you want to process packages but skip the time-consuming synchronization step.
- **Skip Metadata Updates**: Use `--no-metadata-update` for development and testing scenarios where you want to skip repository metadata creation (createrepo_c) for faster execution.
- **Combined Development Mode**: Use `--no-sync --no-metadata-update` for maximum speed during development and testing.
- **Metadata Refresh**: Use `--refresh-metadata` when DNF cache issues are suspected or after repository configuration changes.
- **Cache Management**: The shared cache at `/var/cache/myrepo` provides optimal performance for both root and user executions.

## License Details

This project is licensed under the MIT License. See the [LICENSE](LICENSE) file for details.

## Contributing

Feel free to submit issues or pull requests to improve the functionality or performance of the scripts.

## Conclusion

The `repo-handler` script provides a comprehensive solution for managing local package repositories in isolated environments. Version 2.3.10 significantly improves package version comparison logic with RPM-native version comparison and enhanced status detection, ensuring accurate handling of complex multi-repository scenarios where manual repositories may contain newer versions than official ones. This builds on v2.3.8's `--no-metadata-update` option for enhanced development workflows and v2.3.7's performance optimizations.

The combination of configuration file support, extensive command-line options, performance optimization, accurate version comparison, and flexible synchronization and metadata controls (including `--no-sync` and `--no-metadata-update`) makes it suitable for a wide range of use cases, from simple package mirroring to complex multi-repository environments with both automated and manual package management workflows.
