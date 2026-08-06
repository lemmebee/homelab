#!/usr/bin/env bash
# Back up each app's data to a backups/ dir next to that app's source.
#
# What gets archived is read from the containers themselves: every read-write
# mount a container has (named volume or bind mount) is data the app owns, so
# there is no per-app source list to keep in sync here. Read-only mounts are
# skipped, they are inputs, not state.
#
# Each app is stopped for the few seconds its archive takes, so SQLite files
# are never copied mid-write, then started again. Apps that were already
# stopped stay stopped.
#
# Needs root: named-volume data lives under /var/lib/docker/volumes.
# Runs weekly under systemd, see homelab-backup.timer and `make backup-install`.
set -euo pipefail

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
SRC="$(dirname "$REPO")"   # where the app source repos sit, siblings of this one
KEEP=7                     # archives kept per app, one per week

# Which apps have data, and which directory owns their backups/ dir.
# App source lives in a sibling repo, so backups sit next to it. adguard is the
# exception: it is a pulled image with no source repo, so this repo is its home.
# Apps missing from this list hold no state.
APPS=(
  "adguard:$REPO"
  "blob:$SRC/blob"
  "entrypoint:$SRC/entrypoint-v2"
  "kashkul:$SRC/kashkul"
  "ouioui:$SRC/ouioui"
  "tldraw:$SRC/tldraw"
)

[ "$(id -u)" = 0 ] || { echo "must run as root (docker volume data is root-owned): sudo $0" >&2; exit 1; }

# Apps this script has stopped and not started again yet. A run killed midway
# would otherwise leave one down until someone noticed, and for adguard that
# means no DNS for the whole house, so the trap below restarts them whatever
# happens.
STOPPED=()

# Half-built archive of the app being worked on right now.
TMPFILES=()

restart_stopped() {
  local app rc=0
  [ "${#STOPPED[@]}" -gt 0 ] || return 0
  for app in "${STOPPED[@]}"; do
    if ! docker start "$app" >/dev/null; then
      echo "  WARNING: $app is still stopped, start it by hand" >&2
      rc=1
    fi
  done
  STOPPED=()
  return $rc
}

cleanup() {
  [ "${#TMPFILES[@]}" -gt 0 ] && rm -f "${TMPFILES[@]}"
  TMPFILES=()
  restart_stopped
}

trap 'cleanup' EXIT
trap 'echo "interrupted, restarting apps" >&2; cleanup; exit 130' INT TERM

# Host paths of the container's read-write mounts, one "source<TAB>destination"
# line each. The destination is what names the archive's top-level dirs.
rw_mounts() {
  docker inspect -f '{{range .Mounts}}{{if .RW}}{{.Source}}	{{.Destination}}
{{end}}{{end}}' "$1"
}

# Turn a container path into an archive top-level dir: /app/src/content -> app_src_content
label_for() {
  local dst=${1#/}
  echo "${dst//\//_}"
}

archive() {
  local app=$1 dir=$2 stamp=$3
  local out="$dir/$app-$stamp.tar.gz"
  local tmp="$dir/.$app-$stamp.tar" gz="$dir/.$app-$stamp.tar.gz"
  local first=1 src dst label

  # Both work files are hidden and carry the app prefix, so nothing half-built
  # can ever match the glob prune and restore use.
  TMPFILES=("$tmp" "$gz")

  # Every failure is checked by hand: this runs inside `backup_app ... || rc=$?`,
  # which switches errexit off for everything nested under it, so a failing tar
  # would otherwise sail through and leave prune deleting good archives to make
  # room for a broken one.
  while IFS=$'\t' read -r src dst; do
    [ -n "$src" ] || continue
    label=$(label_for "$dst")
    # -c for the first mount, -r to append the rest into the same archive.
    # --transform re-roots each mount's "." under its own label dir.
    if ! tar "$([ $first = 1 ] && echo -cf || echo -rf)" "$tmp" \
      --transform="s,^\\.,$label," -C "$src" .; then
      echo "  tar failed on $src" >&2
      rm -f "$tmp"
      return 1
    fi
    first=0
  done < <(rw_mounts "$app")

  [ $first = 0 ] || { echo "  no read-write mounts, nothing to back up"; return 0; }

  if ! gzip -c "$tmp" >"$gz"; then
    echo "  gzip failed, archive not written" >&2
    return 1
  fi
  rm -f "$tmp"
  chown --reference="$dir" "$gz"

  # Rename last. A file under the real name is therefore always a complete
  # archive: a run killed during tar or gzip leaves only hidden work files,
  # never a truncated .tar.gz that prune would count as a good backup.
  mv "$gz" "$out"
  TMPFILES=()
  echo "  $out ($(du -h "$out" | cut -f1))"
}

# Keep the newest $KEEP archives, drop older ones. Names are
# <app>-YYYYmmdd-HHMMSS.tar.gz, so a reverse name sort is newest first.
prune() {
  local app=$1 dir=$2 all old
  # A glob rather than `ls`, so no filename ever goes through a text pipe.
  # Globs sort ascending, so the oldest are the ones the newest $KEEP leave over.
  shopt -s nullglob
  all=("$dir/$app-"*.tar.gz)
  shopt -u nullglob
  [ "${#all[@]}" -gt "$KEEP" ] || return 0
  old=("${all[@]:0:${#all[@]} - KEEP}")
  rm -f "${old[@]}"
  echo "  pruned ${#old[@]} archive(s) past the last $KEEP"
}

backup_app() {
  local app=$1 root=$2 dir running rc=0
  dir="$root/backups"

  docker inspect "$app" >/dev/null 2>&1 || { echo "$app: no such container, skipped"; return 1; }
  echo "$app:"

  mkdir -p "$dir"
  # Self-ignoring, so archives never show up in the app repo's git status even
  # if the repo's own .gitignore does not mention backups/.
  printf '*\n' >"$dir/.gitignore"
  chown --reference="$root" "$dir" "$dir/.gitignore"
  # Work files an earlier run was killed too abruptly to clean up itself.
  # Only ever matches this app's hidden .tar/.tar.gz, never .gitignore.
  rm -f "$dir/.$app-"*

  running=$(docker inspect -f '{{.State.Running}}' "$app")
  if [ "$running" = true ]; then
    if ! docker stop -t 30 "$app" >/dev/null; then
      echo "  could not stop, backed up nothing" >&2
      return 1
    fi
    STOPPED+=("$app")
  fi

  archive "$app" "$dir" "$(date +%Y%m%d-%H%M%S)" || rc=$?

  # Restart before anything else can fail, and let the trap deal with it if
  # this run is killed between the stop above and here.
  if [ "$running" = true ]; then restart_stopped || rc=1; fi
  if [ $rc = 0 ]; then prune "$app" "$dir"; fi
  return $rc
}

failed=()
for entry in "${APPS[@]}"; do
  backup_app "${entry%%:*}" "${entry#*:}" || failed+=("${entry%%:*}")
done

[ "${#failed[@]}" = 0 ] || { echo "failed: ${failed[*]}" >&2; exit 1; }
echo "all apps backed up"
