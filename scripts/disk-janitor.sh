#!/bin/bash
# Disk janitor v3: reclaim regenerable artifacts, including out-of-tree targets.
# - Scans deeper than v2 and covers relocated target dirs (.targets, builds, ~/.cargo/target)
# - Removes build dirs idle >=24h (>=5min when free <25G; anything not written this minute
#   when free <10G)
# - Re-injects shared cargo target-dir into fresh clones
# - Cleans /tmp scratch, checkpoints opencode WAL
# Never touches source files, ~/data, models, or a dir being written to.
LOG="${JANITOR_LOG:-${XDG_CACHE_HOME:-$HOME/.cache}/janitor.log}"
SHARED_TARGET="${JANITOR_SHARED_TARGET:-${XDG_CACHE_HOME:-$HOME/.cache}/cargo-target}"
ROOTS="${JANITOR_ROOTS:-$HOME/dev/src $HOME/dev/.targets $HOME/builds $HOME/.cargo/target}"

{
echo "=== janitor v3 run $(date) ==="
free_g=$(df -BG --output=avail / | tail -1 | tr -dc '0-9')
echo "free before: ${free_g}G"
if   [ "$free_g" -lt 10 ]; then idle="1 minute ago";   mode="EMERGENCY"
elif [ "$free_g" -lt 25 ]; then idle="5 minutes ago";  mode="pressured"
else                           idle="24 hours ago";   mode="normal"
fi
echo "mode: $mode (idle threshold: $idle)"

# Only ever removes: cargo `target` dirs, Lean `.lake` dirs, and *evidence-backed*
# build output dirs (CACHEDIR.TAG or CMakeCache.txt present, or nested under target/).
# Never touches anything inside node_modules/ or a vendored dependency tree —
# those contain real source files that happen to live in a dir called "build".
is_artifact_dir() {
  local t="$1"
  case "$t" in
    */node_modules/*|*/vendor/*|*/.git/*) return 1 ;;
  esac
  case "$(basename "$t")" in
    .lake) return 0 ;;
    target) return 0 ;;
    build)
      [ -f "$t/CACHEDIR.TAG" ] || [ -f "$t/CMakeCache.txt" ] && return 0
      case "$t" in */target/*) return 0 ;; esac
      return 1 ;;
  esac
  return 1
}

sweep() { # $1 = search root
  local root="$1"
  [ -d "$root" ] || return 0
  while IFS= read -r t; do
    is_artifact_dir "$t" || continue
    local recent sz
    recent=$(find "$t" -type f -newermt "$idle" 2>/dev/null | wc -l)
    if [ "$recent" -eq 0 ]; then
      sz=$(du -sh "$t" 2>/dev/null | cut -f1)
      rm -rf "$t" && echo "removed idle ($sz): $t"
    fi
  done < <(find "$root" -maxdepth 9 -type d \( -name target -o -name build -o -name .lake \) -prune 2>/dev/null)
}

for r in $ROOTS; do sweep "$r"; done

# Cargo incremental caches inside the shared target: regenerable,
# grow unbounded (26G observed), and never match the artifact sweep
# (they live inside cargo-target/, not a dir named `target`).
for inc in "$SHARED_TARGET/debug/incremental" "$SHARED_TARGET/release/incremental"; do
  [ -d "$inc" ] || continue
  recent=$(find "$inc" -type f -newermt "$idle" 2>/dev/null | wc -l)
  if [ "$recent" -eq 0 ]; then
    sz=$(du -sh "$inc" 2>/dev/null | cut -f1)
    rm -rf "$inc" && echo "removed idle incremental ($sz): $inc"
  fi
done

# graduated cap: when the shared target exceeds 150G, prune PER-CRATE
# incremental dirs idle >6h even while the target overall stays hot —
# the estate fleet rebuilds through one shared target continuously and
# the old whole-dir idle gate never fired (165G observed 2026-12-14).
sz_kb=$(du -sk "$SHARED_TARGET" 2>/dev/null | cut -f1)
if [ "${sz_kb:-0}" -gt 157286400 ]; then
  for crate in "$SHARED_TARGET"/debug/incremental/*/ "$SHARED_TARGET"/release/incremental/*/; do
    [ -d "$crate" ] || continue
    recent=$(find "$crate" -type f -newermt '6 hours ago' 2>/dev/null | wc -l)
    [ "$recent" -eq 0 ] || continue
    sz=$(du -sh "$crate" 2>/dev/null | cut -f1)
    rm -rf "$crate" && echo "pruned cold per-crate incremental ($sz): $crate"
  done
fi

# Out-of-tree target roots. Some loops run cargo with --target-dir pointing at
# $HOME/dev/.targets/<name> (and ~/.cache/<name>-target). Those dirs are not
# named `target`, so the sweep above never matches them — a 183G loop dir
# filled the disk on 2026-11-21. Treat each top-level child as an artifact
# root: remove it when untouched for the tiered idle window, or when it is
# huge (>40G) and cold (>6h). Never remove a root some process still
# references, and never touch .targets/logs.
prune_idle_subdir() { # $1 = subdir, $2 = optional companion dir (removed together)
  local s="$1" extra="$2" recent sz
  [ -d "$s" ] || return 0
  recent=$(find "$s" -type f -newermt "$idle" 2>/dev/null | wc -l)
  [ "$recent" -eq 0 ] || return 0
  sz=$(du -sh "$s" 2>/dev/null | cut -f1)
  rm -rf "$s"
  [ -n "$extra" ] && [ -d "$extra" ] && rm -rf "$extra"
  echo "pruned in-use root subdir ($sz): $s"
}

prune_cold_build_hashes() { # $1 = debug/build dir of an in-use root
  # Hourly rebuild loops (clawdius-maint-loop, interval 3600) keep their
  # root "in use" forever, so the whole-dir idle prunes above never fire
  # while every rebuild piles a fresh ~0.6-3G hash dir into debug/build
  # (86G observed across 3 roots, 2026-11-26). Only the NEWEST hash dir
  # per package can be referenced by the current build; older hashes are
  # dead weight (most were already husked to empty dirs). Keep newest,
  # drop the rest. debug/.fingerprint is pair-pruned separately and its
  # absence makes cargo re-run build.rs cleanly, not error.
  local bb="$1" pkg h newest newest_t t recent sz
  [ -d "$bb" ] || return 0
  while IFS= read -r pkg; do
    recent=$(find "$pkg" -maxdepth 3 -type f -newermt '24 hours ago' 2>/dev/null | wc -l)
    if [ "$recent" -eq 0 ]; then
      sz=$(du -sh "$pkg" 2>/dev/null | cut -f1)
      rm -rf "$pkg" && echo "pruned cold build-script pkg ($sz): $pkg"
      continue
    fi
    # hot pkg: keep only the newest hash child (the current build's)
    newest=""; newest_t=0
    while IFS= read -r h; do
      t=$(stat -c %Y "$h" 2>/dev/null) || continue
      [ "$t" -gt "$newest_t" ] && { newest_t=$t; newest=$h; }
    done < <(find "$pkg" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
    [ -n "$newest" ] || continue
    while IFS= read -r h; do
      [ "$h" = "$newest" ] && continue
      sz=$(du -sh "$h" 2>/dev/null | cut -f1)
      rm -rf "$h" && echo "pruned stale build hash ($sz): $h"
    done < <(find "$pkg" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
  done < <(find "$bb" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
}

sweep_target_root() {
  local d="$1" sz_kb recent idle6
  [ -d "$d" ] || return 0
  if pgrep -f "$d/" >/dev/null 2>&1; then
    # A root hosting a deployed binary never goes fully idle (the running
    # process holds it "in use") — clawdius-acp grew to 91G this way. Prune
    # only the regenerable build-script/incremental subdirs when THEY are
    # idle; binaries, deps and rlibs stay untouched.
    for sub in debug/incremental release/incremental; do
      prune_idle_subdir "$d/$sub"
    done
    # build-script outputs and their fingerprints go together: removing both
    # forces cargo to re-run build.rs cleanly instead of erroring on a
    # stale fingerprint
    if [ -d "$d/debug/build" ] && [ -d "$d/debug/.fingerprint" ]; then
      prune_idle_subdir "$d/debug/build" "$d/debug/.fingerprint"
    fi
    # per-hash cold prune (see prune_cold_build_hashes): the whole-dir
    # prunes above never fire on a loop that rebuilds every hour
    prune_cold_build_hashes "$d/debug/build"
    return 0
  fi
  sz_kb=$(du -sk "$d" 2>/dev/null | cut -f1)
  recent=$(find "$d" -type f -newermt "$idle" 2>/dev/null | wc -l)
  if [ "$recent" -eq 0 ]; then
    rm -rf "$d" && echo "removed idle target root ($((sz_kb/1024))M): $d"
    return 0
  fi
  if [ "${sz_kb:-0}" -gt 41943040 ]; then
    idle6=$(find "$d" -type f -newermt '6 hours ago' 2>/dev/null | wc -l)
    if [ "$idle6" -eq 0 ]; then
      rm -rf "$d" && echo "capped cold target root (was $((sz_kb/1048576))G, idle >6h): $d"
    fi
  fi
}

for d in "$HOME/dev/.targets"/*/; do
  [ -d "$d" ] || continue
  case "$(basename "$d")" in logs) continue ;; esac
  sweep_target_root "${d%/}"
done

# same for ~/.cache/<name>-target variants (cargo-target-gui, cargo-target-196,
# zz-camp-target, ...) — the shared cargo-target keeps its own 100G cap below
for d in "$HOME/.cache"/*target*/; do
  [ -d "$d" ] || continue
  case "${d%/}" in "$SHARED_TARGET") continue ;; esac
  sweep_target_root "${d%/}"
done

# idle node_modules (>14 days untouched) - regenerable via the project's package manager
while IFS= read -r nm; do
  [ "$(find "$nm" -type f -newermt '14 days ago' 2>/dev/null | wc -l)" -eq 0 ] && \
    { sz=$(du -sh "$nm" 2>/dev/null | cut -f1); rm -rf "$nm" && echo "removed stale node_modules ($sz): $nm"; }
done < <(find "$HOME/dev" -maxdepth 8 -type d -name node_modules -prune 2>/dev/null)

# re-inject shared target-dir into cargo workspaces that don't have one.
fixed=0
# Word splitting is intentional here: dev checkout trees contain no spaces,
# and the Cargo.toml discovery is bounded to maxdepth 4.
# shellcheck disable=SC2044
for cm in $(find "$HOME/dev/src" -maxdepth 4 -name Cargo.toml 2>/dev/null); do
  d=$(dirname "$cm"); cfg="$d/.cargo/config.toml"
  # only a real key line counts: comments that merely mention target-dir
  # (e.g. fresco's "intentionally NOT set" note) defeated the old grep and
  # let a 60G in-repo target grow (2026-11-30)
  grep -q "^[[:space:]]*target-dir" "$cfg" 2>/dev/null && continue
  mkdir -p "$d/.cargo"
  printf '[build]\ntarget-dir = "%s"\n' "$SHARED_TARGET" > "$cfg" && fixed=$((fixed+1))
  # the absolute path is machine-specific — keep it out of git locally
  # (.git/info/exclude is invisible to CI and survives `git add -A`)
  repo=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null)
  if [ -n "$repo" ]; then
    ex="$repo/.git/info/exclude"
    grep -qxF ".cargo/config.toml" "$ex" 2>/dev/null || echo ".cargo/config.toml" >> "$ex"
  fi
done
echo "target-dir injected into $fixed repos"

# /tmp hygiene
find /tmp/opencode -maxdepth 1 -mindepth 1 -mtime +1 -exec rm -rf {} \; 2>/dev/null
find /tmp -maxdepth 1 -mindepth 1 -mtime +3 -exec rm -rf {} \; 2>/dev/null

# tmpfs guard: agents relocate cargo targets into /tmp/opencode/*-target.
# The tmpfs is 16G — an 11G target nearly filled it (2026-11-12). Fleet rule:
# heavy builds never live in /tmp. Reap relocated target dirs idle >1h.
find /tmp/opencode -maxdepth 1 -type d -name "*-target" -mmin +60 -exec rm -rf {} \; 2>/dev/null

# same guard for relocated targets in ~/.cache (zz-camp-target etc.) —
# the sweep above only matches dirs named exactly "target"
find "${XDG_CACHE_HOME:-$HOME/.cache}" -maxdepth 1 -type d -name "*-target" ! -name "cargo-target" -mmin +60 -exec rm -rf {} \; 2>/dev/null

# tmpfs guard #2: big agent scratch in /tmp/opencode that isn't a build dir.
# 14G of downloaded Sentinel-1 SAFE archives sat there 9h and took the 16G
# tmpfs to 97% (2026-11-21) — fleet rule says heavy data never lives in /tmp.
# Reap any /tmp/opencode child >2G with nothing written in 60min; when the
# tmpfs itself is nearly full (<2G free), reap anything idle >5min.
tmpfs_free_mb=$(df -BM --output=avail /tmp 2>/dev/null | tail -1 | tr -dc '0-9')
idle_scratch_min=60
[ "${tmpfs_free_mb:-99999}" -lt 2048 ] && idle_scratch_min=5
for child in /tmp/opencode/*; do
  [ -d "$child" ] || continue
  recent=$(find "$child" -type f -mmin "-$idle_scratch_min" 2>/dev/null | wc -l)
  [ "$recent" -eq 0 ] || continue
  sz_kb=$(du -sk "$child" 2>/dev/null | cut -f1)
  if [ "${sz_kb:-0}" -gt 2097152 ] || [ "$idle_scratch_min" -eq 5 ]; then
    rm -rf "$child" && echo "reaped tmpfs scratch (${sz_kb}K, idle >${idle_scratch_min}min): $child"
  fi
done

# opencode WAL guard
wal="${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db-wal"
if [ -f "$wal" ]; then
  walsz=$(stat -c %s "$wal" 2>/dev/null || echo 0)
  if [ "$walsz" -gt 2000000000 ]; then
    sqlite3 "${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db" "PRAGMA busy_timeout=30000; PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null 2>&1
    echo "wal checkpointed (was $((walsz/1000000))MB)"
  fi
fi

# 7. shared target cap: past ~100G it's mostly cold artifacts — a rebuild is
#    cheaper than the disk it holds. Only when fully idle for 6h+.
if [ -d "$SHARED_TARGET" ]; then
  cap_kb=$(du -sk "$SHARED_TARGET" 2>/dev/null | cut -f1)
  recent=$(find "$SHARED_TARGET" -type f -newermt '6 hours ago' 2>/dev/null | wc -l)
  if [ "${cap_kb:-0}" -gt 104857600 ] && [ "$recent" -eq 0 ]; then
    rm -rf "$SHARED_TARGET" && echo "capped shared target (was $((cap_kb/1048576))G, idle >6h)"
  fi
fi

# priority hygiene: agent-spawned builds historically inherit nice -4 from
# legacy terminal sessions and out-compete the desktop. Raise any nice<0
# build/agent process to 0 (raising nice is unprivileged). The deliberate
# compositor/terminal tweak (-12 kwin / -6 plasma) is left untouched.
# Batch compute spawned at nice 0 (rustc/cargo/cbmc from agent fleets) gets
# pushed to 19, and the opencode fleet itself to 5, so interactive work
# keeps absolute priority even between janitor sweeps (2026-12-13).
# catch-all: ANY user process at nice <= 0 (whatever its name — the old
# name-list approach whack-a-moled: queue_duel, miri, sccache, absence_check
# all slipped through) gets demoted to 19. Desktop processes are excluded.
# opencode fleet separately: -> 5 (agents stay above batch, below desktop).
for p in $(ps -eo uid,nice,pid,comm | awk '$1 == 1000 && $2 <= 0 && $4 !~ /^(kwin_wayland|kwin_wayland_wr|plasmashell|Xwayland|Xorg|systemd|ksplash)$/ {print $3}'); do
  renice -n 19 -p "$p" >/dev/null 2>&1 && echo "reniced $(ps -o comm= -p "$p" 2>/dev/null) (pid $p) -> 19"
done
for p in $(pgrep -x opencode); do
  n=$(ps -o nice= -p "$p" 2>/dev/null | tr -d ' ')
  [ "${n:-9}" -lt 5 ] && renice -n 5 -p "$p" >/dev/null 2>&1 && echo "reniced opencode (pid $p) -> 5"
done
for p in $(pgrep -x opencode); do
  n=$(ps -o nice= -p "$p" 2>/dev/null | tr -d ' ')
  [ "${n:-1}" -le 0 ] && renice -n 5 -p "$p" >/dev/null 2>&1 && echo "reniced opencode (pid $p) -> 5"
done

# lean enforcement: Lean/lake/elan processes are FORBIDDEN on this
# workstation (2026-12-15) — Lean work offloads to hosting01 (nix develop
# + lake) or runs elsewhere; interactive builds here filled the disk and
# saturated the CPU repeatedly. Kill on sight.
for p in $(pgrep -x lean 2>/dev/null; pgrep -x lake 2>/dev/null); do
  kill -9 "$p" 2>/dev/null && echo "killed Lean process (pid $p)"
done

# orphan reaper: stopped processes whose parent died hold tens of GB in
# swap (observed: benchmark workers frozen 4 days, ~30G). Reap T-state
# processes older than 24h whose parent is init/systemd (reparented = the
# driver that owned them is gone). Deliberate SIGSTOPs with a living
# parent are never touched.
for pid in $(ps -eo pid,stat,comm | awk '$2 ~ /^T/ {print $1}'); do
  et=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ') || continue
  pp=$(awk '{print $4}' /proc/"$pid"/stat 2>/dev/null)
  [ "${et:-0}" -gt 86400 ] || continue
  [ "$pp" = "1" ] || [ "$pp" = "693" ] || continue
  n=$(ps -o comm= -p "$pid" 2>/dev/null)
  kill -9 "$pid" 2>/dev/null && echo "reaped orphan ($n, pid $pid, ${et}s stopped)"
done

echo "=== after ==="
df -h / | tail -1
} >> "$LOG" 2>&1
