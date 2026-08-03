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
# Apps missing from this list hold no state (entrypoint is a static build).
APPS=(
  "adguard:$REPO"
  "blob:$SRC/blob"
  "kashkul:$SRC/kashkul"
  "ouioui:$SRC/ouioui"
)

[ "$(id -u)" = 0 ] || { echo "must run as root (docker volume data is root-owned): sudo $0" >&2; exit 1; }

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
  local out="$dir/$app-$stamp.tar.gz" tmp="$dir/.$app-$stamp.tar"
  local first=1 src dst label

  while IFS=$'\t' read -r src dst; do
    [ -n "$src" ] || continue
    label=$(label_for "$dst")
    # -c for the first mount, -r to append the rest into the same archive.
    # --transform re-roots each mount's "." under its own label dir.
    tar "$([ $first = 1 ] && echo -cf || echo -rf)" "$tmp" \
      --transform="s,^\\.,$label," -C "$src" .
    first=0
  done < <(rw_mounts "$app")

  [ $first = 0 ] || { echo "  no read-write mounts, nothing to back up"; return 0; }

  gzip -c "$tmp" >"$out"
  rm -f "$tmp"
  chown --reference="$dir" "$out"
  echo "  $out ($(du -h "$out" | cut -f1))"
}

# Keep the newest $KEEP archives, drop older ones. Names are
# <app>-YYYYmmdd-HHMMSS.tar.gz, so a reverse name sort is newest first.
prune() {
  local app=$1 dir=$2 old
  mapfile -t old < <(ls -1 "$dir/$app-"*.tar.gz 2>/dev/null | sort -r | tail -n "+$((KEEP + 1))")
  [ "${#old[@]}" -gt 0 ] || return 0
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
  # Half-written archive left behind by an earlier interrupted run.
  rm -f "$dir/.$app-"*.tar

  running=$(docker inspect -f '{{.State.Running}}' "$app")
  if [ "$running" = true ]; then docker stop -t 30 "$app" >/dev/null; fi

  archive "$app" "$dir" "$(date +%Y%m%d-%H%M%S)" || rc=$?

  if [ "$running" = true ]; then docker start "$app" >/dev/null; fi
  if [ $rc = 0 ]; then prune "$app" "$dir"; fi
  return $rc
}

failed=()
for entry in "${APPS[@]}"; do
  backup_app "${entry%%:*}" "${entry#*:}" || failed+=("${entry%%:*}")
done

[ "${#failed[@]}" = 0 ] || { echo "failed: ${failed[*]}" >&2; exit 1; }
echo "all apps backed up"
