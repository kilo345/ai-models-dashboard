#!/bin/bash
# Status and start/stop for local AI models, used by the p.aimodels bar widget.
#   models.sh status [open]     -> JSON: models with state + memory + speed, and GPU totals
#                                  ("open" = the dropdown is showing: also refresh speeds)
#   models.sh start|stop <id>
#
# States: on (model loaded) | sleeping (server up, model unloaded until next
# request) | loading | off.
# Memory: usedGiB = what the model holds right now; needGiB = what it takes when
# loaded. needGiB is the largest usage seen so far (remembered in $STATE_DIR);
# until a model has run once it is estimated from its files (needIsEstimate).
# Speed: tokPerSec = generation speed of the model's most recent reply, read from
# llama-server's log and remembered in $STATE_DIR so it still shows while the
# model is off. 0 = not measured yet (and always 0 for image models and bots).
# The log is only read while the dropdown is open and when a model is stopped.
#
# This runs every few seconds, so status avoids starting processes where it can:
# all systemd units are queried in one call, ComfyUI is checked once for all its
# rows, and helpers return through variables (named in capitals) not subshells.
#
# To add a model, add a line to MODELS: id|name|abbr|kind|target|port
#   kind=systemd: target is a systemd --user unit (model files read from its ExecStart)
#   kind=comfyui: target is the toggle script (ComfyUI runs outside systemd).
#     One ComfyUI serves every image model: a row is "on" while its model is the
#     one loaded, "sleeping" while ComfyUI is up without it (loads on next use).
#     Its files are listed in COMFY_FILES, its load name in COMFY_LOAD_NAME.
#   kind=bot: target is the project folder of a Node bot started as
#     "node index.js" from that folder (no GPU memory; port 0 = no endpoint).

MODELS=(
  "9b|Qwen 3.5 9B · 256k|9B|systemd|llama-server.service|8080"
  "35b|Qwen 3.6 35B · 768k|35B|systemd|llama-server-qwen36.service|8082"
  "35s|Qwen 3.6 35B · 128k|35S|systemd|llama-server-qwen36-128k.service|8085"
  "g12|Gemma 4 12B · 256k|G12|systemd|llama-server-gemma4.service|8083"
  "27b|Qwen 3.8 27B · 128k|27B|systemd|llama-server-qwen38.service|8084"
  "27m|Qwen 3.8 27B · MTP · 128k|27M|systemd|llama-server-qwen38-mtp.service|8086"
  "zimg|Z-Image Turbo · ComfyUI|ZIMG|comfyui|$HOME/.local/bin/comfyui-toggle.sh|8188"
  "qimg|Qwen-Image 2.1 Turbo · ComfyUI|QIMG|comfyui|$HOME/.local/bin/comfyui-toggle.sh|8188"
  "dbot|Discord voice recorder bot|DSC|bot|$HOME/Projects/discord-voice-recorder|0"
)
COMFY_DIR=$HOME/Projects/ComfyUI
COMFY_PATTERN='^./venv/bin/python main.py --disable-mmap'   # anchored: only the server itself, not shells mentioning it
COMFY_LOG=/tmp/comfyui.log   # written fresh by comfyui-toggle.sh on each start
declare -A COMFY_FILES=(
  [zimg]="diffusion_models/z_image_turbo_bf16.safetensors text_encoders/qwen_3_4b.safetensors vae/ae.safetensors"
  [qimg]="diffusion_models/qwen_image_2.1_turbo_bf16.safetensors text_encoders/qwen3vl_8b_bf16.safetensors vae/qwen_image_2.1_vae_bf16.safetensors"
)
# Diffusion model class ComfyUI logs as "Requested to load <name>".
declare -A COMFY_LOAD_NAME=([zimg]=Lumina2 [qimg]=QwenImage21)
STATE_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/p.aimodels
ESTIMATE_OVERHEAD=1.15   # runtime buffers + context on top of the model files
MIN_SPEED_TOKENS=20      # replies shorter than this are too brief to time reliably

field() { IFS='|' read -r id name abbr kind target port <<<"$1"; }

healthy() { curl -sf -o /dev/null --max-time 1 "http://127.0.0.1:$1/$2"; }

# State, main PID and command line of every systemd model, from one systemctl call.
declare -A UNIT_STATE UNIT_PID UNIT_EXEC
load_units() {
  local units=() m line u="" s="" p="" e=""
  for m in "${MODELS[@]}"; do
    field "$m"
    [[ $kind == systemd ]] && units+=("$target")
  done
  (( ${#units[@]} )) || return 0
  # One blank-line-separated block per unit; the trailing echo closes the last one.
  while IFS= read -r line; do
    case $line in
      Id=*) u=${line#Id=} ;;
      ActiveState=*) s=${line#ActiveState=} ;;
      MainPID=*) p=${line#MainPID=} ;;
      ExecStart=*) e=${line#ExecStart=} ;;
      "")
        if [[ -n $u ]]; then UNIT_STATE[$u]=$s; UNIT_PID[$u]=$p; UNIT_EXEC[$u]=$e; fi
        u="" s="" p="" e="" ;;
    esac
  done < <(systemctl --user show -p Id,ActiveState,MainPID,ExecStart "${units[@]}" 2>/dev/null; echo)
}

# ComfyUI, checked once for all image rows: COMFY_PIDS, COMFY_HEALTH
# (off | loading | up) and COMFY_LOADED, the image model it loaded last
# (a COMFY_LOAD_NAME value, empty if none yet).
COMFY_PIDS="" COMFY_HEALTH=off COMFY_LOADED="" COMFY_USED=""
load_comfy() {
  local m comfy_port=""
  for m in "${MODELS[@]}"; do
    field "$m"
    [[ $kind == comfyui ]] && { comfy_port=$port; break; }
  done
  [[ -n $comfy_port ]] || return 0
  COMFY_PIDS=$(pgrep -f "$COMFY_PATTERN")
  [[ -n $COMFY_PIDS ]] || return 0
  if ! healthy "$comfy_port" system_stats; then COMFY_HEALTH=loading; return 0; fi
  COMFY_HEALTH=up
  # Newest match wins, so read the log from the end and stop at the first hit.
  COMFY_LOADED=$(tac "$COMFY_LOG" 2>/dev/null |
    grep -a -m1 -oE "Requested to load ($(IFS='|'; echo "${COMFY_LOAD_NAME[*]}"))\b" | awk '{print $NF}')
}

# Sets STATE and PIDS for the current row (after field, load_units and load_comfy).
resolve() {
  local p
  PIDS=""
  case $kind in
    systemd)
      p=${UNIT_PID[$target]:-0}
      [[ $p != 0 ]] && PIDS=$p
      case ${UNIT_STATE[$target]} in
        active)
          if ! healthy "$port" health; then STATE=loading
          elif curl -sf --max-time 1 "http://127.0.0.1:$port/props" | grep -q '"is_sleeping": *true'; then STATE=sleeping
          else STATE=on; fi ;;
        activating) STATE=loading ;;
        *) STATE=off ;;
      esac ;;
    comfyui)
      # One ComfyUI serves every image row: "on" only for the model it has loaded.
      PIDS=$COMFY_PIDS
      case $COMFY_HEALTH in
        off) STATE=off ;;
        loading) STATE=loading ;;
        *) [[ $COMFY_LOADED == "${COMFY_LOAD_NAME[$id]}" ]] && STATE=on || STATE=sleeping ;;
      esac ;;
    bot)
      # "node index.js" whose working folder is the bot's (not any shell that
      # merely mentions it, which the bot's own bot.sh would also match).
      for p in $(pgrep -f '^node index\.js'); do
        [[ $(readlink "/proc/$p/cwd" 2>/dev/null) == "$target" ]] && PIDS+="${PIDS:+ }$p"
      done
      [[ -n $PIDS ]] && STATE=on || STATE=off ;;
  esac
}

# Sets GPU_BYTES: GPU memory held by a process. Vulkan/DRM clients (one awk pass
# over its open files, each client id counted once) or ROCm/KFD allocations,
# whichever is larger. ROCm memory shows up in both (measured: Qwen-Image
# 30.5 GiB in each), so adding them doubles it.
proc_gpu_bytes() {
  local pid=$1 total kfd=0 f
  total=$(awk '
    function flush() { if (cid != "" && !seen[cid]++) s += m; cid = ""; m = 0 }
    FNR == 1 { flush() }
    $1 == "drm-client-id:" { cid = $2 }
    $1 == "drm-memory-vram:" || $1 == "drm-memory-gtt:" {
      m += $2 * ($3 == "MiB" ? 1048576 : $3 == "GiB" ? 1073741824 : 1024)
    }
    END { flush(); printf "%.0f", s }' /proc/$pid/fdinfo/* 2>/dev/null)
  for f in /sys/class/kfd/kfd/proc/$pid/vram_*; do
    [[ -r $f ]] && kfd=$(( kfd + $(<"$f") ))
  done
  GPU_BYTES=$(( kfd > ${total:-0} ? kfd : ${total:-0} ))
}

# Sets USED: GPU memory held by the current row's processes. ComfyUI is
# measured once and reused for its other rows.
used_bytes() {
  local p
  if [[ $kind == comfyui && -n $COMFY_USED ]]; then USED=$COMFY_USED; return; fi
  USED=0
  for p in $PIDS; do proc_gpu_bytes "$p"; USED=$(( USED + GPU_BYTES )); done
  [[ $kind == comfyui ]] && COMFY_USED=$USED
  return 0
}

model_files() {
  case $kind in
    systemd) grep -oE -- '--(model|mmproj) [^ ;]+' <<<"${UNIT_EXEC[$target]}" | awk '{print $2}' ;;
    comfyui) local f; for f in ${COMFY_FILES[$id]}; do echo "$COMFY_DIR/models/$f"; done ;;
  esac
}

# Sets ESTIMATE: size of the model's files plus ESTIMATE_OVERHEAD.
estimate_bytes() {
  local f files=() size sum=0
  while read -r f; do [[ -f $f ]] && files+=("$f"); done < <(model_files)
  if (( ${#files[@]} )); then
    while read -r size; do sum=$(( sum + size )); done < <(stat -c %s "${files[@]}" 2>/dev/null)
  fi
  ESTIMATE=$(awk -v s="$sum" -v o="$ESTIMATE_OVERHEAD" 'BEGIN { printf "%.0f", s * o }')
}

# Tokens/sec of the unit's most recent reply, from the timing line llama-server
# logs after each request:
#   eval time = 1234.56 ms / 100 tokens (12.35 ms per token, 81.00 tokens per second)
# Empty if the recent log has no reply of at least MIN_SPEED_TOKENS.
last_speed() {
  journalctl --user -u "$target" -n 400 -o cat --no-pager 2>/dev/null |
    awk -v min="$MIN_SPEED_TOKENS" '
      /eval time =/ && !/prompt eval time/ {
        n = 0; s = 0
        for (i = 1; i < NF; i++) {
          if ($i == "/") n = $(i+1)
          if ($i == "tokens" && $(i+1) == "per") s = $(i-1)
        }
        if (n + 0 >= min && s + 0 > 0) last = s + 0
      }
      END { if (last > 0) printf "%.1f", last }'
}

# Sets SPEED from the remembered value; with "refresh", re-reads the log first.
speed_of() {
  local file=$STATE_DIR/speed-$id latest
  SPEED=0
  [[ -r $file ]] && SPEED=$(<"$file")
  [[ $SPEED =~ ^[0-9]+(\.[0-9]+)?$ ]] || SPEED=0
  [[ $1 == refresh ]] || return 0
  latest=$(last_speed)
  if [[ -n $latest && $latest != "$SPEED" ]]; then
    echo "$latest" >"$file"; SPEED=$latest
  fi
}

# gib <bytes> <var>: sets var to the size in GiB with one decimal, without awk.
gib() {
  local tenths=$(( ($1 * 10 + 536870912) / 1073741824 ))
  printf -v "$2" '%d.%d' $(( tenths / 10 )) $(( tenths % 10 ))
}

gpu_mem() {
  local d used=0 total=0 u t
  for d in /sys/class/drm/card*/device; do
    [[ -r $d/vendor && $(<"$d/vendor") == 0x1002 && -r $d/mem_info_gtt_used ]] || continue
    used=$(( $(<"$d/mem_info_vram_used") + $(<"$d/mem_info_gtt_used") ))
    total=$(( $(<"$d/mem_info_vram_total") + $(<"$d/mem_info_gtt_total") ))
    break
  done
  gib "$used" u; gib "$total" t
  printf '"gpuUsedGiB": %s, "gpuTotalGiB": %s' "$u" "$t"
}

find_model() {
  local m
  for m in "${MODELS[@]}"; do
    field "$m"
    [[ $id == "$1" ]] && { echo "$m"; return 0; }
  done
  return 1
}

case $1 in
  status)
    mkdir -p "$STATE_DIR"
    load_units
    load_comfy
    printf '{%s, "models": [' "$(gpu_mem)"
    sep=""
    for m in "${MODELS[@]}"; do
      field "$m"
      resolve
      if [[ $kind == bot ]]; then
        printf '%s{"id": "%s", "name": "%s", "abbr": "%s", "port": %s, "state": "%s", "gpu": false, "usedGiB": 0, "needGiB": 0, "needIsEstimate": false, "tokPerSec": 0}' \
          "$sep" "$id" "$name" "$abbr" "$port" "$STATE"
        sep=", "; continue
      fi
      USED=0
      [[ $STATE == on || $STATE == loading ]] && used_bytes
      peak_file=$STATE_DIR/peak-$id
      peak=0
      [[ -r $peak_file ]] && peak=$(<"$peak_file")
      [[ $peak =~ ^[0-9]+$ ]] || peak=0
      # Remember the largest real usage once the model is fully loaded (>1 GiB
      # filters out an idle server that holds only a few MB).
      if [[ $STATE == on ]] && (( USED > 1073741824 && USED > peak )); then
        echo "$USED" >"$peak_file"; peak=$USED
      fi
      if (( peak > 0 )); then need=$peak; estimate=false; else estimate_bytes; need=$ESTIMATE; estimate=true; fi
      # Speed can only have changed if the server is up, and is only seen in the dropdown.
      SPEED=0
      if [[ $kind == systemd ]]; then
        if [[ $2 == open && ( $STATE == on || $STATE == sleeping ) ]]; then speed_of refresh; else speed_of; fi
      fi
      gib "$USED" used_gib; gib "$need" need_gib
      printf '%s{"id": "%s", "name": "%s", "abbr": "%s", "port": %s, "state": "%s", "gpu": true, "usedGiB": %s, "needGiB": %s, "needIsEstimate": %s, "tokPerSec": %s}' \
        "$sep" "$id" "$name" "$abbr" "$port" "$STATE" "$used_gib" "$need_gib" "$estimate" "$SPEED"
      sep=", "
    done
    printf ']}\n'
    ;;
  start|stop)
    m=$(find_model "$2") || { echo "unknown model: $2" >&2; exit 1; }
    load_units
    load_comfy
    field "$m"
    resolve
    current=$STATE
    case $kind in
      systemd)
        # Keep the speed of a reply that finished while the dropdown was closed.
        if [[ $1 == stop && $current != off ]]; then mkdir -p "$STATE_DIR"; speed_of refresh; fi
        systemctl --user "$1" "$target" ;;
      comfyui)
        # The toggle script flips state, so only call it when it moves us the right way.
        if [[ $1 == start && $current == off ]] || [[ $1 == stop && $current != off ]]; then
          "$target"
        fi ;;
      bot)
        # Same as the bot's own bot.sh, but matched exactly; SIGTERM lets it
        # finalize any recording in progress. setsid keeps it alive if the
        # shell restarts.
        if [[ $1 == start && $current == off ]]; then
          cd "$target" && setsid nohup node index.js >>"$target/bot.log" 2>&1 </dev/null &
        elif [[ $1 == stop ]]; then
          [[ -n $PIDS ]] && kill $PIDS
        fi ;;
    esac
    ;;
  *)
    echo "usage: $0 status [open] | start <id> | stop <id>" >&2
    exit 2
    ;;
esac
