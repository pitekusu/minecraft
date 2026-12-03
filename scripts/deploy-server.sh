#!/usr/bin/env bash
set -Eeuo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

target=${1:-}
if [[ $# != 1 || ! $target =~ ^[a-f0-9]{40}$ ]]; then
  printf 'Usage: %s <commit SHA>\n' "$0" >&2
  exit 2
fi

previous=$(git rev-parse HEAD)
if [[ $(git branch --show-current) != main || -n $(git status --porcelain) ]]; then
  printf 'Deployment deferred until the production checkout is clean on main.\n' >&2
  exit 75
fi
git merge-base --is-ancestor "$previous" "$target"

unit_dir=$HOME/.config/containers/systemd
web_root=data/bluemap-cli/web
local_map=http://127.0.0.1:8100
units=(minecraft.container bluemap.container bluemap-proxy.container bluemap.network)
mkdir -p backups
stage=$(mktemp -d "$PWD/backups/.deploy-stage.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
git archive "$target" quadlet scripts config | tar -x -C "$stage"

restart_minecraft=false
restart_bluemap=false
restart_proxy=false
changed_units=()
for unit in "${units[@]}"; do
  if ! cmp -s -- "$stage/quadlet/$unit" "$unit_dir/$unit"; then
    changed_units+=("$unit")
    case $unit in
      minecraft.container) restart_minecraft=true ;;
      bluemap.container) restart_bluemap=true ;;
      bluemap-proxy.container) restart_proxy=true ;;
      bluemap.network)
        printf 'An installed Podman network change requires a separate network migration.\n' >&2
        exit 1
        ;;
    esac
  fi
done

if ! git diff --quiet "$previous" "$target" -- scripts/prepare.sh 'scripts/build-*' \
    'scripts/*-recipes.json' config ':!config/bluemap-cli'; then
  restart_minecraft=true
fi
if ! git diff --quiet "$previous" "$target" -- config/bluemap-cli ':!config/bluemap-cli/web'; then
  restart_bluemap=true
fi
if ! git diff --quiet "$previous" "$target" -- quadlet/bluemap-proxy.Caddyfile; then
  restart_proxy=true
fi
if $restart_minecraft; then
  restart_bluemap=true
fi

image_of() {
  sed -n 's/^Image=//p' "$1"
}

old_bluemap_image=$(image_of "$unit_dir/bluemap.container")
bluemap_image=$(image_of "$stage/quadlet/bluemap.container")
bluemap_version=${bluemap_image##*:v}
bluemap_version=${bluemap_version%%@*}

player_count() {
  timeout 8s podman exec tfg-minecraft mc-monitor status -host 127.0.0.1 -port 25565 \
    -timeout 3s -show-player-count
}

wait_for_minecraft() {
  local deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    if player_count >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  printf 'Minecraft did not become ready.\n' >&2
  return 1
}

map_is_ready() {
  local settings map_id
  settings=$(curl -fsS --max-time 5 "$local_map/settings.json") || return 1
  jq -e --arg version "$bluemap_version" \
    '.version == $version and (.maps | type == "array" and length > 0
      and all(type == "string" and test("^[a-z0-9_-]+$")))' \
    <<< "$settings" >/dev/null || return 1
  while IFS= read -r map_id; do
    curl -fsS --max-time 5 "$local_map/maps/$map_id/settings.json" \
      | jq -e 'type == "object"' >/dev/null || return 1
    curl -fsS --max-time 5 "$local_map/maps/$map_id/live/players.json" \
      | jq -e '.players | type == "array"' >/dev/null || return 1
    # Read Forge directly because Caddy intentionally returns an empty list when Forge is offline.
    timeout 8s podman exec tfg-bluemap-proxy wget -qO- \
      "http://tfg-minecraft:8100/maps/$map_id/live/players.json" \
      | jq -e '.players | type == "array"' >/dev/null || return 1
  done < <(jq -r '.maps[]' <<< "$settings")
}

wait_for_bluemap() {
  local deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if map_is_ready 2>/dev/null; then
      return 0
    fi
    sleep 5
  done
  printf 'BlueMap or its Forge player API did not become ready.\n' >&2
  return 1
}

verify_image() {
  local container=$1 image=$2 running_id expected_id
  running_id=$(podman inspect --type container --format '{{.Image}}' "$container")
  expected_id=$(podman image inspect --format '{{.Id}}' "$image")
  if [[ $running_id != "$expected_id" ]]; then
    printf '%s is not running the pinned image %s.\n' "$container" "$image" >&2
    return 1
  fi
}

start_if_inactive() {
  local service=$1
  if ! systemctl --user is-active --quiet "$service"; then
    systemctl --user start "$service"
  fi
}

if $restart_minecraft; then
  if [[ $(player_count 2>/dev/null || true) != 0 ]]; then
    printf 'Deployment deferred until Minecraft is reachable with no players online.\n' >&2
    exit 75
  fi
  cp -a --reflink=auto downloads "$stage/"
  "$stage/scripts/prepare.sh"
  unzip -tq "$stage/downloads/BlueMap-GTCEu-Mojang-v1.zip"
fi

for unit in "${changed_units[@]}"; do
  image=$(image_of "$stage/quadlet/$unit")
  if ! podman image exists "$image"; then
    podman pull "$image"
  fi
done

backup=
minecraft_touched=false
bluemap_touched=false
proxy_touched=false
minecraft_started=false
replace_webapp=false

write_unit() {
  local source=$1 destination=$2 pending
  pending=$(mktemp -- "$destination.XXXXXX")
  install -m 644 -- "$source" "$pending"
  mv -fT -- "$pending" "$destination"
}

rollback() {
  local status=$1 unit
  if ((BASH_SUBSHELL)); then exit "$status"; fi
  trap - ERR INT TERM
  if $minecraft_started; then
    # Minecraft may already have accepted players and written new world data.
    printf 'Deployment verification failed (exit %s). Preserved the current Minecraft data and %s.\n' \
      "$status" "$backup" >&2
    exit "$status"
  fi
  printf 'Deployment failed (exit %s). Restoring the previous version.\n' "$status" >&2
  if $proxy_touched; then systemctl --user stop bluemap-proxy.service; fi
  if $bluemap_touched; then systemctl --user stop bluemap.service; fi
  if $minecraft_touched; then systemctl --user stop minecraft.service; fi

  if [[ $previous != "$target" && $(git rev-parse HEAD) == "$target" ]]; then
    git -c core.hooksPath=/dev/null reset --keep "$previous"
  fi
  if [[ -n $backup ]]; then
    printf 'Deployment recovery files: %s\n' "$backup" >&2
    if [[ -f $backup/generic_pack.sum ]]; then
      mv -T -- "$backup/generic_pack.sum" data/.generic_pack.sum
    fi
    if [[ -d $backup/downloads ]]; then
      if [[ -d downloads ]]; then mv -T -- downloads "$backup/failed-downloads"; fi
      mv -T -- "$backup/downloads" downloads
    fi
    if $replace_webapp && [[ -d $backup/web ]]; then
      cp -a -- "$backup/web/." "$web_root/"
    fi
    for unit in "${changed_units[@]}"; do
      write_unit "$backup/$unit" "$unit_dir/$unit"
    done
  fi
  if ((${#changed_units[@]})); then systemctl --user daemon-reload; fi
  if $minecraft_touched; then
    systemctl --user start minecraft.service
    wait_for_minecraft
  fi
  if $bluemap_touched; then systemctl --user start bluemap.service; fi
  if $proxy_touched; then systemctl --user start bluemap-proxy.service; fi
  exit "$status"
}

# Recheck after downloads and image pulls, immediately before interrupting Minecraft.
if $restart_minecraft && [[ $(player_count 2>/dev/null || true) != 0 ]]; then
  printf 'Deployment deferred until Minecraft is reachable with no players online.\n' >&2
  exit 75
fi

if $restart_minecraft || $restart_bluemap || $restart_proxy; then
  backup=$(mktemp -d "$PWD/backups/before-deploy-${target:0:12}.XXXXXX")
  printf 'Deployment recovery files: %s\n' "$backup"
  for unit in "${changed_units[@]}"; do
    cp -a -- "$unit_dir/$unit" "$backup/"
  done
fi

trap 'rollback $?' ERR
trap 'rollback 130' INT
trap 'rollback 143' TERM
if $restart_proxy; then
  proxy_touched=true
  systemctl --user stop bluemap-proxy.service
fi
if $restart_bluemap; then
  bluemap_touched=true
  systemctl --user stop bluemap.service
fi
if $restart_minecraft; then
  minecraft_touched=true
  systemctl --user stop minecraft.service
  cp -a --reflink=auto data "$backup/data"
  mv -T -- downloads "$backup/downloads"
  mv -T -- "$stage/downloads" downloads
fi

git -c core.hooksPath=/dev/null merge --ff-only --no-edit "$target"
for unit in "${changed_units[@]}"; do
  write_unit "quadlet/$unit" "$unit_dir/$unit"
done
if ((${#changed_units[@]})); then systemctl --user daemon-reload; fi

if [[ $old_bluemap_image != "$bluemap_image" ]]; then
  mkdir "$backup/web"
  for entry in assets lang index.html settings.json sql.php; do
    if [[ -e $web_root/$entry ]]; then cp -a -- "$web_root/$entry" "$backup/web/"; fi
  done
  replace_webapp=true
  rm -f -- "$web_root/index.html"
fi

if $restart_minecraft; then
  old_pack_unit=$unit_dir/minecraft.container
  if [[ -f $backup/minecraft.container ]]; then old_pack_unit=$backup/minecraft.container; fi
  old_pack=$(sed -n 's/^Environment=GENERIC_PACKS=//p' "$old_pack_unit")
  new_pack=$(sed -n 's/^Environment=GENERIC_PACKS=//p' quadlet/minecraft.container)
  if [[ -f data/.generic_pack.sum && -n $new_pack ]] &&
    { [[ $old_pack != "$new_pack" ]] ||
      ! cmp -s -- "$backup/downloads/${old_pack#/pack/}" "downloads/${new_pack#/pack/}"; }; then
    mv -T -- data/.generic_pack.sum "$backup/generic_pack.sum"
  fi
  minecraft_started=true
fi
start_if_inactive minecraft.service
wait_for_minecraft
start_if_inactive bluemap.service
start_if_inactive bluemap-proxy.service
wait_for_bluemap
verify_image tfg-minecraft "$(image_of quadlet/minecraft.container)"
verify_image tfg-bluemap "$bluemap_image"
verify_image tfg-bluemap-proxy "$(image_of quadlet/bluemap-proxy.container)"
trap - ERR INT TERM
printf 'Verified Minecraft and BlueMap for %s\n' "$target"
