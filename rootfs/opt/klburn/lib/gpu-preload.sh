#!/usr/bin/env bash
# The full edition with NVIDIA support runs this asynchronously at boot to
# prepare GPUs for the maintenance shell and warm up the burn-in driver.
# Info scope still skips active GPU probes in collect_all.

conf="${KLBURN_CONF:-/opt/klburn/klburn.conf}"
sysfs="${KLBURN_SYSFS:-/sys}"
state="${KLBURN_GPU_PRELOAD_STATE:-/run/klburn/gpu-preload.state}"
cards=0 usable=0 pm=0

write_state() {
  local tmp
  mkdir -p "$(dirname "$state")" || return
  tmp="$(mktemp "${state}.XXXXXX")" || return
  if ! printf 'STATE=%s\nCARDS=%s\nUSABLE=%s\nPM=%s\nDETAIL=%s\n' \
      "$1" "$cards" "$usable" "$pm" "$2" > "$tmp" || ! mv -f -- "$tmp" "$state"; then
    rm -- "$tmp"
  fi
}

INCLUDE_NVIDIA=0 KLBURN_EDITION=full
if [[ -r "$conf" ]]; then
  # shellcheck source=/dev/null
  source "$conf"
fi
if [[ "$INCLUDE_NVIDIA" != 1 || "$KLBURN_EDITION" == mem ]]; then
  write_state disabled disabled
  exit 0
fi

for dev in "$sysfs"/bus/pci/devices/*; do
  [[ -r "$dev/vendor" && -r "$dev/class" ]] || continue
  if [[ "$(<"$dev/vendor")" == 0x10de && "$(<"$dev/class")" == 0x03* ]]; then
    (( cards += 1 ))
  fi
done
if (( cards == 0 )); then
  write_state no_gpu no_nvidia_pci
  exit 0
fi

write_state loading loading
detail=no_usable_gpu
timeout 30 modprobe nvidia >/dev/null 2>&1 || detail=nvidia_modprobe_failed
timeout 15 modprobe nvidia_uvm >/dev/null 2>&1 || true
if command -v nvidia-smi >/dev/null; then
  timeout 20 nvidia-smi -pm 1 >/dev/null 2>&1 && pm=1
  if listing="$(timeout 15 nvidia-smi -L 2>/dev/null)"; then
    usable="$(awk '/^GPU [0-9]+:/ {n++} END {print n+0}' <<< "$listing")"
  else
    detail=nvidia_smi_failed
  fi
else
  detail=nvidia_smi_missing
fi

if (( usable > 0 )); then
  write_state ready ready
else
  write_state failed "$detail"
fi
exit 0
