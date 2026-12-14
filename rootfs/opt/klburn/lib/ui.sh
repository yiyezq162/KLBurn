#!/usr/bin/env bash
# KLBurn 2.1.1 H2+ Open-Right Cold-Cyan High-Density Console TUI.
#
# Design invariants:
#   1. Open-Right geometry: ZERO right vertical borders (left hairline only, open right + ESC[K]).
#   2. Cold-Cyan industrial palette; color is applied ONLY in the frame layer, never inside content.
#   3. Noto Sans Mono CJK SC (fbterm, KLBURN_LANG=zh & KLB_DISK_CJK=1) + strict printable ASCII fallback.
#   4. Full-screen redraw via ESC[H + ESC[K per line + ESC[J at end (never ESC[A, never ESC[2J).
#   5. Discreet single-character top-bar sync dot only when telemetry indicates enabled;
#      ZERO mention of internal report or upload anywhere on screen.

# shellcheck source=lib/i18n.sh
source "${BASH_SOURCE[0]%/*}/i18n.sh"

COLS="$(tput cols 2>/dev/null || echo 80)"
[[ "$COLS" =~ ^[0-9]+$ ]] || COLS=80
(( COLS < 60 )) && COLS=80

ROWS="$(tput lines 2>/dev/null || echo 25)"
[[ "$ROWS" =~ ^[0-9]+$ ]] || ROWS=25
(( ROWS < 24 )) && ROWS=25

# Private sequences belong to the launcher's fbterm child, never to captured
# frames, raw logs, a maintenance shell, or the plain terminal after fbterm exits.
fbterm_display_init() {
  [[ "${KLBURN_FBTERM:-0}" == 1 && "${TERM:-}" == fbterm && -t 0 && -t 1 &&
     -z "${SSH_CONNECTION:-}${SSH_TTY:-}" && "${KLBURN_FBTERM_VT:-}" =~ ^/dev/tty[0-9]+$ &&
     -r /proc/$PPID/comm && "$(< "/proc/$PPID/comm")" == fbterm ]] || return 0
  FBTERM_DISPLAY=1
  # fbterm 未安装 terminfo 时也能从当前 PTY 取得实际行列数。
  local rows cols
  if read -r rows cols < <(stty size 2>/dev/null) && (( rows >= 24 && cols >= 60 )); then
    ROWS="$rows"; COLS="$cols"
  fi
  C_GRY=$'\033[1;30m'
  [[ "${KLB_FB_PALETTE_READY:-0}" == 1 ]] && return 0
  local -a rgb=(0B111B DC2626 22C55E EAB308 1C3047 A855F7 06B6D4 A8B9CE
                5C6E86 F87171 4ADE80 FACC15 7AA2F7 C084FC 22D3EE F8FAFC)
  local i hex
  for i in "${!rgb[@]}"; do
    hex=${rgb[i]}
    printf '\033[3;%d;%d;%d;%d}' "$i" "0x${hex:0:2}" "0x${hex:2:2}" "0x${hex:4:2}"
  done
  # On truecolor framebuffers 1.7 caches solid pixels by palette pointer.
  # Reactivating this VT reloads all 16 entries. openvt chooses an unused VT
  # and -sw returns to the original when true exits. Leave other active VTs alone.
  if [[ "$(fgconsole 2>/dev/null)" == "${KLBURN_FBTERM_VT#/dev/tty}" ]]; then
    openvt -s -w -- /usr/bin/true || return 0
  fi
  export KLB_FB_PALETTE_READY=1
}
FBTERM_DISPLAY=0
fbterm_display_init

_ui_hair() {
  if ! ui_is_unicode; then
    printf '%s' '-'
  elif (( FBTERM_DISPLAY )); then
    printf '%s' '―'
  else
    printf '%s' '─'
  fi
}

_ui_bar_fill() {
  if ! ui_is_unicode; then
    printf '%s' '='
  elif (( FBTERM_DISPLAY )); then
    printf '%s' '▬'
  else
    printf '%s' '━'
  fi
}

_ui_bar_empty() {
  if ! ui_is_unicode; then
    printf '%s' '-'
  elif (( FBTERM_DISPLAY )); then
    printf '%s' '―'
  else
    printf '%s' '─'
  fi
}

hr()  {
  printf '%s%s%s\n' "${PC[rule]:-$C_GRY}" "$(_ui_repeat "$(_ui_hair)" "$(panel_width)")" "${PC[rst]:-$C_RST}"
}
hr2() {
  printf '%s%s%s\n' "${PC[sep]:-$C_GRY}" "$(_ui_repeat "$(_ui_hair)" "$(panel_width)")" "${PC[rst]:-$C_RST}"
}

section() {
  local rail='|' w title="$*"
  _log_raw "[$(ts)] SECTION $title"
  if [[ -n "$UI_STAGE" ]] && ! ui_is_cjk; then
    ui_stage_log " PHASE" "$title" "$(tss)"
    return
  fi
  if ui_is_cjk; then
    title="$(ui_log_t "$title")"
    if [[ -n "${UI_STAGE:-}" ]]; then
      ui_stage_log " 阶段" "$title" "$(tss)"
      return
    fi
  fi
  ui_is_unicode && rail='▎'
  w="$(panel_width)"
  printf '\n'
  printf '%s%s%s %s%s%s\n' "${PC[frame]:-$C_CYN}" "$rail" "${PC[rst]:-$C_RST}" "$C_BLD$C_CYN" "$title" "$C_RST"
  printf '%s%s%s %s%s%s\n' "${PC[sep]:-$C_GRY}" "$rail" "${PC[rst]:-$C_RST}" "${PC[sep]:-$C_GRY}" "$(_ui_repeat "$(_ui_hair)" "$(( w - 2 ))")" "${PC[rst]:-$C_RST}"
}

# 三种仪表盘共用步进器。先按显示列宽排版，最后才写入 SGR。
_ui_python() {
  KLB_EDITION="${KLBURN_EDITION:-full}" KLB_SKIPPED_STEPS="${UI_SKIPPED_STEPS[*]}" python3 - "$@" < <(
    cat <<'PYCOMMON'
import os, sys, unicodedata

def columns(text):
    return sum(1 + (unicodedata.east_asian_width(c) in "WF") for c in text)

def fitted(text, width):
    out = []
    for ch in text:
        if not ch.isprintable():
            continue
        n = columns(ch)
        if n > width:
            break
        out.append(ch)
        width -= n
    return "".join(out) + " " * width

def stepper(width, active, scope, zh, unicode, color):
    if os.environ["KLB_EDITION"] == "mem":
        steps = "内存采集 内存压测 压后复查 生成报告" if zh else "COLLECT BURN-IN VERIFY REPORT"
    elif scope == "info":
        steps = "硬件采集 配置核对 生成报告" if zh else "COLLECT REVIEW REPORT"
    else:
        steps = "硬件采集 基准验证 满载烤机 压后差分 生成报告" if zh else "COLLECT BENCH BURN-IN VERIFY REPORT"
    check, arrow, rail = ("✓", "›", "▎") if unicode else ("+", ">", "|")
    skipped = os.environ["KLB_SKIPPED_STEPS"].split()
    for gap, compact in ((" ", False), ("", False), ("", True)):
        parts = [] if compact else [(rail + " ", "1;36")]
        for i, name in enumerate(steps.split(), 1):
            if i > 1:
                parts.append((gap + arrow + gap, "1;30"))
            label = f"{i:02}{name}" if compact and i != active else f"{i:02} {name}"
            if i < active and str(i) in skipped:
                parts.append((label + gap + ("–" if unicode else "-"), "1;30"))
            elif i < active:
                parts.append((label + gap + check, "1;32"))
            elif i == active:
                parts.append(("[" + label + "]", "1;36"))
            else:
                parts.append((label, "1;30"))
        room = width - sum(columns(text) for text, _ in parts)
        if room >= 0:
            break
    if room < 0:
        # 60 列的最后一步省略编号后的空格，保留所有名称。
        parts = [(text.replace(" ", "", 1) if text.startswith("[") else text, style)
                 for text, style in parts]
        room += 1
    return "".join(f"\033[{style}m{text}\033[0m" if color else text
                   for text, style in parts) + " " * room
PYCOMMON
    cat
  )
}

# 阶段屏由前台进程独占。压测子进程仍写英文日志，不能覆盖前台。
UI_STAGE=""
UI_SKIPPED_STEPS=()
UI_STAGE_LINES=()
UI_TASK_IDS=()
declare -A UI_TASK_LABEL=() UI_TASK_STATE=() UI_TASK_TIME=() UI_TASK_NOTE=()

ui_collect_stage() {
  local -a tasks=("sys:系统与处理器|System and CPU" "mem:内存容量|Memory capacity"
         "sensors:传感器|Sensors" "smart:硬盘 SMART|Disk SMART" "nic:网卡清单|Network adapters"
         "ipmi:管理控制器|BMC inventory" "raid:阵列卡|RAID controllers")
  [[ "$KLB_SCOPE" == info ]] || tasks+=("psu:电源模块|Power supplies")
  tasks+=("gpu:显卡清单|Graphics adapters" "deep:扩展硬件信息|Extended inventory" "baseline:计数器基线|Counter baseline")
  [[ "$KLB_SCOPE" == info ]] || tasks+=("conformance:配置一致性核对|Configuration consistency")
  ui_stage_begin 1 "硬件采集|Hardware inventory" "${tasks[@]}"
}

ui_bench_stage() {
  local write_ok="$1"
  local -a tasks=()
  scope_runs bench_mem && tasks+=("bench_mem:内存带宽|Memory bandwidth")
  scope_runs bench_gpu && tasks+=("bench_gpu:显卡带宽与互联|GPU bandwidth and links")
  scope_runs bench_cpu && tasks+=("bench_cpu:处理器算力|CPU performance")
  if (( write_ok == 1 )) && scope_runs bench_disk; then tasks+=("bench_disk:硬盘读写|Disk bandwidth"); fi
  scope_runs validate_cpu && tasks+=("val_cpu:处理器计算校验|CPU validation")
  scope_runs validate_gpu && tasks+=("val_gpu:显卡诊断|GPU diagnostics")
  ui_stage_begin 2 "基准验证|Benchmarks and validation" "${tasks[@]}"
}

ui_verify_stage() {
  local -a tasks=()
  scope_runs verify_disk && tasks+=("smart_post:硬盘 SMART 差分|SMART changes" "disk_temp:硬盘温度|Disk temperature")
  if [[ "$KLB_SCOPE" == disk && "${DISK_CONFIRMED:-0}" == 1 ]]; then
    tasks+=("disk_selftest:硬盘自检复查|Disk self-test review")
  fi
  scope_runs verify_common && tasks+=("counters:计数器快照|Counter snapshot")
  scope_runs verify_ecc && tasks+=("ecc:内存 ECC|Memory ECC")
  scope_runs verify_throttle && tasks+=("throttle:处理器降频|CPU throttling")
  scope_runs verify_common && tasks+=("aer:PCIe 错误|PCIe errors" "dmesg:内核日志|Kernel log" "sel:BMC 事件|BMC events")
  scope_runs sensors_state && tasks+=("bmc_sensors:BMC 传感器|BMC sensors")
  if scope_runs pcie_link; then tasks+=("pcie:PCIe 链路|PCIe links"); fi
  ui_stage_begin 4 "压后差分|Post-test verification" "${tasks[@]}"
}

ui_stage_begin() {
  ui_is_unicode || return 0
  local item id title="$2"
  UI_STAGE_SCOPE="${KLB_SCOPE:-full}"
  if [[ "${KLBURN_EDITION:-full}" == mem ]]; then UI_STAGE_SCOPE=mem; fi
  UI_STAGE="$1"
  if [[ "$UI_STAGE" == 1 ]]; then UI_SKIPPED_STEPS=(); fi
  UI_STAGE_OWNER="$BASHPID"
  UI_STAGE_LINES=()
  UI_STAGE_WIDTH="$(panel_width)"
  UI_TASK_IDS=(); UI_TASK_LABEL=(); UI_TASK_STATE=(); UI_TASK_TIME=(); UI_TASK_NOTE=()
  UI_TASK_CURRENT=""
  shift 2
  for item in "$@"; do
    id="${item%%:*}"
    UI_TASK_IDS+=("$id")
    UI_TASK_LABEL[$id]="${item#*:}"
  done
  if ! ui_is_cjk; then title="${title#*|}"; fi
  UI_STAGE_TITLE="${title%%|*}"
  UI_STAGE_BAR="$(brand_bar "$UI_STAGE_WIDTH" "$UI_STAGE_TITLE")"
  UI_STAGE_COLOR="$_PANEL_COLOR_ACTIVE"
  ui_stage_render
}

ui_stage_end() {
  [[ -n "$UI_STAGE" ]] || return 0
  UI_STAGE=""
  UI_STAGE_LINES=()
  UI_TASK_CURRENT=""
  screen_home
  screen_end
}

ui_stage_task() {
  [[ -n "$UI_STAGE" && "$UI_STAGE_OWNER" == "$BASHPID" ]] || return 0
  local id="$1" state="$2"
  [[ -n "${UI_TASK_LABEL[$id]:-}" ]] || return 0
  case "$state" in
    running)
      UI_TASK_CURRENT="$id"
      UI_TASK_STATUS=""
      UI_TASK_TIME[$id]="$SECONDS" ;;
    pass|warn|fail|skip)
      UI_TASK_TIME[$id]=$((SECONDS - ${UI_TASK_TIME[$id]:-$SECONDS}))
      if [[ "$UI_TASK_CURRENT" == "$id" ]]; then UI_TASK_CURRENT=""; fi ;;
    *) return 1 ;;
  esac
  UI_TASK_STATE[$id]="$state"
  UI_TASK_NOTE[$id]="${3:-}"
  # 整个阶段的每一项都跳过时，后续画面不能把它标成已执行。
  if [[ "$state" == skip ]]; then
    local task all_skipped=1
    for task in "${UI_TASK_IDS[@]}"; do
      if [[ "${UI_TASK_STATE[$task]:-pending}" != skip ]]; then all_skipped=0; break; fi
    done
    if (( all_skipped )); then UI_SKIPPED_STEPS+=("$UI_STAGE"); fi
  fi
  ui_stage_render
}

ui_stage_log() {
  [[ -n "$UI_STAGE" && "$UI_STAGE_OWNER" == "$BASHPID" ]] || return 0
  UI_STAGE_LINES+=("${3:-$(tss)}${1}  $2")
  if (( ${#UI_STAGE_LINES[@]} > ROWS )); then UI_STAGE_LINES=("${UI_STAGE_LINES[@]:1}"); fi
  ui_stage_render
}

ui_stage_render() {
  [[ -n "$UI_STAGE" ]] || return 0
  if (( UI_STAGE_COLOR != _PANEL_COLOR_ACTIVE )); then
    UI_STAGE_BAR="$(brand_bar "$UI_STAGE_WIDTH" "$UI_STAGE_TITLE")"
    UI_STAGE_COLOR="$_PANEL_COLOR_ACTIVE"
  fi
  local id state secs
  local -a tasks=()
  for id in "${UI_TASK_IDS[@]}"; do
    state="${UI_TASK_STATE[$id]:-pending}"
    secs="${UI_TASK_TIME[$id]:-0}"
    if [[ "$state" == running ]]; then secs=$((SECONDS - secs)); fi
    tasks+=("${UI_TASK_LABEL[$id]}" "$state" "$secs" "${UI_TASK_NOTE[$id]:-}")
  done
  screen_home
  printf '%s\n' "$UI_STAGE_BAR"
  _ui_python "$UI_STAGE_WIDTH" "$ROWS" "$UI_STAGE" "$_PANEL_COLOR_ACTIVE" \
    "$(ui_lang)" "$UI_STAGE_SCOPE" "$(ui_scope_label "$UI_STAGE_SCOPE")" \
    "${KLB_CLOCK:-$(tss)}" "$(_ui_hair)" "$(_ui_bar_fill)" "${#UI_TASK_IDS[@]}" \
    "${tasks[@]}" "${UI_STAGE_LINES[@]}" <<'PYSTAGE'
w, rows, step, color = map(int, sys.argv[1:5])
lang, scope, scope_label, clock, hair, fill = sys.argv[5:11]
zh = lang == "zh"
total = int(sys.argv[11])
args = sys.argv[12:12 + total * 4]
messages = sys.argv[12 + total * 4:]
reset, eol = ("\033[0m", "\033[K") if color else ("", "")

def paint(txt, code):
    return f"\033[{code}m{txt}{reset}" if color else txt

def sides(left, right, width=w):
    return fitted(left, width - columns(right)) + right

styles = {"pending": ("○", "1;30"), "running": ("●", "44;1;36"), "pass": ("✓", "1;32"),
          "warn": ("▲", "1;33"), "fail": ("✗", "1;31"), "skip": ("–", "1;30")}
cells = []
cols = 2 if w >= 100 else 1
cw = (w - 2 * (cols - 1)) // cols
done = 0
current = "—"
for label, state, secs, note in zip(*[iter(args)] * 4):
    label = label.split("|")[0 if zh else -1]
    icon, style = styles[state]
    if state == "running":
        current = label
        note = note or ("进行中…" if zh else "Running…")
    elif state != "pending":
        done += 1
    time = "" if state == "pending" else f"  {secs}s "
    cells.append(paint(sides(f"  {icon}  {label}  {note}", time, cw), style))

pct = done * 100 // total if total else 0
filled = w * pct // 100
rule = paint(hair * w, "1;30")
frame = [rule, stepper(w, step, scope, zh, True, color),
         paint(fill * filled, "1;36") + paint(hair * (w - filled), "1;30")]
summary = (f"  {pct}% 已完成 {done}/{total} 项 · 当前：{current}" if zh else
           f"  {pct}% complete {done}/{total} · Current: {current}")
frame += [paint(fitted(summary, w), "1;37"), rule]
title = ("▎ 阶段任务清单 · " if zh else "▎ Stage tasks · ") + scope_label
count = f"已完成 {done} / {total} 项  " if zh else f"Completed {done} / {total}  "
frame.append(paint(sides(title, count), "1;36"))
for i in range(0, total, cols):
    pair = cells[i:i + cols]
    used = len(pair) * cw + 2 * (len(pair) - 1)
    frame.append("  ".join(pair) + " " * (w - used))
frame += [rule, paint(fitted("▎ 实时动态日志" if zh else "▎ Live activity", w), "1;36")]
colors = {"失败": "1;31", "告警": "1;33", "通过": "1;32", "跳过": "1;30", "阶段": "1;36"}
room = rows - 3 - len(frame)
for line in messages[max(0, len(messages) - room):]:
    frame.append(paint(fitted("▎  " + line, w), colors.get(line[9:11], "37")))
frame += [" " * w] * (rows - len(frame) - 3)
footer = ("  KLBurn · 测试进行中，请勿断电或拔出 U 盘" if zh else
          "  KLBurn · Keep power and USB connected")
frame += [rule, paint(sides(footer, clock + "  "), "44;37")]
sys.stdout.write("\n".join(line + eol for line in frame))
PYSTAGE
  screen_end
}

banner() {
  local BRAND_COMPACT=1 mode="${1:-}" w
  screen_home
  screen_end
  w="$(panel_width)"
  if [[ -z "$mode" ]]; then
    brand_bar "$w" "${COMPANY_NAME:-}"
    return 0
  fi

  local hdr_r="${COMPANY_NAME:-}"
  if ui_is_cjk; then
    [[ "$mode" == "mem" ]] && hdr_r="内存专项启动" || hdr_r="系统初始化"
  else
    [[ "$mode" == "mem" ]] && hdr_r="MEMORY EDITION BOOT" || hdr_r="SYSTEM INITIALIZATION"
  fi
  brand_bar "$w" "$hdr_r"

  local cpu_mod="" cpu_cores="" mem_gb=""
  if [[ -r /proc/cpuinfo ]]; then
    cpu_mod="$(awk -F': *' '/^model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
    cpu_cores="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || true)"
  fi
  if [[ -r /proc/meminfo ]]; then
    mem_gb="$(awk '/^MemTotal:/{printf "%.0f GB", $2/1048576}' /proc/meminfo 2>/dev/null || true)"
  fi

  KLB_W="$w" KLB_MODE="$mode" KLB_LANG="$(ui_lang)" KLB_UNICODE="$(ui_is_unicode && echo 1 || echo 0)" \
  KLB_COLOR="${_PANEL_COLOR_ACTIVE:-0}" KLB_FBTERM="${FBTERM_DISPLAY:-0}" \
  KLB_VER="${KLBURN_VERSION:-?}" KLB_GIT="${GIT_COMMIT:-unknown}" KLB_BUILT="${BUILD_DATE:-?}" \
  KLB_BASE="${BASE_OS:-}" KLB_KERN="$(uname -r 2>/dev/null || echo unknown)" \
  KLB_CPU="${cpu_mod:-}" KLB_CORES="${cpu_cores:-}" KLB_MEM="${mem_gb:-}" \
    python3 - <<'PYBOOT'
import os, sys, unicodedata

W = max(60, int(os.environ.get("KLB_W", "80")))
MODE = os.environ.get("KLB_MODE", "full")
ZH = os.environ.get("KLB_LANG", "en") == "zh"
UNI = os.environ.get("KLB_UNICODE", "0") == "1"
COLOR = os.environ.get("KLB_COLOR", "0") == "1"
FB = UNI and (os.environ.get("KLB_FBTERM", "0") == "1")

VER = os.environ.get("KLB_VER", "?")
GIT = os.environ.get("KLB_GIT", "unknown")
BUILT = os.environ.get("KLB_BUILT", "?")
BASE = os.environ.get("KLB_BASE", "")
KERN = os.environ.get("KLB_KERN", "unknown")
CPU = os.environ.get("KLB_CPU", "").strip()
CORES = os.environ.get("KLB_CORES", "").strip()
MEM = os.environ.get("KLB_MEM", "").strip()

RAIL = "▎" if UNI else "|"
HAIR = ("―" if FB else "─") if UNI else "-"
DOT = "●" if UNI else "*"
MID = "·" if UNI else "/"

if COLOR:
    C_RAIL = "\033[1;36m"
    C_RAIL_OK = "\033[1;32m"
    C_RAIL_DIM = "\033[1;30m"
    C_SEP = "\033[1;30m"
    C_HDR = "\033[1;36m"
    C_BRI = "\033[1;37m"
    C_SLV = "\033[37m"
    C_OK = "\033[1;32m"
    C_DIM = "\033[1;30m"
    RST = "\033[0m"
    EOL = "\033[K"
else:
    C_RAIL = C_RAIL_OK = C_RAIL_DIM = C_SEP = C_HDR = ""
    C_BRI = C_SLV = C_OK = C_DIM = RST = EOL = ""

def cw(c):
    return 2 if (UNI and unicodedata.east_asian_width(c) in ("W", "F")) else 1

def dw(s):
    return sum(cw(c) for c in s)

def trunc(s, lim):
    out, cur = [], 0
    for ch in s:
        if not UNI and not (32 <= ord(ch) <= 126):
            continue
        w = cw(ch)
        if cur + w > lim:
            break
        out.append(ch)
        cur += w
    return "".join(out)

inner = W - 1
sys.stdout.write(f"{C_SEP}{HAIR * W}{RST}{EOL}\n")
sys.stdout.write(f"{EOL}\n")

if MODE == "mem":
    h_l = (f" 内存专项模式  {MID}  零交互全自动启动" if ZH else f" MEMORY EDITION  {MID}  ZERO-INTERACTION AUTO-START")
    h_r = (f"{DOT} 自动运行" if ZH else f"{DOT} AUTO-RUN")
    r_col = C_RAIL_OK
else:
    h_l = (f" 系统启动  {MID}  KLBurn 整机出厂老化测试平台" if ZH else f" SYSTEM BOOT  {MID}  KLBurn Factory Burn-in Platform")
    h_r = (f"{DOT} 启动就绪" if ZH else f"{DOT} READY")
    r_col = C_RAIL

gap = max(1, inner - dw(h_l) - dw(h_r) - 1)
if dw(h_l) + dw(h_r) + 2 <= inner:
    sys.stdout.write(f"{r_col}{RAIL}{RST}{C_HDR}{h_l}{RST}{' ' * gap}{C_OK}{h_r}{RST} {EOL}\n")
else:
    sys.stdout.write(f"{r_col}{RAIL}{RST}{C_HDR}{trunc(h_l, inner)}{RST}{EOL}\n")
sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST} {C_SEP}{HAIR * max(10, W - 3)}{RST}{EOL}\n")

host_bits = []
if CPU:
    short_cpu = CPU.replace("(R)", "").replace("(TM)", "").replace("CPU ", "").strip()
    if CORES.isdigit():
        host_bits.append(f"{short_cpu} ({CORES}T)")
    else:
        host_bits.append(short_cpu)
elif CORES.isdigit():
    host_bits.append(f"{CORES} vCPU")
if MEM:
    host_bits.append(MEM)
host_s = f"  {MID}  ".join(host_bits) if host_bits else ("硬件探测中..." if ZH else "Probing hardware...")

ver_tail = f"v{VER}  {MID}  git {GIT}  {MID}  " + ("构建 " if ZH else "built ") + BUILT
if BASE:
    ver_tail += f"  {MID}  {BASE}"

if ZH:
    rows = [
        ("版本信息", ver_tail, C_BRI),
        ("运行内核", KERN, C_SLV),
        ("本机概览", host_s, C_BRI),
        ("运行模式",
         "全自动内存专项 · 约 3 分钟 · 全程零写入硬盘" if MODE == "mem"
         else "全量 / 单项专测 / 仅导出信息（全量不写盘）",
         C_OK if MODE == "mem" else C_SLV),
    ]
else:
    rows = [
        ("Version ", ver_tail, C_BRI),
        ("Kernel  ", KERN, C_SLV),
        ("Host    ", host_s, C_BRI),
        ("Mode    ",
         "Memory-only test · No menus · Zero disk writes" if MODE == "mem"
         else "Interactive menu · Full burn-in skips disk writes",
         C_OK if MODE == "mem" else C_SLV),
    ]

for lbl, val, vcol in rows:
    v_lim = max(12, inner - 2 - dw(lbl) - 4)
    sys.stdout.write(f"{r_col}{RAIL}{RST}  {C_SLV}{lbl}{RST}    {vcol}{trunc(val, v_lim)}{RST}{EOL}\n")

sys.stdout.write(f"{EOL}\n")
sys.stdout.write(f"{C_SEP}{HAIR * W}{RST}{EOL}\n")
PYBOOT
}

# 固定高度的正文区。预留末尾操作栏，避免在终端最后一行输出换行符。
_ui_body() {
  local body="$1" height="$2" line used=0
  if ! ui_is_unicode; then printf '%s\n' "$body"; return; fi
  while IFS= read -r line; do
    (( used < height )) || break
    printf '%s\n' "$line"
    used=$((used + 1))
  done <<< "$body"
  while (( used < height )); do
    printf '%s\n' "${PC[eol]}"
    used=$((used + 1))
  done
}

_ui_bottom() {
  local LC_ALL=C.UTF-8 width="$1" label="$2"
  printf '\033[%d;1H%s%s%s%s%s' "${ROWS:-25}" "${PC[band]}" "${PC[bright]}" \
    "$(_ui_fit_cols "$width" "$label")" "${PC[rst]}" "${PC[eol]}"
}

# ---------------------------------------------------------------- 带倒计时的整行输入
# read_line_countdown <变量名> <超时秒> <提示语>
# 可选第 4 个参数为只读查看器。仅空输入时响应 v，查看时间计入原倒计时。
read_line_countdown() {
  local __var="$1" timeout="$2" prompt="$3"
  local buf="" echo_text ch start now remaining viewer="${4:-}"
  start=$(date +%s)
  while :; do
    now=$(date +%s)
    remaining=$(( timeout - (now - start) ))
    if (( remaining <= 0 )); then
      (( ${UI_PINNED:-0} )) || printf '\n'
      printf -v "$__var" '%s' ''
      return 1
    fi
    # 只回显末尾的可打印字符，粘贴长串或控制序列不能把警告推离视口。
    echo_text="$buf"
    if (( ${#buf} > 10 )); then echo_text="${buf: -10}"; fi
    if (( ${UI_PINNED:-0} )); then
      _ui_bottom "$w" "$prompt [${remaining}s] ${echo_text//[[:cntrl:]]/}"
    else
      printf '\r\033[K%s%s [%3ds]%s %s' "$C_YEL" "$prompt" "$remaining" "$C_RST" "${echo_text//[[:cntrl:]]/}"
    fi
    if IFS= read -r -s -t 1 -n 1 ch; then
      case "$ch" in
        '')            (( ${UI_PINNED:-0} )) || printf '\n'; printf -v "$__var" '%s' "$buf"; return 0 ;;
        $'\177'|$'\b') buf="${buf%?}" ;;
        v|V)
          if [[ -n "$viewer" && -z "$buf" ]]; then
            "$viewer" "$((start + timeout))" || return 1
          else
            buf+="$ch"
          fi
          ;;
        *)             buf+="$ch" ;;
      esac
    fi
  done
}

# ---------------------------------------------------------------- 菜单的倒计时循环
# menu_pick <默认键> <超时秒> <最大键> <倒计时提示语> [最小键=1] -> 打印选中的键
menu_pick() {
  local default_key="$1" timeout="$2" maxkey="$3" hint="$4" minkey="${5:-1}"
  local key start now remaining seq="" LC_ALL=C selected="$default_key" frame="${6:-}"
  start=$(date +%s)
  while :; do
    now=$(date +%s)
    remaining=$(( timeout - (now - start) ))
    if ui_is_unicode; then
      _ui_bottom "$(panel_width)" "  $hint  [${remaining}s]" >&2
    fi
    if (( remaining <= 0 )); then ui_is_unicode || printf '\n' >&2; printf '%s' "$default_key"; return 0; fi
    if ! ui_is_unicode; then
      printf '\r\033[K  %s%s in %2ds%s' "$C_YEL" "$hint" "$remaining" "$C_RST" >&2
    fi
    if IFS= read -r -s -t 1 -n 1 key; then
      # 按字节跟踪 CSI/SS3，跨 read 超时仍保留状态，直到终止字节。
      case "$seq" in
        "")
          case "$key" in
            [0-9]) (( key >= minkey && key <= maxkey )) && { ui_is_unicode || printf '\n' >&2; printf '%s' "$key"; return 0; } ;;
            ''|$'\r') ui_is_unicode || printf '\n' >&2; printf '%s' "$selected"; return 0 ;;
            $'\033') seq=esc ;;
          esac
          ;;
        esc)
          seq=""
          [[ "$key" == '[' || "$key" == O ]] && seq=prefix
          ;;
        prefix|params|intermediate)
          case "$key" in
            [' '-/]) seq=intermediate; continue ;;
            [0-?]) [[ "$seq" == intermediate ]] || seq=params; continue ;;
          esac
          # 只响应没有参数和中间字节的 A/B，其余终止字节整键丢弃。
          if [[ "$seq" != prefix ]]; then seq=""; continue; fi
          seq=""
          case "$key" in
            A) selected=$((selected - 1)); (( selected < minkey )) && selected="$maxkey" ;;
            B) selected=$((selected + 1)); (( selected > maxkey )) && selected="$minkey" ;;
            *) continue ;;
          esac
          [[ -z "$frame" ]] || _menu_draw "$frame" "$selected" >&2
          ;;
      esac
    fi
  done
}

# 只变更选项行首的指针，避免把说明里的 [6] 当作可选行。
_menu_draw() {
  local frame="$1" selected="$2" line plain body=""
  local sgr=$'\033''\[[0-9;]*[mK]'
  screen_home
  screen_end
  while IFS= read -r line; do
    plain="$line"
    while [[ "$plain" =~ $sgr ]]; do plain="${plain/"${BASH_REMATCH[0]}"/}"; done
    if [[ "$plain" == "▎  [$selected]"* || "$plain" == "   [$selected]"* ]]; then
      line="${line/  /> }"
      if [[ -n "${PC[band]}" ]]; then
        line="${line%"${PC[eol]}"}"
        line="${PC[band]}${line//"${PC[rst]}"/"${PC[rst]}${PC[band]}"}${PC[rst]}${PC[eol]}"
      fi
    fi
    body+="$line"$'\n'
  done <<< "$frame"
  _ui_body "${body%$'\n'}" "$((ROWS - 1))"
}

_gpu_preload_status() {
  local file="${KLBURN_GPU_PRELOAD_STATE:-/run/klburn/gpu-preload.state}"
  local key val state=unknown cards="?" usable="?" pm="?" detail="" zh en
  if [[ -r "$file" ]]; then
    while IFS='=' read -r key val || [[ -n "$key" ]]; do
      case "$key" in
        STATE) state="$val" ;;
        CARDS) cards="$val" ;;
        USABLE) usable="$val" ;;
        PM) pm="$val" ;;
        DETAIL) detail="$val" ;;
      esac
    done < "$file"
  fi
  case "$state" in
    ready) zh=就绪; en=ready ;;
    disabled) zh=未启用; en=disabled ;;
    no_gpu) zh=未检测到显卡; en="no GPU" ;;
    loading) zh=加载中; en=loading ;;
    failed) zh=加载失败; en=failed ;;
    *) zh=暂无预加载状态; en=unknown ;;
  esac
  if ui_is_cjk; then
    case "$detail" in
      nvidia_modprobe_failed) zh+="（内核模块加载失败）" ;;
      nvidia_smi_failed) zh+="（nvidia-smi 查询失败）" ;;
      nvidia_smi_missing) zh+="（缺少 nvidia-smi）" ;;
      no_usable_gpu) zh+="（无可用显卡）" ;;
    esac
    case "$pm" in 1) pm=开启 ;; 0) pm=关闭 ;; *) pm=未知 ;; esac
    printf '  NVIDIA 驱动：%s  可用 %s  持久模式 %s\n' "$zh" "$(ascii_clean "$usable/$cards")" "$pm"
  else
    [[ "$state" == failed ]] || detail=""
    printf '  NVIDIA driver: %s  usable %s  PM %s%s\n' "$en" "$(ascii_clean "$usable/$cards")" "$(ascii_clean "$pm")" "${detail:+  $(ascii_clean "$detail")}"
  fi
}

# 启动菜单和收尾菜单共用；直接接控制台，不能放进命令替换或日志管道。
maintenance_shell() {
  ui_stage_end
  ui_is_unicode && screen_home
  _gpu_preload_status
  printf '  %s\n' "$(ui_t shell_hint_1)"
  printf '  %s\n' "$(ui_t shell_hint_2)"
  console_quiet_off
  /bin/bash -i || true
  console_quiet_on
}

_select_scope_cjk_rows() {
  local w="${1:-$(panel_width)}"
  KLB_W="$w" KLB_COLOR="${_PANEL_COLOR_ACTIVE:-0}" KLB_FBTERM="${FBTERM_DISPLAY:-0}" \
    python3 - <<'PY'
import os, sys, unicodedata

W = max(60, int(os.environ.get("KLB_W", "80")))
COLOR = os.environ.get("KLB_COLOR", "0") == "1"
FB = os.environ.get("KLB_FBTERM", "0") == "1"

HAIR = "―" if FB else "─"
RAIL = "▎"
DOT = "●"
MID = "·"

if COLOR:
    C_RAIL = "\033[1;36m"
    C_RAIL_OK = "\033[1;32m"
    C_RAIL_DIM = "\033[1;30m"
    C_SEP = "\033[1;30m"
    C_HDR = "\033[1;36m"
    C_KEY = "\033[1;36m"
    C_KEY_DIM = "\033[1;30m"
    C_BRI = "\033[1;37m"
    C_SLV = "\033[37m"
    C_OK = "\033[1;32m"
    C_DIM = "\033[1;30m"
    RST = "\033[0m"
    EOL = "\033[K"
else:
    C_RAIL = C_RAIL_OK = C_RAIL_DIM = C_SEP = C_HDR = C_KEY = C_KEY_DIM = ""
    C_BRI = C_SLV = C_OK = C_DIM = RST = EOL = ""

def cw(c):
    return 2 if unicodedata.east_asian_width(c) in ("W", "F") else 1

def dw(s):
    return sum(cw(c) for c in s)

def pad(s, target):
    out, cur = [], 0
    for ch in s:
        w = cw(ch)
        if cur + w > target:
            break
        out.append(ch)
        cur += w
    return "".join(out) + (" " * max(0, target - cur))

def line_lr(left_txt, left_col, right_txt, right_col, rail_col=C_RAIL):
    inner = W - 1
    lw, rw = dw(left_txt), dw(right_txt)
    gap = max(1, inner - lw - rw - 1)
    if lw + rw + 2 <= inner:
        body = f"{left_col}{left_txt}{RST}{' ' * gap}{right_col}{right_txt}{RST} "
    else:
        body = f"{left_col}{pad(left_txt, inner)}{RST}"
    sys.stdout.write(f"{rail_col}{RAIL}{RST}{body}{EOL}\n")

def emit_rule():
    sys.stdout.write(f"{C_SEP}{HAIR * W}{RST}{EOL}\n")

def emit_subrule():
    sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST} {C_SEP}{HAIR * max(10, W - 3)}{RST}{EOL}\n")

emit_rule()
sys.stdout.write(f"{EOL}\n")
line_lr(" 选择测试范围", C_HDR, f"默认 [1] 全量老化测试", C_OK, C_RAIL)
emit_subrule()

items = [
    ("1", "全量老化测试", f"{DOT} 默认", C_OK, "采集、核对及 CPU / 内存 / GPU 压测", True),
    ("2", "CPU 专项",     "",           "",   "处理器满载压力测试与计算正确性校验", False),
    ("3", "内存专项",     "",           "",   "内存读写校验与 ECC 复查", False),
    ("4", "显卡专项",     "",           "",   "显卡满载测试与状态复查", False),
    ("5", "硬盘专项",     "",           "",   "硬盘读写测试（写入前仍须双道确认）", False),
    ("6", "仅导出信息",   "只读",       C_HDR,"只读硬件清单与配置核对", False),
]

for key, title, badge, bcol, desc, is_def in items:
    rcol = C_RAIL_OK if is_def else C_RAIL
    tcol = C_BRI if is_def else C_BRI
    dcol = C_BRI if is_def else C_SLV
    badge_s = f"{bcol}{pad(badge, 8)}{RST}" if badge else (" " * 8)
    desc_max = max(12, W - 1 - 2 - 3 - 2 - 14 - 2 - 8 - 2 - 1)
    sys.stdout.write(
        f"{rcol}{RAIL}{RST}  {C_KEY}[{key}]{RST}  {tcol}{pad(title, 14)}{RST}  "
        f"{badge_s}  {dcol}{pad(desc, desc_max)}{RST}{EOL}\n"
    )

emit_subrule()
desc0_max = max(12, W - 1 - 2 - 3 - 2 - 14 - 2 - 8 - 2 - 1)
sys.stdout.write(
    f"{C_RAIL_DIM}{RAIL}{RST}  {C_KEY_DIM}[0]{RST}  {C_SLV}{pad('维护终端', 14)}{RST}  "
    f"{C_DIM}{pad('运维', 8)}{RST}  {C_DIM}{pad('进入 root 命令行，输入 exit 返回', desc0_max)}{RST}{EOL}\n"
)

sys.stdout.write(f"{EOL}\n")
sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST} {C_SLV}现场说明{RST}{EOL}\n")
sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST}   {C_DIM}{MID}{RST} {C_SLV}[6] 仅读取硬件信息，跳过网卡自检、网络探测及压力测试。{RST}{EOL}\n")
sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST}   {C_DIM}{MID}{RST} {C_SLV}范围外的部件不测试、不判定，报告和目录名标明范围。{RST}{EOL}\n")
emit_rule()
PY
}

_select_duration_cjk_rows() {
  local w="${1:-$(panel_width)}" scope_lbl="$2" note1="$3" note2="${4:-}"
  KLB_W="$w" KLB_COLOR="${_PANEL_COLOR_ACTIVE:-0}" KLB_FBTERM="${FBTERM_DISPLAY:-0}" \
    KLB_SCOPE_LBL="$scope_lbl" KLB_NOTE1="$note1" KLB_NOTE2="$note2" \
    python3 - <<'PY'
import os, sys, unicodedata

W = max(60, int(os.environ.get("KLB_W", "80")))
COLOR = os.environ.get("KLB_COLOR", "0") == "1"
FB = os.environ.get("KLB_FBTERM", "0") == "1"
SCOPE_LBL = os.environ.get("KLB_SCOPE_LBL", "全量老化测试")
NOTE1 = os.environ.get("KLB_NOTE1", "")
NOTE2 = os.environ.get("KLB_NOTE2", "")

HAIR = "―" if FB else "─"
RAIL = "▎"
DOT = "●"
MID = "·"

if COLOR:
    C_RAIL = "\033[1;36m"
    C_RAIL_OK = "\033[1;32m"
    C_RAIL_DIM = "\033[1;30m"
    C_SEP = "\033[1;30m"
    C_HDR = "\033[1;36m"
    C_KEY = "\033[1;36m"
    C_BRI = "\033[1;37m"
    C_SLV = "\033[37m"
    C_OK = "\033[1;32m"
    C_DIM = "\033[1;30m"
    RST = "\033[0m"
    EOL = "\033[K"
else:
    C_RAIL = C_RAIL_OK = C_RAIL_DIM = C_SEP = C_HDR = C_KEY = ""
    C_BRI = C_SLV = C_OK = C_DIM = RST = EOL = ""

def cw(c):
    return 2 if unicodedata.east_asian_width(c) in ("W", "F") else 1

def dw(s):
    return sum(cw(c) for c in s)

def pad(s, target):
    out, cur = [], 0
    for ch in s:
        w = cw(ch)
        if cur + w > target:
            break
        out.append(ch)
        cur += w
    return "".join(out) + (" " * max(0, target - cur))

def emit_rule():
    sys.stdout.write(f"{C_SEP}{HAIR * W}{RST}{EOL}\n")

def emit_subrule():
    sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST} {C_SEP}{HAIR * max(10, W - 3)}{RST}{EOL}\n")

emit_rule()
sys.stdout.write(f"{EOL}\n")

left_a = " 选择压测时长"
left_b = f"  {MID}  范围：{SCOPE_LBL}"
right_txt = "默认 [2] 标准 30 分钟"
inner = W - 1
lw = dw(left_a) + dw(left_b)
rw = dw(right_txt)
gap = max(1, inner - lw - rw - 1)
if lw + rw + 2 <= inner:
    sys.stdout.write(
        f"{C_RAIL}{RAIL}{RST}{C_HDR}{left_a}{RST}{C_SLV}{left_b}{RST}"
        f"{' ' * gap}{C_OK}{right_txt}{RST} {EOL}\n"
    )
else:
    sys.stdout.write(f"{C_RAIL}{RAIL}{RST}{C_HDR}{pad(left_a, inner)}{RST}{EOL}\n")

emit_subrule()

rows = [
    ("1", "快速", "10 分钟", "",           "",   "快速冒烟", False),
    ("2", "标准", "30 分钟", f"{DOT} 默认", C_OK, "标准出厂老化", True),
    ("3", "加长", "1 小时",  "",           "",   "延长稳定性验证", False),
    ("4", "长测", "2 小时",  "",           "",   "完整老化", False),
    ("5", "深度", "4 小时",  "",           "",   "深度热稳定验证", False),
    ("6", "耐久", "8 小时",  "",           "",   "通宵老化", False),
]

for key, tier, dur, badge, bcol, desc, is_def in rows:
    rcol = C_RAIL_OK if is_def else C_RAIL
    tcol = C_BRI
    dcol = C_BRI if is_def else C_SLV
    badge_s = f"{bcol}{pad(badge, 8)}{RST}" if badge else (" " * 8)
    desc_max = max(12, W - 1 - 2 - 3 - 2 - 8 - 2 - 10 - 2 - 8 - 2 - 1)
    sys.stdout.write(
        f"{rcol}{RAIL}{RST}  {C_KEY}[{key}]{RST}  {tcol}{pad(tier, 8)}{RST}  "
        f"{dcol}{pad(dur, 10)}{RST}  {badge_s}  {dcol}{pad(desc, desc_max)}{RST}{EOL}\n"
    )

sys.stdout.write(f"{EOL}\n")
sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST} {C_SLV}压测说明{RST}{EOL}\n")
if NOTE1:
    sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST}   {C_DIM}{MID}{RST} {C_SLV}{NOTE1}{RST}{EOL}\n")
if NOTE2:
    sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST}   {C_DIM}{MID}{RST} {C_SLV}{NOTE2}{RST}{EOL}\n")
emit_rule()
PY
}

# ---------------------------------------------------------------- 测试范围菜单
# 结果写到全局 KLB_SCOPE（full / cpu / mem / gpu / disk / info）。
select_scope() {
  local chosen w frame BRAND_COMPACT=1

  while :; do
    w="$(panel_width)"
    frame="$(
      brand_bar "$w" "$(ui_t hdr_select_scope)"
      if ui_is_cjk; then
        _select_scope_cjk_rows "$w"
      else
        box_rule "$w"
        printf '\n'
        box_row3 "$w" "$(ui_t sec_select_scope)" "" 'Default: [1] FULL BURN-IN'
        box_sep "$w"
        printf '   %s[1]%s  FULL BURN-IN     CPU, memory, GPU; no disk writes\n' "$C_CYN$C_BLD" "$C_RST"
        printf '   %s[2]%s  CPU ONLY         CPU stress + computation validation\n'             "$C_CYN$C_BLD" "$C_RST"
        printf '   %s[3]%s  MEMORY ONLY      memory stress + ECC re-check\n'                    "$C_CYN$C_BLD" "$C_RST"
        printf '   %s[4]%s  GPU ONLY         GPU stress + vendor diagnostics\n'                 "$C_CYN$C_BLD" "$C_RST"
        printf '   %s[5]%s  DISK ONLY        disk stress; asks before writing\n'         "$C_CYN$C_BLD" "$C_RST"
        printf '   %s[6]%s  INVENTORY ONLY   read-only inventory; no tests\n'   "$C_CYN$C_BLD" "$C_RST"
        box_sep "$w"
        printf '   %s[0]%s  SHELL            root shell; exit to return\n'       "$C_GRY" "$C_RST"
        printf '\n'
        printf '   %s%s%s\n' "$C_GRY" "$(ui_t scope_note_1)" "$C_RST"
        printf '   %s%s%s\n' "$C_GRY" "$(ui_t scope_note_2)" "$C_RST"
        box_rule "$w"
      fi
    )"
    _menu_draw "$frame" 1
    {
      chosen="$(menu_pick 1 "${SCOPE_MENU_TIMEOUT:-60}" 6 "$(ui_t scope_prompt)" 0 "$frame" 2>&3)"
    } 3>&1

    case "$chosen" in
      0) maintenance_shell; continue ;;
      2) KLB_SCOPE="cpu"  ;; 3) KLB_SCOPE="mem"  ;; 4) KLB_SCOPE="gpu" ;;
      5) KLB_SCOPE="disk" ;; 6) KLB_SCOPE="info" ;; *) KLB_SCOPE="full" ;;
    esac
    ui_is_unicode && return 0
    printf '  %s==> %s%s\n\n' "$C_CYN$C_BLD" "$(ui_scope_label "$KLB_SCOPE")" "$C_RST"
    return 0
  done
}

# ---------------------------------------------------------------- 时长选择菜单
# 结果写到全局 DURATION_PROFILE / DURATION_SECONDS
select_duration() {
  local chosen w frame BRAND_COMPACT=1 note1="" note2=""
  w="$(panel_width)"

  case "${KLB_SCOPE:-full}" in
    cpu)  note1="$(ui_t dur_note_cpu)" ;;
    mem)  note1="$(ui_t dur_note_mem)" ;;
    gpu)  note1="$(ui_t dur_note_gpu)" ;;
    disk) note1="$(ui_t dur_note_disk)" ;;
    *)    note1="$(ui_t dur_note_full_1)"; note2="$(ui_t dur_note_full_2)" ;;
  esac

  frame="$(
    brand_bar "$w" "$(ui_t hdr_select_duration)"
    if ui_is_cjk; then
      _select_duration_cjk_rows "$w" "$(ui_scope_label "${KLB_SCOPE:-full}")" "$note1" "$note2"
    else
      box_rule "$w"
      printf '\n'
      box_row3 "$w" "$(ui_t sec_select_duration)" "" 'Default: [2] STANDARD'
      box_sep "$w"
      printf '   %s[1]%s  QUICK       10 minutes   (smoke test)\n'       "$C_CYN$C_BLD" "$C_RST"
      printf '   %s[2]%s  STANDARD    30 minutes   (default)\n'          "$C_CYN$C_BLD" "$C_RST"
      printf '   %s[3]%s  EXTENDED     1 hour\n'                         "$C_CYN$C_BLD" "$C_RST"
      printf '   %s[4]%s  LONG         2 hours     (full burn-in)\n'     "$C_CYN$C_BLD" "$C_RST"
      printf '   %s[5]%s  SOAK         4 hours\n'                        "$C_CYN$C_BLD" "$C_RST"
      printf '   %s[6]%s  ENDURANCE    8 hours     (overnight)\n'        "$C_CYN$C_BLD" "$C_RST"
      printf '\n'
      printf '   %s%s%s\n' "$C_GRY" "$note1" "$C_RST"
      [[ -n "$note2" ]] && printf '   %s%s%s\n' "$C_GRY" "$note2" "$C_RST"
      box_rule "$w"
    fi
  )"
  _menu_draw "$frame" 2
  {
    chosen="$(menu_pick 2 "${DURATION_MENU_TIMEOUT:-30}" 6 "$(ui_t dur_prompt)" 1 "$frame" 2>&3)"
  } 3>&1

  _select_duration_apply "$chosen"
}

# 键 -> 档位。单独一个函数，好让 tests 直接断言这张表。
_select_duration_apply() {
  local chosen="${1:-2}"
  case "$chosen" in
    1) DURATION_PROFILE="QUICK";     DURATION_SECONDS=600 ;;
    3) DURATION_PROFILE="EXTENDED";  DURATION_SECONDS=3600 ;;
    4) DURATION_PROFILE="LONG";      DURATION_SECONDS=7200 ;;
    5) DURATION_PROFILE="SOAK";      DURATION_SECONDS=14400 ;;
    6) DURATION_PROFILE="ENDURANCE"; DURATION_SECONDS=28800 ;;
    *) DURATION_PROFILE="STANDARD";  DURATION_SECONDS=1800 ;;
  esac
  ui_is_unicode && return 0
  printf '  %s==> %s (%s total stress time)%s\n\n' \
    "$C_CYN$C_BLD" "$DURATION_PROFILE" "$(fmt_dur "$DURATION_SECONDS")" "$C_RST"
}

# ---------------------------------------------------------------- 最终结论大字
# verdict_banner <PASS|FAIL> [范围]
# info 档绝不打绿色 PASS 大字，换成冷青色 INFO。
verdict_banner() {
  local verdict="$1" scope="${2:-${KLB_SCOPE:-full}}"
  [[ "$scope" == "info" && "$verdict" == "PASS" ]] && verdict="INFO"
  if ui_is_unicode; then
    local w; w="$(panel_width)"
    KLB_W="$w" KLB_ROWS="${ROWS:-25}" KLB_VERDICT="$verdict" KLB_SCOPE_V="$scope" \
    KLB_SCOPE_LBL="$(ui_scope_label "$scope")" KLB_LANG="$(ui_lang)" \
    KLB_COLOR="${_PANEL_COLOR_ACTIVE:-0}" KLB_FBTERM="${FBTERM_DISPLAY:-0}" \
    KLB_INFO1="$(ui_t info_banner_1)" KLB_INFO2="$(ui_t info_banner_2)" \
      python3 - <<'PY'
import os, sys, unicodedata

W = max(60, int(os.environ.get("KLB_W", "80")))
ROWS = int(os.environ.get("KLB_ROWS", "25"))
VERDICT = os.environ.get("KLB_VERDICT", "FAIL")
SCOPE = os.environ.get("KLB_SCOPE_V", "full")
SCOPE_LBL = os.environ.get("KLB_SCOPE_LBL", SCOPE)
ZH = os.environ.get("KLB_LANG", "en") == "zh"
COLOR = os.environ.get("KLB_COLOR", "0") == "1"
FB = os.environ.get("KLB_FBTERM", "0") == "1"
INFO1 = os.environ.get("KLB_INFO1", "")
INFO2 = os.environ.get("KLB_INFO2", "")

HAIR = "―" if FB else "─"
RAIL = "▎"
DOT = "●"
MID = "·"
ROOMY = (ROWS >= 28)

if COLOR:
    C_SEP = "\033[1;30m"
    C_OK = "\033[1;32m"
    C_BAD = "\033[1;31m"
    C_CYN = "\033[1;36m"
    C_YEL = "\033[1;33m"
    C_BRI = "\033[1;37m"
    C_SLV = "\033[37m"
    RST = "\033[0m"
    EOL = "\033[K"
else:
    C_SEP = C_OK = C_BAD = C_CYN = C_YEL = C_BRI = C_SLV = RST = EOL = ""

def cw(c):
    return 2 if unicodedata.east_asian_width(c) in ("W", "F") else 1

def trunc(s, lim):
    out, cur = [], 0
    for ch in s:
        w = cw(ch)
        if cur + w > lim:
            break
        out.append(ch)
        cur += w
    return "".join(out)

ART = {
    "PASS": [
        "█████   █████   ██████  ██████",
        "█    █ █     █ █       █      ",
        "█████  ███████  █████   █████ ",
        "█      █     █       █       █",
        "█      █     █ ██████  ██████ ",
    ],
    "FAIL": [
        "██████  █████  ███ █     ",
        "█      █     █  █  █     ",
        "█████  ███████  █  █     ",
        "█      █     █  █  █     ",
        "█      █     █ ███ ██████",
    ],
    "INFO": [
        "███ █    █ ██████  █████ ",
        " █  ██   █ █      █     █",
        " █  █ █  █ █████  █     █",
        " █  █  █ █ █      █     █",
        "███ █   ██ █       █████ ",
    ],
}

art = ART.get(VERDICT, ART["FAIL"])
if VERDICT == "PASS":
    ac = C_OK
    side = (
        [
            (f"{DOT}  测试通过 {MID} 未发现硬件故障", C_OK),
            (f"测试范围：{SCOPE_LBL}", C_BRI),
            ("注：本报告仅针对内存，不代表整机其余部件" if SCOPE == "mem"
             else ("全量采集、核对与并发老化测试已完成" if SCOPE == "full"
                   else "注：范围之外的部件未测试、不参与判定"), C_SLV),
        ] if ZH else [
            (f"{DOT}  TEST PASSED {MID} NO HARDWARE FAULT", C_OK),
            (f"Scope: {SCOPE_LBL}", C_BRI),
            ("Memory-only scope; other subsystems not tested" if SCOPE == "mem"
             else ("Full hardware burn-in completed" if SCOPE == "full"
                   else "Parts outside scope were not tested"), C_SLV),
        ]
    )
elif VERDICT == "INFO":
    ac = C_CYN
    side = [
        (f"{DOT}  仅硬件信息采集" if ZH else f"{DOT}  INVENTORY ONLY", C_CYN),
        (INFO1, C_YEL),
        (INFO2, C_YEL),
    ]
else:
    ac = C_BAD
    side = (
        [
            (f"{DOT}  测试未通过 {MID} 存在硬件异常", C_BAD),
            (f"测试范围：{SCOPE_LBL}", C_BRI),
            ("注：本报告仅针对内存，不代表整机其余部件" if SCOPE == "mem"
             else "请查看下方异常项与完整检测报告", C_SLV),
        ] if ZH else [
            (f"{DOT}  TEST FAILED {MID} HARDWARE FAULT DETECTED", C_BAD),
            (f"Scope: {SCOPE_LBL}", C_BRI),
            ("Memory-only scope; other subsystems not tested" if SCOPE == "mem"
             else "Review attention items below and full report", C_SLV),
        ]
    )

sys.stdout.write(f"{C_SEP}{HAIR * W}{RST}{EOL}\n")
if ROOMY:
    sys.stdout.write(f"{EOL}\n")

art_w = len(art[0])
gap = "    " if W >= 100 else "  "
side_avail = max(10, W - 1 - 2 - art_w - len(gap) - 1)
if W < 80:
    if VERDICT == "INFO":
        side[1:] = [("本轮未进行老化压力测试" if ZH else "No stress tests were run", C_YEL),
                    ("仅供核对配置，不代表合格" if ZH else "This is NOT a pass", C_YEL)]
    elif SCOPE == "mem":
        side[2] = ("本报告仅针对内存" if ZH else "Only memory was tested", C_SLV)
    elif VERDICT == "FAIL":
        side[2] = ("请查看下方异常项与完整报告" if ZH else "See issues and report", C_SLV)
    elif SCOPE == "full":
        side[2] = ("全量老化测试已完成" if ZH else "Full burn-in completed", C_SLV)
    else:
        side[2] = ("范围外部件未测，不参与判定" if ZH else "Other parts not tested", C_SLV)
side_map = {1: side[0], 2: side[1], 3: side[2]}

for idx, row in enumerate(art):
    s_txt, s_col = side_map.get(idx, ("", ""))
    if s_txt:
        s_txt = trunc(s_txt, side_avail)
        sys.stdout.write(f"{ac}{RAIL}{RST}  {ac}{row}{RST}{gap}{s_col}{s_txt}{RST}{EOL}\n")
    else:
        sys.stdout.write(f"{ac}{RAIL}{RST}  {ac}{row}{RST}{EOL}\n")
if ROOMY:
    sys.stdout.write(f"{EOL}\n")
PY
    return 0
  fi

  case "$verdict" in
    INFO)
      printf '%s' "$C_CYN$C_BLD"
      cat <<'EOF'
  ######## ##    ## ########  ######
     ##    ###   ## ##       ##    ##
     ##    ####  ## ##       ##    ##
     ##    ## ## ## ######   ##    ##
     ##    ##  #### ##       ##    ##
     ##    ##   ### ##       ##    ##
  ######## ##    ## ##        ######
EOF
      printf '%s' "$C_RST"
      printf '  %s%s%s\n' "$C_YEL$C_BLD" "$(ui_t info_banner_1)" "$C_RST"
      printf '  %s%s%s\n' "$C_YEL" "$(ui_t info_banner_2)" "$C_RST"
      return 0
      ;;
    PASS)
      printf '%s' "$C_GRN$C_BLD"
      cat <<'EOF'
  ########    ###     ######   ######
  ##     ##  ## ##   ##    ## ##    ##
  ##     ## ##   ##  ##       ##
  ########  ##   ##   ######   ######
  ##        #########       ##       ##
  ##        ##     ## ##    ## ##    ##
  ##        ##     ##  ######   ######
EOF
      ;;
    *)
      printf '%s' "$C_RED$C_BLD"
      cat <<'EOF'
  ########    ###    #### ##
  ##         ## ##    ##  ##
  ##        ##   ##   ##  ##
  ######   ##     ##  ##  ##
  ##       #########  ##  ##
  ##       ##     ##  ##  ##
  ##       ##     ## #### ########
EOF
      ;;
  esac
  printf '%s' "$C_RST"
}

# Snapshot while the USB is still mounted. Display at most two attention items;
# the report retains the complete detail. Paths and links must fit a 24-row VT.
completion_details() {
  local scope="$1" w usb="${DATA_OK:-0}" saved_txt=""
  w="$(panel_width)"
  if ! ui_is_unicode; then
    printf '  %s\n' "$(ui_scope_label "$scope")"
    if (( ${NO_RESULTS:-0} || ${MEM_ABORT:-0} )); then
      printf '  %s%s%s\n' "$C_YEL" "$(ui_t done_invalid)" "$C_RST"
    fi
    report_saved_line "$REPORT_HTML"
    python3 - "$RUN_DIR" "$w" "$(ui_lang)" "$usb" "${BASH_SOURCE[0]%/*}/../report" "$C_RED" "$C_YEL" "$C_RST" <<'PYDONE'
import json
import re
import sys
import unicodedata
from collections import Counter
from pathlib import Path

run, width, lang, usb, report, red, yellow, reset = sys.argv[1:]
width = int(width)
zh = lang == "zh"
run = Path(run)
sys.path.insert(0, report)
from customer_export import map_check_component

def fit(text):
    out, used = [], 0
    for ch in text:
        if not ch.isprintable() or (not zh and not ch.isascii()):
            continue
        used += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        if used > width:
            break
        out.append(ch)
    return "".join(out)

try:
    rows = [json.loads(line) for line in (run / "results.jsonl").read_text().splitlines() if line.strip()]
except (OSError, ValueError):
    rows = []
counts = Counter(row["status"] for row in rows)
print("  " + "    ".join(f"{status} {counts[status]}" for status in ("PASS", "FAIL", "WARN", "SKIP")))
folder = Path("out") / run.name if usb == "1" else run
path_line = "  " + str(folder) + "/"
print(path_line if fit(path_line) == path_line else fit("  " + str(folder.parent) + "/"))
if usb != "1":
    print("  临时存储：断电前请复制报告。" if zh else "  Temporary storage: copy reports before power-off.")
try:
    share = json.loads((run / "run_manifest.json").read_text()).get("share_url") or ""
except (OSError, ValueError):
    share = ""
if re.fullmatch(r"https?://[!-~]+", share):
    if len(share) <= 2 * width:
        for pos in range(0, len(share), width):
            print(share[pos:pos + width])
    else:
        print("  在线链接见 HTML 报告" if zh else "  Online link in HTML report")

issues = [row for status in ("FAIL", "WARN") for row in rows if row["status"] == status]
for row in issues[:2]:
    name = row.get("name") or ""
    if not name or name == row.get("id") or (not zh and not name.isascii()):
        component = map_check_component(row.get("id"))
        name = ({"system": "系统", "memory": "内存", "disk": "硬盘", "network": "网卡",
                 "gpu": "显卡", "psu": "电源"}.get(component, component.upper()) + "检测"
                if zh else component.upper() + " check")
    color = red if row["status"] == "FAIL" else yellow
    print(color + fit(f"  [{row['status']}] {name}") + reset)
if len(issues) > 2:
    extra = len(issues) - 2
    print(f"  另有 {extra} 项，详见报告" if zh else f"  {extra} more in report")
PYDONE
    return 0
  fi

  saved_txt="$(report_saved_line "${REPORT_HTML:-}" | sed 's/^[[:space:]]*//')"
  KLB_RUN="$RUN_DIR" KLB_W="$w" KLB_ROWS="${ROWS:-25}" KLB_LANG="$(ui_lang)" \
  KLB_USB="$usb" KLB_REPORT="${BASH_SOURCE[0]%/*}/../report" \
  KLB_COLOR="${_PANEL_COLOR_ACTIVE:-0}" KLB_FBTERM="${FBTERM_DISPLAY:-0}" \
  KLB_SAVED="$saved_txt" KLB_INVALID="$(( ${NO_RESULTS:-0} || ${MEM_ABORT:-0} ))" \
  KLB_INVALID_MSG="$(ui_t done_invalid)" \
    python3 - <<'PYDONE_UNI'
import json
import os
import re
import sys
import unicodedata
from collections import Counter
from pathlib import Path

run = Path(os.environ["KLB_RUN"])
width = max(60, int(os.environ["KLB_W"]))
rows_budget = int(os.environ.get("KLB_ROWS", "25"))
zh = os.environ.get("KLB_LANG", "en") == "zh"
usb = os.environ.get("KLB_USB", "0")
color = os.environ.get("KLB_COLOR", "0") == "1"
fb = os.environ.get("KLB_FBTERM", "0") == "1"
saved_txt = os.environ.get("KLB_SAVED", "").strip()
invalid = os.environ.get("KLB_INVALID", "0") == "1"
invalid_msg = os.environ.get("KLB_INVALID_MSG", "")
sys.path.insert(0, os.environ["KLB_REPORT"])
from customer_export import map_check_component

HAIR = "―" if fb else "─"
RAIL = "▎"
MID = "·"
ROOMY = (rows_budget >= 28)

if color:
    C_RAIL = "\033[1;36m"
    C_RAIL_DIM = "\033[1;30m"
    C_SEP = "\033[1;30m"
    C_HDR = "\033[1;36m"
    C_OK = "\033[1;32m"
    C_BAD = "\033[1;31m"
    C_WARN = "\033[1;33m"
    C_BRI = "\033[1;37m"
    C_SLV = "\033[37m"
    C_DIM = "\033[1;30m"
    RST = "\033[0m"
    EOL = "\033[K"
else:
    C_RAIL = C_RAIL_DIM = C_SEP = C_HDR = C_OK = C_BAD = C_WARN = ""
    C_BRI = C_SLV = C_DIM = RST = EOL = ""

def cw(c):
    return 2 if unicodedata.east_asian_width(c) in ("W", "F") else 1

def dw(s):
    return sum(cw(c) for c in s)

def fit_w(text, lim):
    out, used = [], 0
    for ch in text:
        if not ch.isprintable() or (not zh and not ch.isascii()):
            continue
        w = cw(ch)
        if used + w > lim:
            break
        out.append(ch)
        used += w
    return "".join(out)

try:
    rows = [json.loads(line) for line in (run / "results.jsonl").read_text().splitlines() if line.strip()]
except (OSError, ValueError):
    rows = []
counts = Counter(row["status"] for row in rows)

# Header row
hdr_l = " 测试汇总" if zh else " TEST SUMMARY"
hdr_r = saved_txt
inner = width - 1
if hdr_r and dw(hdr_l) + dw(hdr_r) + 2 <= inner:
    gap = inner - dw(hdr_l) - dw(hdr_r) - 1
    sys.stdout.write(f"{C_RAIL}{RAIL}{RST}{C_HDR}{hdr_l}{RST}{' ' * gap}{C_OK}{hdr_r}{RST} {EOL}\n")
else:
    sys.stdout.write(f"{C_RAIL}{RAIL}{RST}{C_HDR}{fit_w(hdr_l, inner)}{RST}{EOL}\n")

if ROOMY:
    sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST} {C_SEP}{HAIR * max(10, width - 3)}{RST}{EOL}\n")

# KPI strip
lbl_kpi = "  统计指标  " if zh else "  Metrics   "
labels = ("通过", "失败", "告警", "跳过") if zh else ("PASS", "FAIL", "WARN", "SKIP")
p_n, f_n, w_n, s_n = counts["PASS"], counts["FAIL"], counts["WARN"], counts["SKIP"]
kpi_sep = f"  {C_DIM}{MID}{RST}  "
p_col = C_OK if p_n > 0 else C_DIM
f_col = C_BAD if f_n > 0 else C_DIM
w_col = C_WARN if w_n > 0 else C_DIM
sys.stdout.write(
    f"{C_RAIL}{RAIL}{RST}{C_SLV}{lbl_kpi}{RST}"
    f"{p_col}{labels[0]} {p_n}{RST}{kpi_sep}"
    f"{f_col}{labels[1]} {f_n}{RST}{kpi_sep}"
    f"{w_col}{labels[2]} {w_n}{RST}{kpi_sep}"
    f"{C_DIM}{labels[3]} {s_n}{RST}{EOL}\n"
)

# Report path
lbl_dir = "  报告目录  " if zh else "  Report    "
folder = Path("out") / run.name if usb == "1" else run
path_s = str(folder) + "/"
path_lim = max(12, inner - dw(lbl_dir))
if dw(path_s) > path_lim:
    path_s = fit_w(str(folder.parent) + "/", path_lim)
sys.stdout.write(f"{C_RAIL}{RAIL}{RST}{C_SLV}{lbl_dir}{RST}{C_BRI}{path_s}{RST}{EOL}\n")

if invalid and invalid_msg:
    lbl_inv = "  状态提醒  " if zh else "  Notice    "
    sys.stdout.write(f"{C_WARN}{RAIL}{RST}{C_SLV}{lbl_inv}{RST}{C_WARN}{fit_w(invalid_msg, max(10, inner - dw(lbl_inv)))}{RST}{EOL}\n")

if usb != "1":
    lbl_usb = "  存储提醒  " if zh else "  Storage   "
    msg_usb = "临时存储：断电前请复制报告。" if zh else "Temporary storage: copy reports before power-off."
    sys.stdout.write(f"{C_WARN}{RAIL}{RST}{C_SLV}{lbl_usb}{RST}{C_WARN}{fit_w(msg_usb, max(10, inner - dw(lbl_usb)))}{RST}{EOL}\n")

try:
    share = json.loads((run / "run_manifest.json").read_text()).get("share_url") or ""
except (OSError, ValueError):
    share = ""
if re.fullmatch(r"https?://[!-~]+", share):
    lbl_url = "  在线链接  " if zh else "  Link      "
    url_lim = max(12, inner - dw(lbl_url))
    if len(share) <= url_lim:
        sys.stdout.write(f"{C_RAIL}{RAIL}{RST}{C_SLV}{lbl_url}{RST}{C_HDR}{share}{RST}{EOL}\n")
    elif len(share) <= 2 * width:
        for pos in range(0, len(share), width):
            sys.stdout.write(f"{C_HDR}{share[pos:pos + width]}{RST}{EOL}\n")
    else:
        msg_u = "在线链接见 HTML 报告" if zh else "Online link in HTML report"
        sys.stdout.write(f"{C_RAIL}{RAIL}{RST}{C_SLV}{lbl_url}{RST}{C_SLV}{msg_u}{RST}{EOL}\n")

# Attention items (at most 2)
issues = [row for status in ("FAIL", "WARN") for row in rows if row["status"] == status]
if issues:
    has_fail = any(r["status"] == "FAIL" for r in issues)
    att_rail = C_BAD if has_fail else C_WARN
    if ROOMY:
        sys.stdout.write(f"{EOL}\n")
        att_hdr = " 异常与告警项" if zh else " ATTENTION ITEMS"
        sys.stdout.write(f"{att_rail}{RAIL}{RST}{att_rail}{att_hdr}{RST}{EOL}\n")
        sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST} {C_SEP}{HAIR * max(10, width - 3)}{RST}{EOL}\n")
    for row in issues[:2]:
        name = row.get("name") or ""
        if not name or name == row.get("id") or (not zh and not name.isascii()):
            component = map_check_component(row.get("id"))
            name = ({"system": "系统", "memory": "内存", "disk": "硬盘", "network": "网卡",
                     "gpu": "显卡", "psu": "电源"}.get(component, component.upper()) + "检测"
                    if zh else component.upper() + " check")
        is_f = row["status"] == "FAIL"
        icol = C_BAD if is_f else C_WARN
        tag = ("[失败]" if is_f else "[告警]") if zh else f"[{row['status']}]"
        txt = fit_w(name, max(10, inner - 2 - dw(tag) - 2))
        sys.stdout.write(f"{icol}{RAIL}{RST}  {icol}{tag}{RST}  {C_BRI if is_f else C_SLV}{txt}{RST}{EOL}\n")
    if len(issues) > 2:
        extra = len(issues) - 2
        more_s = f"另有 {extra} 项，详见报告" if zh else f"{extra} more in report"
        sys.stdout.write(f"{C_RAIL_DIM}{RAIL}{RST}  {C_DIM}{more_s}{RST}{EOL}\n")
PYDONE_UNI
}

# completion_footer <full|mem>  -> 底部操作栏与提示
completion_footer() {
  local kind="${1:-full}" w keys
  w="$(panel_width)"
  keys="$(ui_t "done_keys_${kind}")"
  if ui_is_unicode; then
    box_rule "$w"
    if (( w < 66 )) && [[ "$kind" == full ]] && ui_is_cjk; then
      keys="[r] 重启  [p] 关机  [s] 维护  [t] 重测  [c] 清 SEL"
    elif (( w < 76 )) && [[ "$kind" == full ]] && ! ui_is_cjk; then
      keys="[r] Reboot  [p] Off  [s] Shell  [t] Retest  [c] Clear SEL"
    fi
    keys="$(_ui_fit_cols "$w" "  $keys")"
    if [[ -n "${PC[band]}" ]]; then
      printf '%s%s%s%s%s\n' "${PC[band]}" "${PC[bright]}" "$keys" "${PC[rst]}" "${PC[eol]}"
      printf '  %s%s > %s' "$C_YEL" "$(ui_t done_choice)" "$C_RST"
    elif (( _PANEL_COLOR_ACTIVE )); then
      local slv=$'\033[37m' styled k
      styled="${slv}${keys}"
      for k in r p s t c; do
        styled="${styled//\[$k\]/${PC[brand]}[$k]${PC[rst]}${slv}}"
      done
      printf '%s%s%s\n' "$styled" "${PC[rst]}" "${PC[eol]}"
      printf '  %s%s > %s' "$C_YEL" "$(ui_t done_choice)" "$C_RST"
    else
      printf '%s\n  %s > ' "$keys" "$(ui_t done_choice)"
    fi
  else
    printf '  %s\n  %s > ' "$keys" "$(ui_t done_choice)"
  fi
}

# ================================================================
# H2+ Open-Right Cold-Cyan 屏幕面板基元
# ================================================================

# 只留可打印 ASCII。控制字符、ESC、中文全部丢掉。
ascii_clean() { printf '%s' "$*" | LC_ALL=C tr -cd '\40-\176'; }

# 根据终端能力清洗内容：ASCII 模式严格只留可打印 ASCII；
# Unicode 模式保留可打印 UTF-8 字符，但仍剔除 ESC 与控制字符。
ui_clean() {
  if ui_is_unicode; then
    printf '%s' "$*" | LC_ALL=C tr -d '\000-\037\177'
  else
    ascii_clean "$*"
  fi
}

# 重复单个字符 n 次（兼容多字节 UTF-8 与 ASCII）。
_ui_repeat() {
  local ch="$1" n="${2:-0}"
  (( n > 0 )) || return 0
  if [[ ${#ch} -eq 1 && "$(LC_ALL=C printf '%s' "$ch" | wc -c | tr -d ' ')" -eq 1 ]]; then
    local pad
    printf -v pad '%*s' "$n" ''
    printf '%s' "${pad// /$ch}"
    return 0
  fi
  local out="" chunk="$ch" rem="$n"
  while (( rem > 0 )); do
    (( rem & 1 )) && out+="$chunk"
    rem=$(( rem >> 1 ))
    (( rem > 0 )) && chunk+="$chunk"
  done
  printf '%s' "$out"
}

# 计算并在需要时按显示宽度截断/右补空格到恰好 target 列。
# 纯 ASCII 快速路径零 fork；含多字节 UTF-8 时用 python3 按东亚字符宽度对齐。
_ui_fit_cols() {
  local target="$1" text="$2"
  if ! ui_is_unicode || [[ "$(LC_ALL=C printf '%s' "$text" | wc -c | tr -d ' ')" -eq "${#text}" ]]; then
    printf '%-*.*s' "$target" "$target" "$text"
    return 0
  fi
  python3 -c '
import sys, unicodedata
target = int(sys.argv[1])
s = sys.argv[2]
out, w = [], 0
for ch in s:
    cw = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    if w + cw > target:
        break
    out.append(ch)
    w += cw
sys.stdout.write("".join(out) + " " * (target - w))
' "$target" "$text"
}

_nlines() {
  local n; n="$(printf '%s\n' "${1:-}" | grep -c . || true)"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s' "$n"
}

# fbterm 宽屏留两列安全边距，普通终端沿用 80–120 列。
panel_width() {
  local w="${COLS:-80}"
  [[ "$w" =~ ^[0-9]+$ ]] || w=80
  if (( FBTERM_DISPLAY )); then
    (( w >= 100 )) && w=$((w - 2))
  else
    if (( w < 80 )) && ! ui_is_unicode; then w=80; fi
    (( w > 120 )) && w=120
  fi
  printf '%s' "$w"
}

# str_put <底串> <起始位置(0基)> <要盖上去的串> -> 新串
# 纯字符串操作，不 fork。越界一律裁掉，绝不让行变长。
str_put() {
  local base="$1" pos="$2" s="$3"
  [[ "$pos" =~ ^-?[0-9]+$ ]] || pos=0
  (( pos < 0 )) && pos=0
  local blen=${#base}
  (( pos >= blen )) && { printf '%s' "$base"; return; }
  (( pos + ${#s} > blen )) && s="${s:0:blen-pos}"
  printf '%s%s%s' "${base:0:pos}" "$s" "${base:pos+${#s}}"
}

# ---------------------------------------------------------------- Cold-Cyan 调色板
# 颜色只加在边框/样式层，绝不进未对齐内容串；PANEL_COLOR=0 时与 strip_ansi 完全一致。
# Unicode 模式使用 与 ASCII 共用 fbterm 支持的标准 16 色。
: "${PANEL_COLOR:=1}"
_PANEL_COLOR_ACTIVE=0
declare -A PC=()
panel_palette() {
  local on="${1:-0}"
  _PANEL_COLOR_ACTIVE=0
  PC=(
    [frame]="" [rule]="" [sep]="" [rst]="" [hdr]="" [th]="" [val]="" [bright]=""
    [ok]="" [warn]="" [bad]="" [dim]="" [none]="" [eol]=""
    [brand]="" [brandsub]="" [bar_fill]="" [bar_empty]="" [spark]=""
    [band]="" [sync_ok]="" [sync_busy]="" [sync_idle]=""
  )
  (( on )) || return 0
  [[ -n "${C_RST:-}" ]] || return 0
  _PANEL_COLOR_ACTIVE=1
  ui_is_unicode && PC[band]=$'\033[44m'
  PC[eol]=$'\033[K'
  PC[rst]="$C_RST"
  PC[brand]="$C_CYN$C_BLD"
  PC[brandsub]="$C_CYN"
  PC[frame]="$C_CYN"
  PC[rule]="$C_GRY"
  PC[sep]="$C_GRY"
  PC[hdr]="$C_BLD$C_CYN"
  PC[th]="$C_GRY"
  PC[val]=""
  PC[bright]=$'\033[1;37m'
  PC[ok]="$C_GRN"
  PC[warn]="$C_YEL"
  PC[bad]="$C_RED$C_BLD"
  PC[dim]="$C_GRY"
  PC[bar_fill]="$C_CYN"
  PC[bar_empty]="$C_GRY"
  PC[spark]="$C_CYN"
  PC[sync_ok]="$C_CYN"
  PC[sync_busy]="$C_YEL"
  PC[sync_idle]="$C_GRY"
}
panel_palette "$PANEL_COLOR"

# H2+ Open-Right 框线基元：无 +===+ / +---+，左侧冷青竖轨（▎ / |），右侧全开放
box_rule() {
  local w="${1:-80}"
  printf '%s%s%s%s\n' "${PC[rule]}" "$(_ui_repeat "$(_ui_hair)" "$w")" "${PC[rst]}" "${PC[eol]}"
}
box_sep() {
  local w="${1:-80}"
  printf '%s%s%s%s\n' "${PC[sep]}" "$(_ui_repeat "$(_ui_hair)" "$w")" "${PC[rst]}" "${PC[eol]}"
}

# box_row <宽> <内容> [颜色名]
# Open-Right：左侧 1 列 `▎`（ASCII 回退 `|`），右侧开放无竖线，总显示宽恰好 w 列。
box_row() {
  local w="${1:-80}" inner=$(( ${1:-80} - 1 )) s pad rail='|'
  ui_is_unicode && rail='▎'
  s="$(ui_clean "${2:-}")"
  pad="$(_ui_fit_cols "$inner" "$s")"
  printf '%s%s%s%s%s%s%s\n' \
    "${PC[frame]}" "$rail" "${PC[rst]}" "${PC[${3:-none}]-}" "$pad" \
    "${PC[rst]}" "${PC[eol]}"
}

# ---------------------------------------------------------------- 顶栏隐蔽同步状态
# 仅在内部构建且 telemetry.json 表明 upload.enabled==true 时返回状态键（ok / idle）：
#   ok   -> 联网中·同步启用（ASCII: * ONLINE）
#   idle -> 离线模式（ASCII: o OFFLINE）
# 公开开源构建（upload.enabled!=true）返回空串，顶栏不显示任何同步信息。
# 在线状态只看显式连通性：upload.online/connected==true 才算在线；二者都缺席时
# 才回退到 ack_seq>0（收到过服务端 ACK）。stage/queued 只是本地出队进度，
# 离线排队时 stage 也会 >=1，绝不能据此显示“联网中”。
_sync_dot_state() {
  local tf="${KLBURN_TELEMETRY_FILE:-${KLBURN_RUNTIME_DIR:-/run/klburn}/telemetry.json}"
  [[ -r "$tf" ]] || return 0
  if have jq; then
    jq -r '
      if (.upload.enabled // false) != true then ""
      elif (.upload.online == true) or (.upload.connected == true) then "ok"
      elif (.upload.online == false) or (.upload.connected == false) then "idle"
      elif ((.upload.ack_seq // 0) > 0) then "ok"
      else "idle"
      end' "$tf" 2>/dev/null || true
  fi
}

# 生成紧凑趋势折线（Unicode 用 ▁▂▃▄▅▆▇█，ASCII 回退用 . - = #）
_ui_sparkline() {
  local vals="$1"
  [[ -n "$vals" ]] || return 0
  local mode="ascii"
  ui_is_unicode && mode="utf8"
  awk -v mode="$mode" '
    BEGIN {
      if (mode == "utf8") { split("▁ ▂ ▃ ▄ ▅ ▆ ▇ █", g, " "); ng = 8 }
      else                { split(". - = #", g, " "); ng = 4 }
    }
    {
      n = split($0, a, /[, ]+/)
      m = 0
      for (i = 1; i <= n; i++) {
        if (a[i] ~ /^-?[0-9]+(\.[0-9]+)?$/) {
          v[++m] = a[i] + 0
          if (m == 1 || v[m] < lo) lo = v[m]
          if (m == 1 || v[m] > hi) hi = v[m]
        }
      }
      if (m == 0) exit
      span = hi - lo
      out = ""
      for (i = 1; i <= m; i++) {
        idx = (span < 1e-6) ? int((ng + 1) / 2) : (1 + int(((v[i] - lo) / span) * (ng - 1) + 0.5))
        if (idx < 1) idx = 1
        if (idx > ng) idx = ng
        out = out g[idx]
      }
      printf "%s", out
    }' <<< "$vals"
}

_ui_disp_width() {
  local s="$1"
  if ! ui_is_unicode || [[ "$(LC_ALL=C printf '%s' "$s" | wc -c | tr -d ' ')" -eq "${#s}" ]]; then
    printf '%d' "${#s}"
    return 0
  fi
  python3 -c 'import sys,unicodedata; print(sum(2 if unicodedata.east_asian_width(c) in ("W","F") else 1 for c in sys.argv[1]))' "$s"
}

# ---------------------------------------------------------------- 标题条
: "${BRAND_TAGLINE:=Server Factory Burn-in Test}"

_BRAND_ART=(
'  _  ___     ____                '
' | |/ / |   |  _ \ _   _ _ __ _ __ '
" | ' /| |   | |_) | | | | '__| '_ \\ "
' | . \| |___|  _ <| |_| | |  | | | |'
' |_|\_\_____|_| \_\\__,_|_|  |_| |_|'
)

if [[ "${BRAND_CUSTOM:-0}" == 1 ]]; then
  _BRAND_ART=("  ${PRODUCT_NAME:-KLBurn} [CUSTOM]")
fi

: "${BRAND_COMPACT:=0}"
brand_rows() {
  if (( FBTERM_DISPLAY || ROWS < 28 || BRAND_COMPACT )) || ui_is_unicode; then printf 1
  else printf '%s' $(( ${#_BRAND_ART[@]} + 1 )); fi
}

brand_fit() {
  BRAND_COMPACT=0
  (( ${1:-0} + $(brand_rows) > ROWS )) && BRAND_COMPACT=1
  return 0
}

# brand_bar <宽> [右侧文字]
# 冷青品牌标题条；仅内部构建启用同步时于右上角显示静默状态（● 联网中·同步启用 / ○ 离线模式）。
brand_bar() {
  local w="${1:-80}" right line tag i ver dot_state badge_txt="" badge_col=""
  right="$(ui_clean "${2:-}")"
  if ui_is_cjk; then
    case "$right" in
      "TEST COMPLETE")        right="$(ui_t hdr_test_complete)" ;;
      "INVENTORY COMPLETE")   right="$(ui_t hdr_inv_complete)" ;;
      "MEMORY TEST COMPLETE") right="内存专项完成" ;;
      "INCOMPLETE")           right="未完成" ;;
      "DISK STRESS CONFIRM")  right="破坏性硬盘写确认" ;;
    esac
    if [[ "$BRAND_TAGLINE" == "Memory-Only Test" ]]; then tag="内存专项测试"; else tag="$(ui_t brand_tagline)"; fi
  else
    tag="$(ascii_clean "${BRAND_TAGLINE}")"
  fi
  ver="$(ascii_clean "v${KLBURN_VERSION:-?}")"
  dot_state="$(_sync_dot_state)"
  if [[ "$dot_state" == "ok" ]]; then
    badge_txt="$(ui_t sync_online)"
    badge_col="${PC[sync_ok]-}"
  elif [[ "$dot_state" == "idle" ]]; then
    badge_txt="$(ui_t sync_offline)"
    badge_col="${PC[sync_idle]-}"
  fi

  local suffix_w=0
  if [[ -n "$badge_txt" ]]; then
    suffix_w=$(( $(_ui_disp_width "$badge_txt") + 2 ))
  fi

  if (( $(brand_rows) == 1 )); then
    local body_w=$(( w - suffix_w ))
    (( body_w < 20 )) && body_w=20
    local prod left_part
    prod="$(ascii_clean "${PRODUCT_NAME:-KLBurn}")"
    if ui_is_unicode; then
      left_part=" $prod $ver  ·  $tag"
    else
      left_part=" $prod $ver  $tag"
    fi
    local lw rw gap=0
    lw="$(_ui_disp_width "$left_part")"
    if [[ -n "$right" ]]; then
      rw="$(_ui_disp_width "$right")"
      gap=$(( body_w - lw - rw - 1 ))
    fi
    if [[ -n "${PC[band]}" ]]; then
      local content="$left_part"
      if (( gap >= 1 )); then content+="$(printf '%*s' "$gap" '')$right"; fi
      printf '%s%s%s%s%s%s%s\n' "${PC[band]}" "${PC[brand]}" "$(_ui_fit_cols "$body_w" "$content")" \
        "$badge_col" "${badge_txt:+ $badge_txt }" "${PC[rst]}" "${PC[eol]}"
      return 0
    fi
    if (( _PANEL_COLOR_ACTIVE )) && (( gap >= 1 || ${#right} == 0 )) && (( lw <= body_w )); then
      local styled_left
      if ui_is_unicode; then
        styled_left="${PC[brand]} ${prod}${PC[rst]} ${PC[bright]}${ver}${PC[rst]}${PC[sep]}  ·  ${PC[rst]}"$'\033[37m'"${tag}${PC[rst]}"
      else
        styled_left="${PC[brand]} ${prod}${PC[rst]} ${PC[bright]}${ver}${PC[rst]}  "$'\033[37m'"${tag}${PC[rst]}"
      fi
      local styled_body
      if [[ -n "$right" && "$gap" -ge 1 ]]; then
        styled_body="${styled_left}$(printf '%*s' "$gap" '')${PC[brand]}${right}${PC[rst]} "
      else
        local trail=$(( body_w - lw ))
        styled_body="${styled_left}$(printf '%*s' "$trail" '')"
      fi
      if [[ -n "$badge_txt" ]]; then
        printf '%s%s %s %s%s\n' "$styled_body" "$badge_col" "$badge_txt" "${PC[rst]}" "${PC[eol]}"
      else
        printf '%s%s\n' "$styled_body" "${PC[eol]}"
      fi
      return 0
    fi
    if [[ -n "$right" && "$gap" -ge 1 ]]; then
      line="$(_ui_fit_cols "$body_w" "${left_part}$(printf '%*s' "$gap" '')${right}")"
    else
      line="$(_ui_fit_cols "$body_w" "$left_part")"
    fi
    if [[ -n "$badge_txt" ]]; then
      printf '%s%s%s%s %s %s%s\n' "${PC[brand]}" "$line" "${PC[rst]}" "$badge_col" "$badge_txt" "${PC[rst]}" "${PC[eol]}"
    else
      printf '%s%s%s%s\n' "${PC[brand]}" "$line" "${PC[rst]}" "${PC[eol]}"
    fi
    return 0
  fi

  for i in "${!_BRAND_ART[@]}"; do
    printf '%s%s%s%s\n' "${PC[brand]}" "$(ascii_clean "${_BRAND_ART[i]}")" \
      "${PC[rst]}" "${PC[eol]}"
  done
  local body_w=$(( w - suffix_w ))
  (( body_w < 20 )) && body_w=20
  local left_part=" $tag   $ver"
  if [[ -n "$right" ]]; then
    local lw rw gap
    lw="$(_ui_disp_width "$left_part")"
    rw="$(_ui_disp_width "$right")"
    gap=$(( body_w - lw - rw - 1 ))
    if (( gap >= 1 )); then
      line="$(_ui_fit_cols "$body_w" "${left_part}$(printf '%*s' "$gap" '')${right}")"
    else
      line="$(_ui_fit_cols "$body_w" "$left_part")"
    fi
  else
    line="$(_ui_fit_cols "$body_w" "$left_part")"
  fi
  if [[ -n "$badge_txt" ]]; then
    printf '%s%s%s%s %s %s%s\n' "${PC[brandsub]}" "$line" "${PC[rst]}" "$badge_col" "$badge_txt" "${PC[rst]}" "${PC[eol]}"
  else
    printf '%s%s%s%s\n' "${PC[brandsub]}" "$line" "${PC[rst]}" "${PC[eol]}"
  fi
}

# box_row3 <宽> <左> <中> <右> —— Open-Right 三段抬头行，右侧无竖线
box_row3() {
  local inner=$(( ${1:-80} - 1 )) l c r line rail='|'
  ui_is_unicode && rail='▎'
  l="$(ui_clean "${2:-}")"; c="$(ui_clean "${3:-}")"; r="$(ui_clean "${4:-}")"
  if ui_is_unicode && [[ "$(LC_ALL=C printf '%s%s%s' "$l" "$c" "$r" | wc -c | tr -d ' ')" -ne $(( ${#l} + ${#c} + ${#r} )) ]]; then
    line="$(python3 -c '
import sys, unicodedata
def trunc(s, lim):
    out, w = [], 0
    for ch in s:
        cw = 2 if unicodedata.east_asian_width(ch) in ("W","F") else 1
        if w + cw > lim: break
        out.append(ch); w += cw
    return "".join(out), w
inner, l, c, r = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
l, lw = trunc(l, inner - 2)
c, cw = trunc(c, inner - 2)
r, rw = trunc(r, inner - 2)
buf = [" "] * inner
def put(pos, s):
    p = max(0, pos)
    for ch in s:
        cw2 = 2 if unicodedata.east_asian_width(ch) in ("W","F") else 1
        if p + cw2 > inner: break
        buf[p] = ch
        if cw2 == 2:
            buf[p + 1] = ""
        p += cw2
put(2, l)
put((inner - cw) // 2, c)
put(inner - rw - 2, r)
sys.stdout.write("".join(buf))
' "$inner" "$l" "$c" "$r")"
  else
    line="$(printf '%*s' "$inner" '')"
    line="$(str_put "$line" 2 "$l")"
    line="$(str_put "$line" $(( (inner - ${#c}) / 2 )) "$c")"
    line="$(str_put "$line" $(( inner - ${#r} - 2 )) "$r")"
  fi
  printf '%s%s%s%s%s%s%s\n' \
    "${PC[frame]}" "$rail" "${PC[rst]}" "${PC[hdr]}" "$line" \
    "${PC[rst]}" "${PC[eol]}"
}

screen_home() { printf '\033[H'; }
screen_end()  { printf '\033[J'; }

# ---------------------------------------------------------------- 数据源
gpu_status_rows() {
  local csv="${1:-${RUN_DIR:-}/gpu_metrics.csv}"
  [[ -s "$csv" ]] || return 0
  awk -F, 'NR>1 { last=$1 }
           NR>1 && NF>=8 { rows[++n]=$0 }
           END {
             for (i = 1; i <= n; i++) {
               split(rows[i], c, ",")
               if (c[1] == last)
                 printf "%s|%s|%s|%s|%s|%s|%s\n", c[2], c[3], c[4], c[5], c[6], c[7], c[8]
             }
           }' "$csv" 2>/dev/null
}

gpu_lost_rounds() {
  local csv="${1:-${RUN_DIR:-}/gpu_metrics.csv}" n
  [[ -s "$csv" ]] || { printf '0'; return; }
  n="$(awk -F, '
        NR>1 {
          t = $1
          if (t != prev) { order[++m] = t; prev = t }
          if (NF >= 8) ok[t] = 1
        }
        END {
          c = 0
          for (i = m; i >= 1; i--) { if (order[i] in ok) break; c++ }
          printf "%d", c
        }' "$csv" 2>/dev/null)"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s' "$n"
}
: "${GPU_LOST_ROUNDS:=3}"

GPU_MEM_TOTAL=""
gpu_mem_total_init() {
  [[ -z "$GPU_MEM_TOTAL" ]] || return 0
  have nvidia-smi || { GPU_MEM_TOTAL=" "; return 0; }
  GPU_MEM_TOTAL="$(nvidia-smi --query-gpu=index,memory.total \
                    --format=csv,noheader,nounits 2>/dev/null \
                   | sed 's/[[:space:]]*,[[:space:]]*/ /g')"
  [[ -n "$GPU_MEM_TOTAL" ]] || GPU_MEM_TOTAL=" "
}

# ---------------------------------------------------------------- 仪表盘：各分区
# dash_cpu_rows <宽> <数据>   数据每行 "序号|型号|频率MHz|温度C|占用%"
dash_cpu_rows() {
  local w="$1" data="$2" idx model freq temp busy busytxt color
  [[ -n "$data" ]] || return 0
  if ui_is_cjk; then box_row "$w" "  CPU     型号                               频率      温度    占用" hdr
  else box_row "$w" "  CPU     MODEL                              FREQ      TEMP    BUSY" hdr; fi
  while IFS='|' read -r idx model freq temp busy; do
    [[ -n "$idx" ]] || continue
    busytxt='--'
    [[ "$busy" =~ ^[0-9]+$ ]] && busytxt="${busy}%"
    color="none"
    if [[ "$temp" =~ ^[0-9]+$ ]]; then
      if   (( temp >= ${CPU_TEMP_FAIL:-100} )); then color="bad"
      elif (( temp >= ${CPU_TEMP_WARN:-95} ));  then color="warn"
      else color="ok"; fi
    fi
    box_row "$w" "$(printf '   #%-4s  %-32.32s %6s MHz  %4s C  %4s' \
      "$idx" "$model" "${freq:-  --}" "${temp:-  --}" "$busytxt")" "$color"
  done <<< "$data"
}

# dash_gpu_rows <宽> <数据>  数据每行 "序号|型号|显存已用MB|显存总量MB|温度|功耗|利用率"
DASH_GPU_MAX=8
dash_gpu_rows() {
  local w="$1" data="$2" idx name mu mt temp power util n=0 total
  [[ -n "$data" ]] || return 0
  total="$(printf '%s\n' "$data" | grep -c . || true)"
  [[ "$total" =~ ^[0-9]+$ ]] || total=0
  if ui_is_cjk; then box_row "$w" "  GPU   型号                        显存              温度    功耗   占用" hdr
  else box_row "$w" "  GPU   MODEL                       MEMORY            TEMP   POWER   UTIL" hdr; fi
  while IFS='|' read -r idx name mu mt temp power util; do
    [[ -n "$idx" ]] || continue
    n=$(( n + 1 ))
    if (( n > DASH_GPU_MAX )); then
      if ui_is_cjk; then box_row "$w" "   另有 $((total - DASH_GPU_MAX)) 张，详见报告"
      else box_row "$w" "   ... and $((total - DASH_GPU_MAX)) more (all included in the report)"; fi
      break
    fi
    local memtxt='--' utiltxt='--'
    if [[ "$mu" =~ ^[0-9]+$ && "$mt" =~ ^[0-9]+$ ]] && (( mt > 0 )); then
      memtxt="$(awk -v u="$mu" -v t="$mt" 'BEGIN{printf "%.1f/%.1f GB", u/1024, t/1024}')"
    elif [[ "$mu" =~ ^[0-9]+$ ]]; then
      memtxt="$(awk -v u="$mu" 'BEGIN{printf "%.1f GB used", u/1024}')"
    fi
    if ui_is_cjk; then memtxt="${memtxt/ used/ 已用}"; fi
    [[ "$util" =~ ^[0-9]+$ ]] && utiltxt="${util}%"
    local gcolor="none"
    if [[ "$temp" =~ ^[0-9]+$ ]]; then
      if   (( temp >= ${GPU_TEMP_FAIL:-95} )); then gcolor="bad"
      elif (( temp >= ${GPU_TEMP_WARN:-90} )); then gcolor="warn"
      else gcolor="ok"; fi
    fi
    box_row "$w" "$(printf '   %-3s  %-26.26s %-16s %4s C  %5s W  %4s' \
      "$idx" "$name" "$memtxt" "${temp:-  --}" "${power:-   --}" "$utiltxt")" "$gcolor"
  done <<< "$data"
}

# dash_disk_rows <宽> <数据>  数据每行 "盘名|读MB/s|写MB/s|IOPS|温度C"
dash_disk_rows() {
  local w="$1" data="$2" name rd wr iops temp
  [[ -n "$data" ]] || return 0
  if ui_is_cjk; then box_row "$w" "  硬盘        读取        写入           IOPS   温度" hdr
  else box_row "$w" "  DISK        READ        WRITE          IOPS   TEMP" hdr; fi
  local dcolor
  while IFS='|' read -r name rd wr iops temp; do
    [[ -n "$name" ]] || continue
    dcolor="none"
    if [[ "$temp" =~ ^[0-9]+$ ]]; then
      if   (( temp >= ${DISK_TEMP_FAIL:-80} )); then dcolor="bad"
      elif (( temp >= ${DISK_TEMP_WARN:-70} )); then dcolor="warn"
      else dcolor="ok"; fi
    fi
    box_row "$w" "$(printf '   %-10s %5s MB/s  %5s MB/s  %8s   %4s C' \
      "$name" "${rd:-  --}" "${wr:-  --}" "${iops:-  --}" "${temp:-  --}")" "$dcolor"
  done <<< "$data"
}

# dash_progress <宽> <已用秒> <总秒>  -> H2+ Open-Right 高密度进度条两行
dash_progress() {
  local w="$1" elapsed="$2" total="$3"
  (( total <= 0 )) && total=1
  (( elapsed < 0 )) && elapsed=0
  local remain=$(( total - elapsed )); (( remain < 0 )) && remain=0
  local pct=$(( elapsed * 100 / total )); (( pct > 100 )) && pct=100

  box_row "$w" "$(printf '  %s %s   %s %s' \
    "$(ui_t elapsed_label)" "$(fmt_hms "$elapsed")" \
    "$(ui_t remaining_label)" "$(fmt_hms "$remain")")"

  if ui_is_unicode; then
    local bw=$(( w - 1 - 2 - 6 - 1 ))
    (( bw < 10 )) && bw=10
    local filled=$(( elapsed * bw / total ))
    (( filled > bw )) && filled=$bw
    (( filled < 0 ))  && filled=0
    local fbar ebar tail
    fbar="$(_ui_repeat "$(_ui_bar_fill)" "$filled")"
    ebar="$(_ui_repeat "$(_ui_bar_empty)" "$(( bw - filled ))")"
    printf -v tail ' %3d%% ' "$pct"
    printf '%s▎%s  %s%s%s%s%s%s%s%s\n' \
      "${PC[frame]}" "${PC[rst]}" \
      "${PC[bar_fill]}" "$fbar" "${PC[bar_empty]}" "$ebar" \
      "${PC[bright]}" "$tail" "${PC[rst]}" "${PC[eol]}"
  else
    local bw=$(( w - 1 - 2 - 2 - 6 - 1 ))
    (( bw < 10 )) && bw=10
    local filled=$(( elapsed * bw / total ))
    (( filled > bw )) && filled=$bw
    (( filled < 0 ))  && filled=0
    box_row "$w" "$(printf '  [%s%s] %3d%%' \
      "$(_ui_repeat '=' "$filled")" \
      "$(_ui_repeat '-' "$(( bw - filled ))")" \
      "$pct")"
  fi
}

# dash_telemetry_panel <宽> <telemetry.json路径> [右侧文字/档位] [已用秒] [总秒]
# 纯函数渲染器：把 telemetry.json 渲染成 TRUE H2+ Open-Right Cold-Cyan 2-Column ANSI-16 驾驶舱
# （忠实还原 H2+ 批准视觉规范：顶栏 + 5步阶段步进与━进度条 + >=100列双列 CPU|内存 与 供电|总线存储 +
#  全宽 GPU BDF 遥测表 + 底部事件轨；zh 100% 纯中文 / en 100% 纯英文；仅 ASCII 模式启用纯 ASCII 回退）。
# 绝不输出任何上传/内部报告/补传队列/Stage 2 字样；同步状态仅在 upload.enabled==true 时于顶栏隐蔽显示。
dash_telemetry_panel() {
  local w="${1:-80}" tf="${2:-${KLBURN_TELEMETRY_FILE:-${KLBURN_RUNTIME_DIR:-/run/klburn}/telemetry.json}}"
  local right="${3:-}" elapsed_arg="${4:-}" total_arg="${5:-}"
  [[ -r "$tf" ]] || return 1

  local u_mode=0 c_mode=0 lang_mode
  ui_is_unicode && u_mode=1
  (( _PANEL_COLOR_ACTIVE == 1 )) && c_mode=1
  lang_mode="$(ui_lang)"

  KLB_W="$w" \
  KLB_ROWS="${ROWS:-25}" \
  KLB_TF="$tf" \
  KLB_RIGHT="$right" \
  KLB_ELAPSED="$elapsed_arg" \
  KLB_TOTAL="$total_arg" \
  KLB_LANG="$lang_mode" \
  KLB_UNICODE="$u_mode" \
  KLB_FBTERM_GLYPHS="${FBTERM_DISPLAY:-0}" \
  KLB_COLOR="$c_mode" \
  KLB_PRODUCT="${PRODUCT_NAME:-KLBurn}" \
  KLB_VERSION="${KLBURN_VERSION:-2.1.1}" \
  KLB_SERIAL="${KLB_SERIAL:-${MACHINE_SERIAL:-${SERIAL:-}}}" \
  KLB_CLOCK="${KLB_CLOCK:-}" \
  KLB_USB_OK="${KLB_USB_OK:-${DATA_OK:-1}}" \
  KLB_CPU_WARN="${CPU_TEMP_WARN:-95}" \
  KLB_CPU_FAIL="${CPU_TEMP_FAIL:-100}" \
  KLB_GPU_WARN="${GPU_TEMP_WARN:-90}" \
  KLB_GPU_FAIL="${GPU_TEMP_FAIL:-95}" \
  KLB_GPU_MAX="${DASH_GPU_MAX:-8}" \
  _ui_python <<'PY'
import datetime
import json
import os
import re
import sys
import unicodedata

W = max(60, int(os.environ.get("KLB_W", "80")))
ROWS = int(os.environ["KLB_ROWS"])
TF = os.environ["KLB_TF"]
RIGHT_ARG = os.environ.get("KLB_RIGHT", "").strip()
ELAPSED_ARG = os.environ.get("KLB_ELAPSED", "").strip()
TOTAL_ARG = os.environ.get("KLB_TOTAL", "").strip()
LANG = os.environ.get("KLB_LANG", "en")
UNICODE = os.environ.get("KLB_UNICODE", "0") == "1"
FBTERM_GLYPHS = UNICODE and (os.environ.get("KLB_FBTERM_GLYPHS", "0") == "1")
COLOR = os.environ.get("KLB_COLOR", "0") == "1"
PRODUCT = os.environ.get("KLB_PRODUCT", "KLBurn")
VERSION = os.environ.get("KLB_VERSION", "2.1.1")
ENV_SERIAL = os.environ.get("KLB_SERIAL", "").strip()
ENV_CLOCK = os.environ.get("KLB_CLOCK", "").strip()
USB_OK = os.environ.get("KLB_USB_OK", "1") == "1"
CPU_WARN = float(os.environ.get("KLB_CPU_WARN", "95"))
CPU_FAIL = float(os.environ.get("KLB_CPU_FAIL", "100"))
GPU_WARN = float(os.environ.get("KLB_GPU_WARN", "90"))
GPU_FAIL = float(os.environ.get("KLB_GPU_FAIL", "95"))
GPU_MAX = int(os.environ.get("KLB_GPU_MAX", "8"))

ZH = (LANG == "zh" and UNICODE)
WIDE = (W >= 100)

try:
    with open(TF, "r", encoding="utf-8") as f:
        data = json.load(f)
except (OSError, json.JSONDecodeError, ValueError):
    sys.exit(1)

if not isinstance(data, dict):
    sys.exit(1)

# ---- fbterm / serial share the same ANSI palette ----
if not COLOR:
    PAL = {}
    RST = ""
    EOL = ""
else:
    PAL = {
        "rail":       "\033[1;36m",
        "rail_bad":   "\033[1;31m",
        "rail_warn":  "\033[1;33m",
        "rail_dim":   "\033[1;30m",
        "rule":       "\033[1;30m",
        "sep":        "\033[1;30m",
        "brand":      "\033[1;36m",
        "hdr":        "\033[1;36m",
        "bdf":        "\033[1;36m",
        "th":         "\033[37m",
        "label":      "\033[37m",
        "val":        "\033[37m",
        "bright":     "\033[1;37m",
        "ok":         "\033[1;32m",
        "ok_b":       "\033[1;32m",
        "warn":       "\033[1;33m",
        "bad":        "\033[1;31m",
        "bad_inv":    "\033[41;1;37m",
        "dim":        "\033[1;30m",
        "bar_fill":   "\033[1;36m",
        "bar_empty":  "\033[1;30m",
        "spark":      "\033[1;36m",
        "wave":       "\033[1;34m",
        "sync_ok":    "\033[1;36m",
        "sync_idle":  "\033[1;30m",
    }
    RST = "\033[0m"
    EOL = "\033[K"

# ---- Glyphs ----
RAIL = "▎" if UNICODE else "|"
HAIR = ("―" if FBTERM_GLYPHS else "─") if UNICODE else "-"
BAR_F = ("▬" if FBTERM_GLYPHS else "━") if UNICODE else "="
BAR_E = ("―" if FBTERM_GLYPHS else "━") if UNICODE else "-"
DOT = "●" if UNICODE else "*"
DOT_OFF = "○" if UNICODE else "o"
MID = "·" if UNICODE else "/"
ARROW = "›" if UNICODE else ">"
RARR = "→" if UNICODE else "->"
TIMES = "×" if UNICODE else "x"
DEG = "°C" if UNICODE else "C"
CHK = "✓" if UNICODE else "v"

# ---- Sanitization & Display Width Engine ----
CTRL_RE = re.compile(r"[\x00-\x1f\x7f]")
FORBID_RE = re.compile(
    r"internal|upload|portal|上传|内部报告|客户版|同步中|补传队列|stage\s*2",
    re.IGNORECASE,
)

def clean_text(s):
    s = CTRL_RE.sub("", str(s or ""))
    if not UNICODE:
        s = "".join(ch for ch in s if 32 <= ord(ch) <= 126)
    return s

def ch_width(ch):
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1

def dw(s):
    return sum(ch_width(ch) for ch in s)

def trunc_pad(s, width, align="left"):
    s = clean_text(s)
    out, cur = [], 0
    for ch in s:
        cw = ch_width(ch)
        if cur + cw > width:
            break
        out.append(ch)
        cur += cw
    pad = max(0, width - cur)
    txt = "".join(out)
    return ((" " * pad) + txt) if align == "right" else (txt + (" " * pad))

def fit_spans(spans, width):
    out, used = [], 0
    for text, style in spans:
        text = clean_text(text)
        if not text:
            continue
        rem = width - used
        if rem <= 0:
            break
        buf = []
        for ch in text:
            cw = ch_width(ch)
            if cw > rem:
                break
            buf.append(ch)
            rem -= cw
            used += cw
        if buf:
            out.append(("".join(buf), style))
    if used < width:
        out.append((" " * (width - used), ""))
    return out

def spans_w(spans):
    return sum(dw(clean_text(t)) for t, _ in spans)

def lr_spans(left, right, width):
    """Place left spans on left and right spans flush-right within `width`."""
    lw = spans_w(left)
    rw = spans_w(right)
    gap = width - lw - rw
    if gap >= 1:
        return left + [(" " * gap, "")] + right
    avail = max(4, width - rw - 1)
    return fit_spans(left, avail) + [(" ", "")] + right

def render_spans(spans):
    parts = []
    for text, style in spans:
        if not text:
            continue
        code = PAL.get(style, "") if (COLOR and style) else ""
        if code:
            parts.append(f"{code}{text}{RST}")
        else:
            parts.append(text)
    return "".join(parts) + EOL

frame = []
def emit(spans, band=False):
    row = render_spans(fit_spans(spans, W))
    if band and UNICODE and COLOR:
        bg = "\033[44m"
        row = bg + row.removesuffix(EOL).replace(RST, RST + bg) + RST + EOL
    frame.append(row)

def emit_blank():
    emit([(" " * W, "")])

def emit_rule(style="rule"):
    emit([(HAIR * W, style)])

def rail_line(inner, width, rail_style="rail"):
    return [(RAIL, rail_style)] + fit_spans(inner, width - 1)

def emit_row(inner, rail_style="rail"):
    emit(rail_line(inner, W, rail_style))

def emit_two_col(left_rows, right_rows):
    left_w = (W - 2) // 2
    right_w = W - 2 - left_w
    n = max(len(left_rows), len(right_rows))
    for i in range(n):
        if i < len(left_rows):
            ls, lr = left_rows[i]
            lf = rail_line(ls, left_w, lr)
        else:
            lf = rail_line([], left_w, "rail_dim")
        if i < len(right_rows):
            rs, rr = right_rows[i]
            rf = rail_line(rs, right_w, rr)
        else:
            rf = rail_line([], right_w, "rail_dim")
        emit(lf + [("  ", "")] + rf)

def sparkline(vals, target_len=0):
    nums = []
    for v in (vals or []):
        try:
            nums.append(float(v))
        except (TypeError, ValueError):
            pass
    if not nums:
        return "--", None, None
    glyphs = "▁▂▃▄▅▆▇█" if UNICODE else ".-=#"
    ng = len(glyphs)
    lo, hi = min(nums), max(nums)
    span = hi - lo
    # Stretch gently for smooth visual density when target_len > len(nums)
    src = nums
    if target_len and target_len != len(nums) and len(nums) >= 2:
        src = []
        for i in range(target_len):
            pos = i * (len(nums) - 1) / float(target_len - 1)
            lo_i = int(pos)
            hi_i = min(len(nums) - 1, lo_i + 1)
            frac = pos - lo_i
            src.append(nums[lo_i] * (1.0 - frac) + nums[hi_i] * frac)
    out = []
    for x in src:
        idx = (ng // 2) if span < 1e-6 else int(((x - lo) / span) * (ng - 1) + 0.5)
        out.append(glyphs[max(0, min(ng - 1, idx))])
    return "".join(out), int(round(lo)), int(round(hi))

def fmt_mmss(sec):
    sec = max(0, int(sec))
    if sec >= 3600:
        return f"{sec // 3600:02d}:{(sec % 3600) // 60:02d}:{sec % 60:02d}"
    return f"{sec // 60:02d}:{sec % 60:02d}"

def fmt_bytes_spaced(b):
    try:
        b = float(b or 0)
    except (TypeError, ValueError):
        return "--"
    if b >= 1099511627776:
        return f"{b / 1099511627776:.2f} TB" if b < 10 * 1099511627776 else f"{b / 1099511627776:.1f} TB"
    if b >= 1073741824:
        return f"{b / 1073741824:.1f} GB"
    if b >= 1048576:
        return f"{b / 1048576:.0f} MB"
    return "--"

def clean_psu_name(p):
    name = clean_text(p.get("slot") or p.get("name") or "PSU")
    name = re.sub(r"(?i)(?:(?:out|in)put\s*power?|pout|pin)$", "",
                  name.replace("_", " ").strip()).strip()
    return re.sub(r"(?i)^psu\s*(\d+)$", r"PSU\1", name) or "PSU"

def col_cells(spec, vals):
    out = [(" ", "")]
    for idx_c, ((cw, al), (txt, st)) in enumerate(zip(spec, vals)):
        if idx_c > 0:
            out.append((" " * cell_gap, ""))
        out.append((trunc_pad(txt, cw, al), st))
    return out

# ---- Localization Dictionaries (100% Pure ZH / 100% Pure EN) ----
SCOPE_SHORT_ZH = {
    "full": "全量", "cpu": "CPU专项", "mem": "内存专项",
    "gpu": "显卡专项", "disk": "硬盘专项", "info": "仅采集",
}
SCOPE_SHORT_EN = {
    "full": "FULL", "cpu": "CPU", "mem": "MEMORY",
    "gpu": "GPU", "disk": "DISK", "info": "INVENTORY",
}
EVENT_EN = {
    "collect_system": "Hardware Inventory Collected",
    "collect_disk": "Disk Inventory Collected",
    "collect_nic": "Network Inventory Collected",
    "collect_raid": "RAID Inventory Collected",
    "check_mem_cap": "Memory Capacity Verified",
    "check_dimm_serial": "Memory Serials Verified",
    "check_psu": "Power Supply Checked",
    "stress_cpu": "CPU Stress Test",
    "stress_mem": "Memory Stress Test",
    "stress_gpu": "GPU Stress Test",
    "stress_disk": "Disk Stress Test",
    "verify_ecc": "Memory ECC Re-check",
    "verify_smart": "Disk SMART Re-check",
    "verify_gpu_adapter": "GPU Adapter Verification",
    "verify_throttle": "CPU Thermal Check",
    "verify_aer": "PCIe AER Verification",
    "test_nic": "Network Connectivity",
}
EVENT_ZH = {
    "collect_system": "硬件清单采集完成",
    "stress_cpu": "处理器压力测试",
    "stress_mem": "系统内存压力测试",
    "stress_gpu": "物理显卡压力测试",
    "stress_disk": "硬盘压力测试",
    "verify_ecc": "内存 ECC 复查",
    "verify_smart": "硬盘 SMART 复查",
    "verify_gpu_adapter": "显卡固件/适配器状态复查",
    "check_dimm_serial": "内存条序列号查重",
}
STATUS_ZH = {"PASS": "通过", "FAIL": "失败", "WARN": "告警", "SKIP": "跳过", "INFO": "信息"}

# ---- Extract Data ----
phase_raw = str(data.get("phase") or "burn").strip().lower()
state_raw = str(data.get("state") or "running").strip().lower()
scope_raw = str(data.get("scope") or "full").strip().lower()

PHASE_MAP = {
    "init": 1, "collect": 1, "inventory": 1, "check": 2, "review": 2,
    "baseline": 2, "bench": 2, "burn": 3, "stress": 3, "disk": 3,
    "verify": 4, "report": 5, "complete": 5, "done": 5,
}
phase_idx = PHASE_MAP.get(phase_raw, 3)
active = phase_idx
if os.environ["KLB_EDITION"] == "mem":
    active = max(1, phase_idx - 1)
elif scope_raw == "info":
    active = min(3, phase_idx)
if state_raw in ("complete", "done"):
    active = 6

cpus = [c for c in (data.get("cpu") or []) if isinstance(c, dict)]
gpus = [g for g in (data.get("gpu") or []) if isinstance(g, dict) and g.get("bdf")]
mem = data.get("mem") if isinstance(data.get("mem"), dict) else None
psus = [p for p in (data.get("psu") or []) if isinstance(p, dict)]
pwr_wave = data.get("power_w") or []
fans = [fn for fn in (data.get("fan_rpm") or []) if isinstance(fn, dict) and fn.get("rpm") is not None]
smarts = [s for s in (data.get("smart") or []) if isinstance(s, dict)]
aer, sel, bert = data.get("aer"), data.get("sel"), data.get("bert")

# Serial & Host Summary for Top Ribbon
serial = clean_text(data.get("serial") or ENV_SERIAL or "").strip()
if not serial:
    cid = clean_text(data.get("client_run_id") or "")
    serial = ("KL-" + cid.replace("-", "")[:10].upper()) if cid else ("未知" if ZH else "UNKNOWN")

host_parts = []
if cpus:
    c_mod = clean_text(data.get("cpu_model") or "")
    if c_mod:
        host_parts.append(f"{len(cpus)}{TIMES} {c_mod}")
    else:
        host_parts.append(f"{len(cpus)}路 CPU" if ZH else f"{len(cpus)}{TIMES} CPU")
if mem:
    topo = mem.get("topology") or []
    tot_gb = 0
    for d in topo:
        m_sz = re.search(r"(\d+)\s*GB", str(d.get("size") or ""), re.I)
        if m_sz:
            tot_gb += int(m_sz.group(1))
    if tot_gb > 0:
        host_parts.append(f"{tot_gb} GB")
    elif topo:
        host_parts.append(f"{len(topo)} DIMM")
if gpus:
    g0 = clean_text(gpus[0].get("model") or "GPU")
    host_parts.append(f"{len(gpus)}{TIMES} {g0}")
host_summary = f" {MID} ".join(host_parts)

# Clock (deterministic when KLB_CLOCK or data.clock provided; live wall clock otherwise)
clock_txt = clean_text(data.get("clock") or ENV_CLOCK or "")
if not clock_txt:
    clock_txt = datetime.datetime.now().strftime("%H:%M:%S")

# Discreet sync badge (ONLY when upload.enabled == true; public build omits completely)
upload = data.get("upload") or {}
sync_badge = ""
sync_style = ""
if upload.get("enabled") is True:
    # Online is explicit connectivity only. Local outbox progress (stage/queued)
    # is not connectivity: an offline run queues locally with stage >= 1 too.
    online_v = upload.get("online")
    connected_v = upload.get("connected")
    if online_v is True or connected_v is True:
        is_online = True
    elif online_v is False or connected_v is False:
        is_online = False
    else:
        try:
            ack_seq = int(upload.get("ack_seq") or 0)
        except (TypeError, ValueError):
            ack_seq = 0
        # Legacy fallback: only an acknowledged chunk proves the portal was reached.
        is_online = ack_seq > 0 and online_v is not False
    if is_online:
        sync_badge = f"{DOT} 联网中·同步启用" if ZH else f"{DOT} ONLINE"
        sync_style = "sync_ok"
    else:
        sync_badge = f"{DOT_OFF} 离线模式" if ZH else f"{DOT_OFF} OFFLINE"
        sync_style = "sync_idle"

# ==============================================================================
# 1. TOP RIBBON (No left rail, clean single hairline underneath — matches H2+ spec)
# ==============================================================================
sc_short = (SCOPE_SHORT_ZH if ZH else SCOPE_SHORT_EN).get(scope_raw, scope_raw.upper())
top_left = [
    (f" {PRODUCT.upper()}", "brand"),
    (f" {VERSION}", "bright"),
    (f" {MID} ", "dim"),
    (f"{sc_short}", "label"),
    (f"  SN: {serial}", "bright"),
]
top_right = []
if USB_OK:
    usb_txt = f"{DOT} USB 已挂载" if ZH else f"{DOT} USB MOUNTED"
    top_right.append((usb_txt, "ok"))
if sync_badge:
    if top_right:
        top_right.append(("  ", ""))
    top_right.append((sync_badge, sync_style))
if top_right:
    top_right.append(("  ", ""))
top_right.append((clock_txt, "bright"))
top_right.append((" ", ""))

# Fit host_summary cleanly by dropping trailing parts if right ribbon is wide (e.g. sync enabled)
if WIDE and host_parts:
    base_lw = sum(dw(t) for t, _ in top_left)
    rw = sum(dw(t) for t, _ in top_right)
    avail = W - base_lw - rw - 2
    fit_parts = list(host_parts)
    while fit_parts and dw("  " + f" {MID} ".join(fit_parts)) > avail:
        fit_parts.pop()
    if fit_parts:
        top_left.append(("  " + f" {MID} ".join(fit_parts), "label"))

emit(lr_spans(top_left, top_right, W), band=True)
emit_rule("rule")

# ==============================================================================
# 2. PHASE STEPPER + SLEEK PROGRESS STRIP (Left cyan rail ▎)
# ==============================================================================
elapsed_s = None
total_s = None
try:
    if ELAPSED_ARG:
        elapsed_s = int(float(ELAPSED_ARG))
    elif data.get("elapsed_s") is not None:
        elapsed_s = int(float(data["elapsed_s"]))
except (TypeError, ValueError):
    elapsed_s = None
try:
    if TOTAL_ARG:
        total_s = int(float(TOTAL_ARG))
    elif data.get("planned_s") is not None:
        total_s = int(float(data["planned_s"]))
except (TypeError, ValueError):
    total_s = None

if elapsed_s is not None and total_s is not None and total_s > 0:
    pct = max(0, min(100, int(elapsed_s * 100 // total_s)))
    rem_s = max(0, total_s - elapsed_s)
    burn_clock = f" {fmt_mmss(elapsed_s)} / {fmt_mmss(total_s)}"
    rem_txt = (f"  剩余 {fmt_mmss(rem_s)}" if ZH else f"  LEFT {fmt_mmss(rem_s)}")
else:
    if data.get("progress_pct") is not None:
        pct = max(0, min(100, int(float(data["progress_pct"]))))
    else:
        pct = 100 if active == 6 else 0
    burn_clock = ""
    names = (["采集中", "基准验证中", "满载烤机中", "压后差分中", "生成报告中"] if ZH else
             ["COLLECTING", "BENCHMARKING", "BURN-IN ACTIVE", "VERIFYING", "REPORTING"])
    rem_txt = "  " + (("测试完成" if ZH else "COMPLETE") if active == 6 else names[phase_idx - 1])

frame.append(stepper(W, active, scope_raw, ZH, UNICODE, COLOR) + EOL)
rem_txt = burn_clock + rem_txt
pct_txt = f"  {pct:d}%"
bar_w = W - 3 - dw(pct_txt) - dw(rem_txt)
filled_n = max(0, min(bar_w, int(round(bar_w * pct / 100.0))))
empty_n = bar_w - filled_n
emit_row([
    (" ", ""),
    (BAR_F * filled_n, "bar_fill"),
    (BAR_E * empty_n, "bar_empty"),
    (pct_txt, "bright"),
    (rem_txt, "label"),
], "rail")

compact_v = ROWS < 30 or (len(gpus) + len(cpus) >= 11)
trend_len = min(32, W // 4) if WIDE else 12
if WIDE and not compact_v:
    emit_blank()

# ==============================================================================
# 3. ROW 1: CPU | MEMORY (2-column side-by-side on >=100 cols; stacked on 80x24)
# ==============================================================================
def build_cpu_panel(col_w):
    inner_w = col_w - 1
    rows = []
    if not cpus:
        return rows
    n = len(cpus)
    if ZH:
        cpu_lbl = "双路处理器" if n == 2 else ("单路处理器" if n == 1 else f"{n} 路处理器")
        t_left = [(f" CPU · {cpu_lbl}", "hdr")]
        t_right = [("运行中 ", "label")]
    else:
        t_left = [(f" CPU {MID} {n} SOCKETS" if n != 1 else f" CPU {MID} 1 SOCKET", "hdr")]
        t_right = [("ACTIVE ", "label")]
    rows.append((lr_spans(t_left, t_right, inner_w), "rail"))
    rows.append(([(" " + HAIR * max(8, inner_w - 2), "sep")], "rail_dim"))

    all_trends = []
    for c in cpus:
        sock = c.get("socket", 0)
        temp = c.get("temp_c")
        freq = c.get("freq_mhz")
        pwr = c.get("power_w")
        hdrm = c.get("headroom_c")
        for tv in (c.get("trend_c") or []):
            try:
                all_trends.append(float(tv))
            except (TypeError, ValueError):
                pass

        tcol = "bright"
        srail = "rail"
        if temp is not None:
            if float(temp) >= CPU_FAIL:
                tcol = "bad"; srail = "rail_bad"
            elif float(temp) >= CPU_WARN:
                tcol = "warn"; srail = "rail_warn"

        temp_s = f"{int(round(float(temp)))}{DEG}" if temp is not None else f"--{DEG}"
        if freq is not None:
            fv = float(freq)
            freq_s = f"{fv / 1000.0:.2f} GHz" if fv >= 1000 else f"{int(fv)} MHz"
        else:
            freq_s = "-- GHz"
        pwr_s = f"{int(round(float(pwr)))} W" if pwr is not None else "-- W"

        lbl = (f" 路 #{sock}     " if ZH else f" Socket {sock}  ")
        left_sp = [
            (lbl, "label"),
            (temp_s, tcol),
            (f" {MID} ", "dim"),
            (freq_s, "bright" if freq is not None else "dim"),
            (f" {MID} ", "dim"),
            (pwr_s, "bright" if pwr is not None else "dim"),
        ]
        if hdrm is not None:
            h_txt = (f"余量 +{int(round(float(hdrm)))}{DEG} " if ZH else f"HDRM +{int(round(float(hdrm)))}{DEG} ")
            h_col = "bad" if float(hdrm) <= 5 else ("warn" if float(hdrm) <= 10 else "ok")
        else:
            h_txt = ("余量 -- " if ZH else "HDRM -- ")
            h_col = "dim"
        rows.append((lr_spans(left_sp, [(h_txt, h_col)], inner_w), srail))

    # Trend sparkline row
    sp_vals = (cpus[0].get("trend_c") or []) if cpus else []
    if len(cpus) > 1 and cpus[1].get("trend_c"):
        # Use hotter socket's trend so operator sees worst-case thermal curve
        t0 = float(cpus[0].get("temp_c") or 0)
        t1 = float(cpus[1].get("temp_c") or 0)
        if t1 > t0:
            sp_vals = cpus[1].get("trend_c")
    sp_str, lo_t, hi_t = sparkline(sp_vals, target_len=trend_len)
    rng_s = (f"{lo_t}{RARR}{hi_t}{DEG} " if (lo_t is not None and hi_t is not None) else "-- ")
    tr_lbl = " 温度趋势  " if ZH else " Trend     "
    rng_col = "label" if (lo_t is not None and hi_t is not None) else "dim"
    rows.append((lr_spans([(tr_lbl, "label"), (sp_str, "spark" if sp_str != "--" else "dim")], [(rng_s, rng_col)], inner_w), "rail"))
    if n == 1 and WIDE and mem is not None:
        has_sensor = any(c.get("temp_c") is not None for c in cpus)
        if ZH:
            s_lbl = " 传感器    "
            s_val = ("片上温度与频率实时采样" if has_sensor else "无硬件温度传感器读数")
            s_r = ("实时采集 " if has_sensor else "虚拟/无传感 ")
        else:
            s_lbl = " Sensors   "
            s_val = ("Live thermal & clock telemetry" if has_sensor else "No hardware thermal sensor")
            s_r = ("LIVE " if has_sensor else "NO SENSOR ")
        rows.append((lr_spans([(s_lbl, "label"), (s_val, "val" if has_sensor else "dim")], [(s_r, "ok" if has_sensor else "dim")], inner_w), "rail"))
    return rows

raw_events = [e for e in (data.get("events") or []) if isinstance(e, dict)]

def verified_text(mem):
    if (mem.get("verified_bytes") is None and phase_raw in ("burn", "stress")
            and state_raw == "running" and scope_raw in ("full", "mem")):
        for event in reversed(raw_events):
            status = str(event.get("status")).strip().upper()
            if event.get("code") == "stress_mem" and status in ("PASS", "FAIL", "WARN", "SKIP"):
                return STATUS_ZH[status] if ZH else status
        return "压测中" if ZH else "ACTIVE"
    return fmt_bytes_spaced(mem.get("verified_bytes"))

def memory_health(mem):
    ce, ue = mem.get("edac_ce"), mem.get("edac_ue")
    if int(ue or 0) > 0 or int(mem.get("serial_duplicates") or 0) > 0:
        return "bad", "rail_bad", "发现异常" if ZH else "FAULT"
    if int(ce or 0) > 0:
        return "warn", "rail_warn", "存在告警" if ZH else "WARN"
    if ce is None or ue is None:
        return "dim", "rail", "巡检中" if ZH else "CHECKING"
    return "ok", "rail", "0 错误" if ZH else "0 ERR"

def build_mem_panel(col_w):
    inner_w = col_w - 1
    rows = []
    if mem is None:
        return rows
    topo = mem.get("topology") or []
    dimms = len(topo)
    cov = mem.get("coverage_pct")
    cov_s = f"{int(round(float(cov)))}%" if cov is not None else "--"
    ver_s = verified_text(mem)
    if mem.get("verified_bytes") is None:
        ver_label = "校验状态" if ZH else "Check"
    else:
        ver_label = "已校验" if ZH else "Verified"
    ce = mem.get("edac_ce")
    ue = mem.get("edac_ue")
    dup_n = int(mem.get("serial_duplicates") or 0)
    ce_s = f"+{int(ce)}" if ce is not None else "--"
    ue_s = f"+{int(ue)}" if ue is not None else "--"

    mcol, mrail, health = memory_health(mem)

    # Compute total installed GB from topology if available
    tot_gb = 0
    one_sz = ""
    for d in topo:
        sz_str = str(d.get("size") or "").strip()
        if sz_str and not one_sz:
            one_sz = sz_str
        m_sz = re.search(r"(\d+)\s*GB", sz_str, re.I)
        if m_sz:
            tot_gb += int(m_sz.group(1))

    if ZH:
        cap_tag = f" ({tot_gb} GB)" if tot_gb > 0 else f" ({dimms} 条)"
        t_left = [(f" 内存 · 系统内存{cap_tag}", "hdr")]
        t_right = [(f"EDAC 可纠 {ce_s} · 不可纠 {ue_s} ", mcol)]
    else:
        cap_tag = f" ({tot_gb} GB)" if tot_gb > 0 else f" ({dimms} DIMM)"
        t_left = [(f" MEMORY {MID} SYSTEM RAM{cap_tag}", "hdr")]
        t_right = [(f"EDAC CE {ce_s} {MID} UE {ue_s} ", mcol)]
    rows.append((lr_spans(t_left, t_right, inner_w), mrail))
    rows.append(([(" " + HAIR * max(8, inner_w - 2), "sep")], "rail_dim"))

    uniform_size = one_sz and all(str(d.get("size") or "").strip() == one_sz for d in topo)
    topo_desc = f"{dimms}{TIMES} {one_sz}" if uniform_size else (f"{dimms} 条内存模组" if ZH else f"{dimms} DIMM(s)")
    if ZH:
        rows.append((lr_spans([(" 物理配置  ", "label"), (topo_desc, "bright")], [], inner_w), mrail))
        rows.append((lr_spans(
            [(" 压测覆盖  ", "label"), (cov_s, "bright"), (f" {MID} {ver_label} ", "label"), (ver_s, "bright")],
            [(health + " ", mcol)],
            inner_w,
        ), mrail))
        if mem.get("serial_duplicates") is None:
            rows.append(([(" 序列号核对  暂无结果", "dim")], mrail))
        elif dup_n > 0:
            rows.append((lr_spans([(" 假条查重  ", "label"), (f"发现 {dup_n} 组重复序列号", "bad")], [("查重失败 ", "bad")], inner_w), "rail_bad"))
        else:
            rows.append((lr_spans([(" 假条查重  ", "label"), (f"{dimms}/{dimms} 序列号唯一 · 0 重复", "ok")], [("查重通过 ", "label")], inner_w), mrail))
    else:
        rows.append((lr_spans([(" Topology  ", "label"), (topo_desc, "bright")], [], inner_w), mrail))
        rows.append((lr_spans(
            [(" Coverage  ", "label"), (cov_s, "bright"), (f" {MID} {ver_label} ", "label"), (ver_s, "bright")],
            [(health + " ", mcol)],
            inner_w,
        ), mrail))
        if mem.get("serial_duplicates") is None:
            rows.append(([(" Serials   PENDING", "dim")], mrail))
        elif dup_n > 0:
            rows.append((lr_spans([(" Serials   ", "label"), (f"{dup_n} Duplicate Serial(s)", "bad")], [("DUP FAIL ", "bad")], inner_w), "rail_bad"))
        else:
            rows.append((lr_spans([(" Serials   ", "label"), (f"{dimms}/{dimms} Unique {MID} 0 Dup", "ok")], [("CHECK OK ", "label")], inner_w), mrail))
    return rows

if cpus or mem is not None:
    if WIDE and cpus and mem is not None:
        lw = (W - 2) // 2
        rw = W - 2 - lw
        emit_two_col(build_cpu_panel(lw), build_mem_panel(rw))
    else:
        if cpus:
            for sp, rl in build_cpu_panel(W):
                emit_row(sp, rl)
        if mem is not None:
            if WIDE:
                for sp, rl in build_mem_panel(W):
                    emit_row(sp, rl)
            else:
                # Compact 1-line memory bar on 80x24
                cov = mem.get("coverage_pct")
                cov_s = f"{int(round(float(cov)))}%" if cov is not None else "--"
                ver_s = verified_text(mem)
                ce = mem.get("edac_ce"); ue = mem.get("edac_ue")
                dup_n = int(mem.get("serial_duplicates") or 0)
                ce_s = str(int(ce)) if ce is not None else "--"
                ue_s = str(int(ue)) if ue is not None else "--"
                mc, mrail, health = memory_health(mem)
                dup_status = "bad" if dup_n else "ok"
                if mem.get("serial_duplicates") is None:
                    dup_n, dup_status = "--", "dim"
                if ZH:
                    emit_row([
                        (" 内存 ", "hdr"), ("覆盖 ", "label"), (f"{cov_s} ", "bright"),
                        ("校验 ", "label"), (f"{ver_s} ", "bright"),
                        ("EDAC ", "label"), (f"可纠{ce_s}/不可纠{ue_s} ", mc),
                        (f"重复{dup_n}", dup_status),
                        (" " + health, mc),
                    ], mrail)
                else:
                    emit_row([
                        (" MEM ", "hdr"), ("COV ", "label"), (f"{cov_s} ", "bright"),
                        ("VER ", "label"), (f"{ver_s} ", "bright"),
                        ("EDAC ", "label"), (f"CE{ce_s}/UE{ue_s} ", mc),
                        (f"DUP {dup_n}", dup_status),
                        (" " + health, mc),
                    ], mrail)
    if WIDE and not compact_v:
        emit_blank()

# ==============================================================================
# 4. ROW 2: FULL-WIDTH GPU BDF REALTIME TABLE (Calm header rail; ONLY faulty row & counter red)
# ==============================================================================
if gpus:
    ng = len(gpus)
    n_lost = n_fault = 0
    for g in gpus:
        if g.get("driver") == "lost":
            n_lost += 1
        elif g.get("driver") == "failed" or g.get("gsp") == "failed":
            n_fault += 1
    n_ok = ng - n_lost - n_fault
    count_color = "bad" if n_lost or n_fault else "ok"
    if ZH:
        gt_left = [(f" GPU · 物理显卡逐卡实时遥测 (PCIe BDF 基线: {n_ok} / {ng} 在线)", "hdr")]
        gt_right = [(f"{n_lost} 掉卡 · {n_fault} 固件异常 ", count_color)]
    else:
        gt_left = [(f" GPU {MID} PER-CARD REALTIME TELEMETRY (BDF BASELINE: {n_ok}/{ng} ONLINE)", "hdr")]
        gt_right = [(f"{n_lost} DROP {MID} {n_fault} GSP/DRV FAULT ", count_color)]
    emit_row(lr_spans(gt_left, gt_right, W - 1), "rail")

    # Allocate the status and link first. Narrow consoles omit secondary
    # columns instead of clipping the model, PCI address or a failure label.
    headings = (["PCIe BDF", "型号", "链路", "温度", "功耗", "核心频率", "风扇", "显存 ECC", "状态"]
                if ZH else ["PCIe BDF", "MODEL", "LINK", "TEMP", "POWER", "CLOCK", "FAN", "VRAM ECC", "STATE"])
    def gpu_ecc(ecc_obj):
        if not isinstance(ecc_obj, dict) or not ecc_obj:
            return None, None, "dim"
        def _is_num(v):
            return isinstance(v, (int, float)) and not isinstance(v, bool)
        if "ce" in ecc_obj or "ue" in ecc_obj:
            ce_v = int(ecc_obj["ce"]) if _is_num(ecc_obj.get("ce")) else None
            ue_v = int(ecc_obj["ue"]) if _is_num(ecc_obj.get("ue")) else None
        else:
            ce_vals = [
                int(v) for k, v in ecc_obj.items()
                if _is_num(v) and (k.lower().startswith("ecc_ce") or "_ce" in k.lower())
            ]
            ue_vals = [
                int(v) for k, v in ecc_obj.items()
                if _is_num(v) and (k.lower().startswith("ecc_ue") or "_ue" in k.lower())
            ]
            ce_v = sum(ce_vals) if ce_vals else None
            ue_v = sum(ue_vals) if ue_vals else None
        if ce_v is None and ue_v is None:
            return None, None, "dim"
        ce_s = str(ce_v) if ce_v is not None else "--"
        ue_s = str(ue_v) if ue_v is not None else "--"
        col = "bad" if (ue_v or 0) > 0 else ("warn" if (ce_v or 0) > 0 else "ok")
        return ce_s, ue_s, col

    ecc_cells = [gpu_ecc(g.get("ecc")) for g in gpus[:GPU_MAX]]
    # Reserve enough room for UE even if a large counter forces compact notation.
    ecc_width = max([15] + [2 + len(ue) for _, ue, _ in ecc_cells if ue])
    widths = [12, 23, 12, 5, 6, 8, 4, ecc_width, 16]
    columns = list(range(len(widths)))
    cell_gap = 2 if W >= 2 + sum(widths) + 2 * (len(columns) - 1) else 1
    def spare():
        return W - 2 - (len(columns) - 1) * cell_gap - sum(widths[i] for i in columns)
    for idx in (6, 5, 7, 4, 3, 2):
        if spare() >= 0:
            break
        columns.remove(idx)
    extra = max(0, spare())
    model_size = max(dw(clean_text(g.get("model") or "GPU")) for g in gpus)
    widths[1] += min(extra, max(model_size - widths[1], extra // 2))
    for j in range(spare()):
        widths[columns[j % len(columns)]] += 1
    gspec = [(widths[i], "right" if 3 <= i <= 6 else "left") for i in columns]
    ghdrs = [(headings[i], "th") for i in columns]
    emit_row(col_cells(gspec, ghdrs), "rail")
    emit_row([(" " + HAIR * max(10, W - 3), "sep")], "rail_dim")

    def fmt_pcie_link(raw_link):
        if isinstance(raw_link, dict):
            spd_raw = str(raw_link.get("speed") or "").strip()
            w_raw = raw_link.get("width")
            w_str = ""
            if w_raw is not None and not isinstance(w_raw, bool):
                try:
                    w_str = f"{TIMES}{int(round(float(w_raw)))}"
                except (TypeError, ValueError):
                    w_clean = clean_text(str(w_raw)).strip()
                    if w_clean:
                        w_str = f"{TIMES}{w_clean}"
            if spd_raw:
                gen_map = {
                    2.5: "Gen1", 5.0: "Gen2", 8.0: "Gen3",
                    16.0: "Gen4", 32.0: "Gen5", 64.0: "Gen6",
                }
                m_spd = re.search(r"(\d+(?:\.\d+)?)", spd_raw)
                if m_spd:
                    gen = gen_map.get(round(float(m_spd.group(1)), 1))
                    if gen:
                        return f"{gen}{w_str}"
                spd_short = clean_text(re.sub(r"\s*PCIe\b", "", spd_raw, flags=re.IGNORECASE)).strip()
                return f"{spd_short}{w_str}" if spd_short else (w_str or "--")
            return w_str or "--"
        if isinstance(raw_link, str) and raw_link.strip():
            s = clean_text(raw_link).strip()
            return s.replace("x", "×") if (UNICODE and s != "--") else (s or "--")
        return "--"

    def idle_link(g):
        link = g.get("link")
        if not isinstance(link, dict) or g.get("driver") in ("failed", "lost", "unsupported") or g.get("gsp") == "failed":
            return False
        # Display hint only. Missing readings and narrowed lanes are not evidence of idle power saving.
        try:
            speed = float(str(link["speed"]).split()[0])
            maximum = float(str(link["max_speed"]).split()[0])
            lanes = int(link["width"])
            return (0 < speed < maximum and lanes > 0 and lanes == int(link["max_width"])
                    and 0 <= float(g["power_w"]) <= 50 and 0 < float(g["temp_c"]) <= 55)
        except (KeyError, IndexError, TypeError, ValueError):
            return False

    for i, g in enumerate(gpus):
        if i >= GPU_MAX:
            more = ng - GPU_MAX
            msg = f" ... 另有 {more} 张（全部记录于检测报告）" if ZH else f" ... and {more} more (all included in the report)"
            emit_row([(msg, "dim")], "rail")
            break
        bdf = clean_text(g.get("bdf") or "--")
        model = clean_text(g.get("model") or "GPU")
        link = fmt_pcie_link(g.get("link"))
        if idle_link(g):
            link = link + " 节能" if ZH else link.replace("×", "x") + " IDLE"
        temp = g.get("temp_c")
        pwr = g.get("power_w")
        clk = g.get("clock_mhz")
        fan = g.get("fan_pct")
        ce_s, ue_s, ecc_col = ecc_cells[i]
        ecc_s = "--"
        if ue_s is not None:
            ecc_s = f"CE {ce_s} / UE {ue_s}"
            if len(ecc_s) > widths[7]:
                ecc_s = f"CE{ce_s}/UE{ue_s}"
            if len(ecc_s) > widths[7]:
                ecc_s = f"UE{ue_s}"

        drv = str(g.get("driver") or "")
        gsp = str(g.get("gsp") or "")
        row_rail = "rail"
        tcol = "bright"
        if drv == "lost":
            st_s = " 掉卡: 总线失联 " if ZH else " FAIL: LOST "
            st_col = "bad_inv"
            row_rail = "rail_bad"
            tcol = "bad"
        elif gsp == "failed":
            st_s = " 故障: GSP 异常 " if ZH else " FAIL: GSP "
            st_col = "bad_inv"
            row_rail = "rail_bad"
            tcol = "bad"
        elif drv == "failed":
            st_s = " 故障: 驱动异常 " if ZH else " FAIL: DRV "
            st_col = "bad_inv"
            row_rail = "rail_bad"
            tcol = "bad"
        elif 7 not in columns and ecc_col == "bad":
            # When the ECC column is hidden, keep uncorrectable errors visible.
            st_s = " 故障: 显存UE " if ZH else " FAIL: ECC UE "
            st_col = "bad_inv"
            row_rail = "rail_bad"
        elif drv == "unsupported":
            st_s = "○ 已跳过" if ZH else f"{DOT_OFF} SKIP"
            st_col = "dim"
        else:
            st_s = f"{DOT} 就绪" if ZH else f"{DOT} READY"
            st_col = "ok"
            if temp is not None:
                if float(temp) >= GPU_FAIL:
                    tcol = "bad"; row_rail = "rail_bad"
                elif float(temp) >= GPU_WARN:
                    tcol = "warn"; row_rail = "rail_warn"

        temp_s = f"{int(round(float(temp)))}{DEG}" if temp is not None else f"--{DEG}"
        pwr_s = f"{int(round(float(pwr)))} W" if pwr is not None else "-- W"
        clk_s = f"{int(round(float(clk)))} MHz" if clk is not None else "-- MHz"
        fan_s = f"{int(round(float(fan)))}%" if fan is not None else "--%"

        values = [
            (bdf, "bdf"), (model, "bright"), (link, "val" if link != "--" else "dim"),
            (temp_s, tcol), (pwr_s, "bright" if pwr is not None else "dim"),
            (clk_s, "val" if clk is not None else "dim"), (fan_s, "val" if fan is not None else "dim"),
            (ecc_s, ecc_col), (st_s, st_col),
        ]
        emit_row(col_cells(gspec, [values[i] for i in columns]), row_rail)

    if WIDE and not compact_v:
        emit_blank()

# ==============================================================================
# 5. ROW 3: POWER & THERMAL | BUS / STORAGE / CHECKS (2-col on >=100 cols)
# ==============================================================================
has_power = bool(psus or pwr_wave or fans)
has_ras = bool(smarts or scope_raw == "full" or any(v is not None for v in (aer, sel, bert)))

def build_power_panel(col_w):
    inner_w = col_w - 1
    rows = []
    if not has_power:
        return rows
    n_psu = len(psus)
    if ZH:
        pt_r = f"电源 {n_psu}/{n_psu} 冗余 " if n_psu >= 2 else (f"电源 {n_psu} 路在位 " if n_psu == 1 else "供电采样中 ")
        rows.append((lr_spans([(" 供电与散热", "hdr")], [(pt_r, "ok" if n_psu >= 1 else "dim")], inner_w), "rail"))
    else:
        pt_r = f"PSU {n_psu}/{n_psu} REDUNDANT " if n_psu >= 2 else (f"PSU {n_psu} ACTIVE " if n_psu == 1 else "SAMPLING ")
        rows.append((lr_spans([(" POWER & THERMAL", "hdr")], [(pt_r, "ok" if n_psu >= 1 else "dim")], inner_w), "rail"))
    rows.append(([(" " + HAIR * max(8, inner_w - 2), "sep")], "rail_dim"))

    draw_w = f"{int(round(float(pwr_wave[-1])))} W" if pwr_wave else "-- W"
    psu_bits = []
    if len(psus) <= 2:
        for p in psus:
            nm = clean_psu_name(p)
            wt = f"{int(round(float(p['watts'])))}W" if p.get("watts") is not None else "--W"
            sh = f" {int(round(float(p['share_pct'])))}%" if p.get("share_pct") is not None else ""
            psu_bits.append(f"{nm} {wt}{sh}")
        psu_str = (" (" + " / ".join(psu_bits) + ")") if psu_bits else ""
    else:
        for p in psus[:4]:
            nm = clean_psu_name(p)
            wt = f"{int(round(float(p['watts'])))}W" if p.get("watts") is not None else "--W"
            psu_bits.append(f"{nm}:{wt}")
        psu_str = " (" + " ".join(psu_bits) + ")"
    rows.append(([
        (" 整机功耗  " if ZH else " Total     ", "label"),
        (draw_w, "bright" if pwr_wave else "dim"),
        (psu_str, "val"),
    ], "rail"))

    wv_str, w_lo, w_hi = sparkline(pwr_wave, target_len=trend_len)
    wv_rng = f"{w_lo}{RARR}{w_hi}W " if (w_lo is not None and w_hi is not None) else "-- "
    rows.append((lr_spans([
        (" 功耗波形  " if ZH else " Wave      ", "label"),
        (wv_str, "wave" if wv_str != "--" else "dim"),
    ], [(wv_rng, "label")], inner_w), "rail"))

    fan_s = f"{int(max(float(fn['rpm']) for fn in fans))} RPM" if fans else "-- RPM"
    if ZH:
        rows.append((lr_spans([(" 机箱散热  ", "label"), (f"风扇峰值 {fan_s}", "bright" if fans else "dim")], [], inner_w), "rail"))
    else:
        rows.append((lr_spans([(" Thermal   ", "label"), (f"Fan Peak {fan_s}", "bright" if fans else "dim")], [], inner_w), "rail"))
    return rows

def parse_ras_field(val, plus_prefix=True):
    """Parse AER/SEL/BERT from int/float/str/dict/list(status)/None without raising."""
    if val is None:
        return "--", "none"
    if isinstance(val, bool):
        if val:
            return ("异常" if ZH else "ERR"), "bad"
        return ("+0" if plus_prefix else "0"), "ok"
    if isinstance(val, (int, float)):
        n = int(val)
        return (f"+{n}" if plus_prefix else str(n)), ("warn" if n > 0 else "ok")
    if isinstance(val, str):
        s = val.strip()
        if not s:
            return "--", "none"
        if re.fullmatch(r"[+-]?\d+", s):
            n = int(s)
            return (f"+{n}" if plus_prefix else str(n)), ("warn" if n > 0 else "ok")
        u = s.upper()
        if u in ("PASS", "OK", "CLEAN"):
            return ("正常" if ZH else "OK"), "ok"
        if u in ("WARN", "WARNING"):
            return ("告警" if ZH else "WARN"), "warn"
        if u in ("FAIL", "FAILED", "ERROR", "ERR"):
            return ("失败" if ZH else "FAIL"), "bad"
        if u in ("SKIP", "SKIPPED", "NA", "N/A"):
            return "--", "none"
        return clean_text(s)[:8] or "--", "none"
    if isinstance(val, dict):
        for k in ("delta", "count", "errors", "new", "total"):
            v = val.get(k)
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                n = int(v)
                return (f"+{n}" if plus_prefix else str(n)), ("warn" if n > 0 else "ok")
        for k in ("status", "state"):
            if val.get(k) is not None:
                return parse_ras_field(val.get(k), plus_prefix=plus_prefix)
        return "--", "none"
    if isinstance(val, list):
        items = [x for x in val if x is not None]
        if not items:
            return "--", "none"
        if all(isinstance(x, (int, float)) and not isinstance(x, bool) for x in items):
            n = int(sum(items))
            return (f"+{n}" if plus_prefix else str(n)), ("warn" if n > 0 else "ok")
        sts = [str(x).strip().upper() for x in items]
        if any(x in ("FAIL", "FAILED", "ERROR", "ERR") for x in sts):
            return ("失败" if ZH else "FAIL"), "bad"
        if any(x in ("WARN", "WARNING") for x in sts):
            return ("告警" if ZH else "WARN"), "warn"
        if any(x in ("PASS", "OK", "CLEAN") for x in sts):
            return ("正常" if ZH else "OK"), "ok"
        return "--", "none"
    return "--", "none"

def build_ras_panel(col_w):
    inner_w = col_w - 1
    rows = []
    if not has_ras:
        return rows
    aer_s, aer_sev = parse_ras_field(aer, plus_prefix=True)
    sel_s, sel_sev = parse_ras_field(sel, plus_prefix=True)
    bert_s, bert_sev = parse_ras_field(bert, plus_prefix=False)
    sevs = (aer_sev, sel_sev, bert_sev)
    ras_fail = "bad" in sevs
    ras_warn = (not ras_fail) and ("warn" in sevs)
    pending = "none" in sevs
    ras_col = "bad" if ras_fail else "warn" if ras_warn else "dim" if pending else "ok"
    r_rail = "rail_bad" if ras_fail else "rail_warn" if ras_warn else "rail"
    titles = ({"bad": "存在故障", "warn": "存在告警", "dim": "待复查", "ok": "总线正常"} if ZH
              else {"bad": "FAULT", "warn": "WARN", "dim": "PENDING", "ok": "CLEAN"})
    title = " 总线 / 存储 / 校验" if ZH else " BUS / STORAGE / CHECKS"
    rows.append((lr_spans([(title, "hdr")], [(titles[ras_col] + " ", ras_col)], inner_w), r_rail))
    rows.append(([(" " + HAIR * max(8, inner_w - 2), "sep")], "rail_dim"))

    sep_m = f" {MID} "
    summary = []
    for key, val, sev in zip(("AER", "SEL", "BERT"), (aer_s, sel_s, bert_s), sevs):
        if summary:
            summary.append((sep_m, "dim"))
        summary.append((key + " " + (titles["dim"] if sev == "none" else val), "dim" if sev == "none" else sev))
    prefix = " 总线/BMC  " if ZH else " Bus/BMC   "
    if dw(prefix) + spans_w(summary) > inner_w:
        prefix = " "
    rows.append(([(prefix, "label")] + summary, r_rail))

    if smarts:
        bad_devs = [
            clean_text(it.get("device") or "disk").strip().split("/")[-1]
            for it in smarts
            if (it.get("reading") or {}).get("smart_passed") is False
        ]
        sm_bad = bool(bad_devs)
        lbl_s = " 硬盘监控  " if ZH else " Storage   "
        r_tag = (("不写盘 " if not sm_bad else "异常 ") if ZH else ("RO SMART " if not sm_bad else "FAULT "))
        avail_sm = inner_w - dw(lbl_s) - dw(r_tag) - 1
        if len(smarts) <= 2:
            sm_parts = []
            for item in smarts:
                dev = clean_text(item.get("device") or "disk").strip().split("/")[-1]
                rd = item.get("reading") or {}
                tc = rd.get("temperature_c")
                tc_s = f"{int(round(float(tc)))}{DEG}" if tc is not None else f"--{DEG}"
                ok_v = rd.get("smart_passed")
                st_t = ("故障" if ZH else "FAIL") if ok_v is False else (("正常" if ZH else "OK") if ok_v is True else "--")
                sm_parts.append(f"{dev} {tc_s} {st_t}")
            sm_txt = sep_m.join(sm_parts)
        else:
            temps = [
                int(round(float((it.get("reading") or {})["temperature_c"])))
                for it in smarts
                if (it.get("reading") or {}).get("temperature_c") is not None
            ]
            if temps:
                t_rng = f"{min(temps)}-{max(temps)}{DEG}" if min(temps) != max(temps) else f"{temps[0]}{DEG}"
            else:
                t_rng = f"--{DEG}"
            if sm_bad:
                bad_list = ",".join(bad_devs[:2]) + (f"+{len(bad_devs) - 2}" if len(bad_devs) > 2 else "")
                bad_one = bad_devs[0] + (f"+{len(bad_devs) - 1}" if len(bad_devs) > 1 else "")
                if ZH:
                    cands = [
                        f"{len(smarts)} 盘 {len(bad_devs)} 故障({bad_list}) {t_rng}",
                        f"{len(smarts)} 盘 {len(bad_devs)} 故障({bad_list})",
                        f"{len(smarts)} 盘 {len(bad_devs)} 故障({bad_one})",
                    ]
                else:
                    cands = [
                        f"{len(smarts)} disks {len(bad_devs)} FAIL({bad_list}) {t_rng}",
                        f"{len(smarts)} disks {len(bad_devs)} FAIL({bad_list})",
                        f"{len(smarts)} disks {len(bad_devs)} FAIL({bad_one})",
                    ]
                sm_txt = next((c for c in cands if dw(c) <= avail_sm), cands[-1])
            else:
                def _disk_kind(it):
                    rd = it.get("reading") or {}
                    dev_l = str(it.get("device") or "").strip().split("/")[-1].lower()
                    tran = str(
                        it.get("tran") or it.get("transport") or it.get("interface") or it.get("kind")
                        or rd.get("tran") or rd.get("transport") or rd.get("interface") or rd.get("kind") or ""
                    ).lower()
                    mod_l = str(rd.get("model") or "").lower()
                    if "nvme" in tran or "nvme" in dev_l:
                        return "NVMe"
                    if "sas" in tran or "sas" in mod_l:
                        return "SAS"
                    if "sata" in tran or "ata" in tran:
                        return "SATA"
                    if "scsi" in tran:
                        return "SCSI"
                    if "raid" in tran or "阵列" in tran:
                        return "RAID"
                    if re.match(r"^sd[a-z]", dev_l):
                        return "SATA"
                    return "盘" if ZH else "Disk"

                k_counts = {}
                for it in smarts:
                    k = _disk_kind(it)
                    k_counts[k] = k_counts.get(k, 0) + 1
                k_order = [k for k in ("NVMe", "SAS", "SATA", "SCSI", "RAID") if k in k_counts] + [
                    k for k in k_counts if k not in ("NVMe", "SAS", "SATA", "SCSI", "RAID")
                ]
                st_ok = "正常" if ZH else "OK"
                fallback = f"{len(smarts)} 块盘 {t_rng} {st_ok}" if ZH else f"{len(smarts)} disks {t_rng} {st_ok}"
                if len(k_order) == 1 and k_order[0] == "盘":
                    sm_txt = fallback
                else:
                    grp_wide = " + ".join(f"{k_counts[k]}{TIMES}{k}" for k in k_order)
                    grp_tight = "+".join(f"{k_counts[k]}{TIMES}{k}" for k in k_order)
                    cands = [
                        f"{grp_wide} {t_rng} {st_ok}",
                        f"{grp_tight} {t_rng} {st_ok}",
                        f"{grp_wide} {t_rng}",
                        f"{grp_tight} {t_rng}",
                        fallback,
                    ]
                    sm_txt = next((c for c in cands if dw(c) <= avail_sm), fallback)
        rows.append((lr_spans([
            (lbl_s, "label"),
            (sm_txt, "bad" if sm_bad else "bright"),
        ], [(r_tag, "bad" if sm_bad else "label")], inner_w), "rail_bad" if sm_bad else "rail"))
    else:
        rows.append(([
            (" 硬盘监控  " if ZH else " Storage   ", "label"),
            ("暂无盘片读数" if ZH else "No SMART telemetry", "dim"),
        ], "rail"))

    if pending:
        rows.append(([(" 压测结束后复查硬件事件" if ZH else " Hardware events checked after burn-in", "dim")], "rail"))
    else:
        rows.append(([(" 硬件事件复查  " if ZH else " Hardware events  ", "label"),
                      (titles[ras_col], ras_col)], r_rail))
    return rows

if has_power or has_ras:
    if WIDE:
        lw = (W - 2) // 2
        rw = W - 2 - lw
        emit_two_col(build_power_panel(lw), build_ras_panel(rw))
    else:
        # Compact 2-line power + smart on 80x24
        if has_power:
            prows = build_power_panel(W)
            if len(prows) >= 3:
                emit_row(prows[2][0], prows[2][1])
            if len(prows) >= 5:
                emit_row(prows[4][0], prows[4][1])
        if has_ras:
            rrows = build_ras_panel(W)
            if len(rrows) >= 4:
                emit_row(rrows[2][0], rrows[2][1])
                if smarts:
                    emit_row(rrows[3][0], rrows[3][1])

# ==============================================================================
# 6. ROW 4: BOTTOM EVENT RAIL (Dim hairline + timestamped sanitized hardware events)
# ==============================================================================
clean_events = []
for e in raw_events:
    code = str(e.get("code") or "").strip()
    name = str(e.get("name") or "").strip()
    if FORBID_RE.search(code) or FORBID_RE.search(name):
        continue
    st = str(e.get("status") or "INFO").strip().upper()
    if ZH:
        label = name or EVENT_ZH.get(code, code)
        st_disp = STATUS_ZH.get(st, st)
    else:
        if code in EVENT_EN:
            label = EVENT_EN[code]
        elif code:
            label = code.replace("_", " ").title()
        else:
            label = "".join(ch for ch in name if 32 <= ord(ch) <= 126).strip() or "Hardware Event"
        st_disp = st
    stamp = re.search(r"\b(\d\d:\d\d:\d\d)\b", clean_text(e.get("time") or "").replace("T", " ").rstrip("Z"))
    ev_ts = stamp[1] if stamp else "--:--:--"
    clean_events.append((ev_ts, st, st_disp, clean_text(label)))

# Remove decorative whitespace before sacrificing telemetry on a short VT.
if len(frame) + 2 > ROWS:
    for idx in range(len(frame) - 1, -1, -1):
        if len(frame) + 2 <= ROWS:
            break
        plain = re.sub(r"\033\[[0-9;]*[mK]", "", frame[idx])
        if not plain.strip(" " + HAIR + RAIL):
            del frame[idx]
if len(frame) > ROWS - 2:
    frame = frame[:ROWS - 2]
    emit([("  更多读数见报告" if ZH else "  More readings in report", "dim")])
else:
    emit_rule()
    n_events = min(len(clean_events), ROWS - len(frame) - 1)
    if n_events:
        for ev_ts, st, st_disp, label in clean_events[-n_events:]:
            ecol = {"FAIL": "bad", "WARN": "warn", "PASS": "ok"}.get(st, "dim")
            emit([(f" {ev_ts}  ", "dim"), (f"[{st_disp}]  ", ecol), (label, "bad" if st == "FAIL" else "val")])
while len(frame) < ROWS - 1:
    emit_blank()
mid = " · " if UNICODE else " - "
emit(lr_spans([("  KLBurn" + mid + ("现场监测" if ZH else "LIVE MONITOR"), "label")],
              [("完整结果见报告  " if ZH else "See report for details  ", "label")], W), band=True)
sys.stdout.write("\n".join(frame))
PY
}

# 无遥测文件时的压测仪表盘与硬盘仪表盘共用进度和底栏。
_ui_burn_progress() {
  _ui_python "$1" "$(ui_lang)" "$_PANEL_COLOR_ACTIVE" <<'PYBURN'
print(stepper(int(sys.argv[1]), 3, "full", sys.argv[2] == "zh", True, int(sys.argv[3])))
PYBURN
  dash_progress "$@"
}

_ui_burn_footer() {
  local w="$1" footer="  KLBurn · Keep power and USB connected"
  ui_is_cjk && footer="  KLBurn · 测试进行中，请勿断电或拔出 U 盘"
  box_rule "$w"
  printf '%s%s%s%s%s' "${PC[band]}" "${PC[bright]}" "$(_ui_fit_cols "$w" "$footer")" "${PC[rst]}" "${PC[eol]}"
}

# ---------------------------------------------------------------- 仪表盘：整屏
# dash_burn <宽> <抬头右侧> <阶段名> <已用秒> <总秒>
dash_burn() {
  local w="$1" right="$2" phase="$3" elapsed="$4" total="$5"

  # ---- CPU：逐颗 ----
  local -A freq=() temp=() busy=()
  local p v model; model="$(cpu_model_display)"
  while read -r p v; do [[ -n "$p" ]] && freq[$p]="$v"; done < <(cpu_freq_per_pkg)
  while read -r p v; do [[ -n "$p" ]] && busy[$p]="$v"; done < <(cpu_pkg_busy_pct)
  local i=0
  while read -r p v; do
    [[ -n "$p" ]] || continue
    temp[$i]="$v"; i=$(( i + 1 ))
  done < <(cpu_temp_per_pkg)

  local cpu_data="" idxs
  idxs="$(printf '%s\n' "${!freq[@]}" "${!temp[@]}" "${!busy[@]}" | grep -E '^[0-9]+$' | sort -un)"
  [[ -n "$idxs" ]] || idxs="0"
  while read -r p; do
    [[ -n "$p" ]] || continue
    cpu_data+="${p}|${model}|${freq[$p]:-}|${temp[$p]:-}|${busy[$p]:-}"$'\n'
  done <<< "$idxs"

  # ---- 内存 / 存储 / 网口：各一行汇总 ----
  local mu mt ce ue memline
  read -r mu mt < <(mem_used_total_mb)
  read -r ce ue < <(mem_ecc_counts)
  if [[ "$mu" =~ ^[0-9]+$ && "$mt" =~ ^[0-9]+$ ]]; then
    memline="$(awk -v u="$mu" -v t="$mt" 'BEGIN{printf "Used   %.0f / %.0f GB", u/1024, t/1024}')"
  else
    memline="Used   --"
  fi

  local nic_up=0 nic_all=0 n st
  for n in /sys/class/net/*; do
    [[ -e "$n/device" ]] || continue
    nic_all=$(( nic_all + 1 ))
    st="$(cat "$n/operstate" 2>/dev/null || true)"
    [[ "$st" == "up" ]] && nic_up=$(( nic_up + 1 ))
  done

  local gpu_data="" g_idx g_name g_temp g_pow g_clk g_util g_mem
  gpu_mem_total_init
  while IFS='|' read -r g_idx g_name g_temp g_pow g_clk g_util g_mem; do
    [[ -n "$g_idx" ]] || continue
    local g_tot; g_tot="$(awk -v i="$g_idx" '$1==i{print $2; exit}' <<< "$GPU_MEM_TOTAL")"
    gpu_data+="${g_idx}|${g_name}|${g_mem}|${g_tot}|${g_temp}|${g_pow}|${g_util}"$'\n'
  done < <(gpu_status_rows)

  local gpu_lost; gpu_lost="$(gpu_lost_rounds)"
  local gpu_gone=0
  [[ -z "$gpu_data" ]] && (( gpu_lost >= GPU_LOST_ROUNDS )) && gpu_gone=1

  local body=$(( 3 + 1 + $(_nlines "$cpu_data") + 1 + 2 + 4 ))
  if [[ -n "$gpu_data" ]]; then
    local ng; ng="$(_nlines "$gpu_data")"
    body=$(( body + 2 + (ng < DASH_GPU_MAX ? ng : DASH_GPU_MAX + 1) ))
  elif (( gpu_gone == 1 )); then
    body=$(( body + 2 ))
  fi
  brand_fit "$body"

  screen_home
  if ui_is_cjk; then right="$(ui_profile_label "$right")"; fi
  brand_bar "$w" "$right"
  box_rule "$w"
  if ui_is_unicode; then _ui_burn_progress "$w" "$elapsed" "$total"; fi
  local metrics
  metrics="$(
    box_row3 "$w" "" "$phase" ""
    box_rule "$w"
    dash_cpu_rows "$w" "${cpu_data%$'\n'}"
    box_sep "$w"
    local ecolor="none"
    if   [[ "$ue" =~ ^[0-9]+$ ]] && (( ue > 0 )); then ecolor="bad"
    elif [[ "$ce" =~ ^[0-9]+$ ]] && (( ce > 0 )); then ecolor="warn"
    elif [[ "$ce" =~ ^[0-9]+$ && "$ue" =~ ^[0-9]+$ ]]; then ecolor="ok"
    fi
    if ui_is_cjk; then
      box_row "$w" "  内存   ${memline/Used/已用}    ECC  可纠 $ce / 不可纠 $ue" "$ecolor"
    else
      box_row "$w" "$(printf '  MEMORY   %-26s ECC  CE %s / UE %s' "$memline" "$ce" "$ue")" "$ecolor"
    fi

    local ncolor="none"
    if   (( nic_up > 0 ));  then ncolor="ok"
    elif (( nic_all > 0 )); then ncolor="dim"
    fi
    if ui_is_cjk; then box_row "$w" "  网络   $nic_all 个网口，$nic_up 个已连接" "$ncolor"
    else box_row "$w" "$(printf '  NETWORK  %d ports, %d up' "$nic_all" "$nic_up")" "$ncolor"; fi
    if [[ -n "$gpu_data" ]]; then
      box_sep "$w"
      dash_gpu_rows "$w" "${gpu_data%$'\n'}"
    elif (( gpu_gone == 1 )); then
      box_sep "$w"
      box_row "$w" "  GPU      $(ui_t gpu_lost_msg)" bad
    fi
  )"
  if ui_is_unicode; then
    _ui_body "$metrics" "$((ROWS - 7))"
    _ui_burn_footer "$w"
  else
    printf '%s\n' "$metrics"
    box_rule "$w"
    dash_progress "$w" "$elapsed" "$total"
    box_rule "$w"
  fi
  screen_end
}

# dash_disk <宽> <抬头右侧> <阶段名> <已用秒> <总秒>
dash_disk() {
  local w="$1" right="$2" phase="$3" elapsed="$4" total="$5"
  local data="" name rd wr iops d base read_sum=0 write_sum=0 io_sum=0
  while read -r name rd wr iops; do
    [[ -n "$name" ]] || continue
    local wanted=0
    for d in "${DISK_CAND[@]:-}"; do
      base="$(basename "${d:-}")"
      [[ "$base" == "$name" ]] && { wanted=1; break; }
    done
    (( wanted )) || continue
    read_sum=$((read_sum + rd))
    write_sum=$((write_sum + wr))
    io_sum=$((io_sum + iops))
    data+="${name}|${rd}|${wr}|${iops}|$(disk_temp_c "$name")"$'\n'
  done < <(disk_io_rates)

  local body=$(( 3 + 4 ))
  if [[ -n "$data" ]]; then body=$(( body + 1 + $(_nlines "$data") ))
  else body=$(( body + 1 )); fi
  brand_fit "$body"

  screen_home
  if ui_is_cjk; then right="$(ui_profile_label "$right")"; fi
  brand_bar "$w" "$right"
  box_rule "$w"
  if ui_is_unicode; then
    _ui_burn_progress "$w" "$elapsed" "$total"
    local -a disks=()
    if [[ -n "$data" ]]; then mapfile -t disks <<< "${data%$'\n'}"; fi
    local count="${#disks[@]}" limit=$((ROWS - 11)) start=0 summary
    if (( count > limit )); then start=$((elapsed / 6 % ((count + limit - 1) / limit) * limit)); fi
    local last=$((start + limit))
    (( last > count )) && last=$count
    if ui_is_cjk; then
      summary="共 $count 块硬盘"
    else
      summary="$count disks"
    fi
    if (( count > limit )); then summary+="  [$((start + 1))-$last]"; fi
    box_row3 "$w" "  $phase" "" "$summary"
    box_rule "$w"
    if (( count )); then
      printf -v data '%s\n' "${disks[@]:start:limit}"
      _ui_body "$(dash_disk_rows "$w" "${data%$'\n'}")" "$((ROWS - 10))"
      if ui_is_cjk; then
        box_row3 "$w" "读 $read_sum MB/s" "写 $write_sum MB/s" "$io_sum IOPS"
      else
        box_row3 "$w" "R $read_sum MB/s" "W $write_sum MB/s" "$io_sum IOPS"
      fi
    else
      _ui_body "$(box_row "$w" "  $(ui_t disk_warming_msg)")" "$((ROWS - 9))"
    fi
    _ui_burn_footer "$w"
  else
    box_row3 "$w" "" "$phase" ""
    box_rule "$w"
    if [[ -n "$data" ]]; then
      dash_disk_rows "$w" "${data%$'\n'}"
    else
      box_row "$w" "  $(ui_t disk_warming_msg)"
    fi
    box_rule "$w"
    dash_progress "$w" "$elapsed" "$total"
    box_rule "$w"
  fi
  screen_end
}

# ================================================================
# 开机后、压测前的「机器配置核对」面板
# ================================================================

_CFG_TITLES=(); _CFG_BODIES=(); _CFG_ORIG=(); _CFG_SHOWN=()

cfg_reset() { _CFG_TITLES=(); _CFG_BODIES=(); _CFG_ORIG=(); _CFG_SHOWN=(); }

cfg_add() {
  local title="$1" body="$2" cap="${3:-99}" n
  body="$(printf '%s\n' "$body" | grep . || true)"
  [[ -n "$body" ]] || return 0
  n="$(printf '%s\n' "$body" | grep -c . || true)"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  (( n > 0 )) || return 0
  _CFG_TITLES+=("$title"); _CFG_BODIES+=("$body"); _CFG_ORIG+=("$n")
  _CFG_SHOWN+=("$(( n < cap ? n : cap ))")
}

_cfg_sec_rows() {
  local i="$1"
  if (( _CFG_SHOWN[i] >= _CFG_ORIG[i] )); then printf '%s' "${_CFG_ORIG[i]}"
  else printf '%s' "$(( _CFG_SHOWN[i] + 1 ))"; fi
}

_cfg_height() {
  local h=3 i
  for i in "${!_CFG_TITLES[@]}"; do
    h=$(( h + 1 + $(_cfg_sec_rows "$i") ))
    (( i > 0 )) && h=$(( h + 1 ))
  done
  printf '%s' $(( h + 1 ))
}

cfg_fit() {
  local budget="$1" guard=0 best bestn i
  while (( $(_cfg_height) > budget )) && (( guard < 400 )); do
    guard=$(( guard + 1 ))
    best=-1; bestn=1
    for i in "${!_CFG_SHOWN[@]}"; do
      (( _CFG_SHOWN[i] > bestn )) && { bestn="${_CFG_SHOWN[i]}"; best="$i"; }
    done
    (( best < 0 )) && break
    _CFG_SHOWN[best]=$(( _CFG_SHOWN[best] - 1 ))
  done
}

# cfg_panel <宽> <抬头右侧>  -> Open-Right 完整面板
cfg_panel() {
  local w="$1" right="$2" i n line
  brand_bar "$w" "$right"
  box_rule "$w"
  box_row3 "$w" "$(ui_t cfg_scope_prefix)$(ui_scope_label "${KLB_SCOPE:-full}")" "$(ui_t hdr_config_review)" ""
  box_rule "$w"
  local rowcolor title more
  local -A headings=([SYSTEM]=系统 [CPU]=处理器 [MEMORY]=内存 [STORAGE]=存储 [NETWORK]=网卡 [GPU]=显卡 [PLATFORM]=平台)
  for i in "${!_CFG_TITLES[@]}"; do
    (( i > 0 && ! ${cfg_compact:-0} )) && box_sep "$w"
    title="${_CFG_TITLES[i]}"
    if ui_is_cjk; then title="${headings[$title]:-$title}"; fi
    if (( ${cfg_compact:-0} && _CFG_SHOWN[i] < _CFG_ORIG[i] )); then
      title+="  (${_CFG_SHOWN[i]}/${_CFG_ORIG[i]})"
    fi
    box_row "$w" "  $title" hdr
    n=0
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      n=$(( n + 1 ))
      if (( _CFG_SHOWN[i] < _CFG_ORIG[i] && n > _CFG_SHOWN[i] )); then
        (( ${cfg_compact:-0} )) && break
        more=$(( _CFG_ORIG[i] - _CFG_SHOWN[i] ))
        if ui_is_cjk; then box_row "$w" "    另有 $more 项，详见报告" dim
        else box_row "$w" "    ... and $more more (all included in the report)" dim; fi
        break
      fi
      rowcolor="none"
      case "$line" in
        *"[TESTABLE]"*)                 rowcolor="warn" ;;
        *"[MOUNTED]"*|*"[TEST MEDIA]"*) rowcolor="ok" ;;
        *" UP "*)                       rowcolor="ok" ;;
        *"no link"*)                    rowcolor="dim" ;;
      esac
      if ui_is_cjk; then
        case "${_CFG_TITLES[i]}" in
          SYSTEM)
            line="${line/#  Manufacturer  /  厂商          }"; line="${line/ Product   / 产品      }"
            line="${line/#  Serial        /  序列号        }"; line="${line/#  Asset tag /  资产标签  }" ;;
          CPU)
            line="${line/Total /合计 }"; line="${line/ logical CPUs/ 个逻辑处理器}"
            line="${line/NUMA nodes/NUMA 节点}"; line="${line/Microcode/微码}" ;;
          MEMORY)
            line="${line/Installed/已安装}"; line="${line/Populated/已用插槽}"
            line="${line/ slots/}"; line="${line/OS sees/系统识别}" ;;
          STORAGE)
            line="${line/%[[]TESTABLE]/[可测试]}"; line="${line/%[[]MOUNTED]/[已挂载]}"
            line="${line/%[[]TEST MEDIA]/[启动盘]}" ;;
          NETWORK)
            line="${line/ UP / 已连接 }"; line="${line/ DOWN / 断开 }"
            line="${line/no link/无链路}"; line="${line/unknown/未知}" ;;
          GPU) line="${line/ Driver / 驱动 }" ;;
          PLATFORM)
            line="${line/not detected/未检测到}"; line="${line/present (IPMI)/已检测到 (IPMI)}"
            line="${line/ present, / 在位，}"; line="${line/ with AC input/ 路接入交流电}"; line="${line/ FW / 固件 }" ;;
        esac
      fi
      box_row "$w" "  $line" "$rowcolor"
    done <<< "${_CFG_BODIES[i]}"
  done
  box_rule "$w"
}

# ---------------------------------------------------------------- 各段的内容
cfg_system_body() {
  local f="${1:-$RAW_DIR}/dmidecode-system.txt"
  [[ -f "$f" ]] || return 0
  awk 'BEGIN{RS="";FS="\n"}
    function val(line,   s) { s = line; sub(/^[[:space:]]*[^:]+:[[:space:]]*/, "", s); return s }
    /^Handle .*\nSystem Information/ {
      for (i=1;i<=NF;i++) {
        if ($i ~ /^[[:space:]]+Manufacturer:/)  mfr = val($i)
        if ($i ~ /^[[:space:]]+Product Name:/)  prd = val($i)
        if ($i ~ /^[[:space:]]+Serial Number:/) sn  = val($i)
      }
    }
    /^Handle .*\nBIOS Information/ {
      for (i=1;i<=NF;i++) {
        if ($i ~ /^[[:space:]]+Version:/)      bv = val($i)
        if ($i ~ /^[[:space:]]+Release Date:/) bd = val($i)
      }
    }
    /^Handle .*\nBase Board Information/ {
      for (i=1;i<=NF;i++)
        if ($i ~ /^[[:space:]]+Asset Tag:/) at = val($i)
    }
    END {
      if (mfr != "" || prd != "")
        printf "  Manufacturer  %-26.26s Product   %s\n", mfr, prd
      if (sn != "" || bv != "")
        printf "  Serial        %-26.26s BIOS      %s%s\n", sn, bv, (bd != "" ? " (" bd ")" : "")
      if (at != "" && at !~ /Not Specified|To be filled|Default string/)
        printf "  Asset tag     %s\n", at
    }' "$f" 2>/dev/null
}

cfg_cpu_body() {
  local raw="${1:-$RAW_DIR}"
  local f="$raw/lscpu.txt" ci="$raw/cpuinfo.txt"
  [[ -f "$f" ]] || return 0
  local model sockets cps tps cpus numa mc
  model="$(awk -F': +' '/^Model name:/{print $2; exit}' "$f" 2>/dev/null)"
  sockets="$(awk -F': +' '/^Socket\(s\):/{print $2; exit}' "$f" 2>/dev/null)"
  cps="$(awk -F': +' '/^Core\(s\) per socket:/{print $2; exit}' "$f" 2>/dev/null)"
  tps="$(awk -F': +' '/^Thread\(s\) per core:/{print $2; exit}' "$f" 2>/dev/null)"
  cpus="$(awk -F': +' '/^CPU\(s\):/{print $2; exit}' "$f" 2>/dev/null)"
  numa="$(awk -F': +' '/^NUMA node\(s\):/{print $2; exit}' "$f" 2>/dev/null)"
  mc="$(awk -F': ' '/^microcode/{print $2; exit}' "$ci" 2>/dev/null)"
  [[ -n "$model" ]] || return 0

  local cores=""
  if [[ "$cps" =~ ^[0-9]+$ && "$tps" =~ ^[0-9]+$ ]]; then
    cores="$(printf '%dC/%dT' "$cps" $(( cps * tps )))"
  fi
  printf '  %s x %-30.30s %s\n' "${sockets:-1}" "$model" "$cores"
  local tail=""
  [[ -n "$cpus" ]] && tail="Total ${cpus} logical CPUs"
  [[ -n "$numa" ]] && tail="${tail}    NUMA nodes ${numa}"
  [[ -n "$mc"   ]] && tail="${tail}    Microcode ${mc}"
  [[ -n "$tail" ]] && printf '  %s\n' "$tail"
}

cfg_memory_body() {
  local raw="${1:-$RAW_DIR}"
  local memf="$raw/dmidecode-memory.txt" mi="$raw/meminfo.txt"
  [[ -f "$memf" ]] || return 0
  local installed visible slots populated kind speed one
  installed="$(dmi_installed_mem_mb "$memf")"
  if [[ -f "$mi" ]]; then visible="$(os_visible_mem_mb "$mi")"; else visible="$(os_visible_mem_mb)"; fi
  [[ "$installed" =~ ^[0-9]+$ ]] || return 0
  (( installed > 0 )) || return 0

  slots="$(awk '/^Memory Device$/{n++} END{printf "%d", n}' "$memf" 2>/dev/null)"
  populated="$(awk '/^\tSize:[[:space:]]+[0-9]+/{n++} END{printf "%d", n}' "$memf" 2>/dev/null)"
  kind="$(awk -F': ' '/^\tType: (DDR|LPDDR)/{print $2; exit}' "$memf" 2>/dev/null)"
  speed="$(awk -F': ' '/^\tConfigured Memory Speed: [0-9]/{print $2; exit}' "$memf" 2>/dev/null)"
  one="$(awk -F': ' '/^\tSize: [0-9]+ (MB|GB)/{print $2; exit}' "$memf" 2>/dev/null)"
  printf '  Installed %d GB' "$(( installed / 1024 ))"
  [[ "$populated" =~ ^[0-9]+$ ]] && (( populated > 0 )) && \
    printf ' (%d x %s%s%s)' "$populated" "${one:-?}" \
      "${kind:+ $kind}" "${speed:+-${speed%% *}}"
  printf '\n'
  local l2="  Populated ${populated:-?}/${slots:-?} slots"
  [[ "$visible" =~ ^[0-9]+$ ]] && (( visible > 0 )) && \
    l2="$(printf '  Populated %s/%s slots        OS sees %.1f GB' \
          "${populated:-?}" "${slots:-?}" "$(awk -v v="$visible" 'BEGIN{print v/1024}')")"
  printf '%s\n' "$l2"
}

cfg_storage_body() {
  local rec path size model serial rota tran pttype
  for rec in "${DISK_INFO[@]:-}"; do
    [[ -n "$rec" ]] || continue
    IFS='|' read -r path size model serial rota tran pttype <<< "$rec"
    printf '  %-14s %9s  %-26.26s SN %-14.14s [TESTABLE]\n' \
      "$path" "$size" "$model" "${serial:--}"
  done
  local e epath esize emodel ewhy tag
  for e in "${DISK_EXCLUDED[@]:-}"; do
    [[ -n "$e" ]] || continue
    IFS='|' read -r epath esize emodel ewhy <<< "$e"
    case "$ewhy" in
      "has a mounted partition") tag="[MOUNTED]" ;;
      *"KLBurn USB"*)           tag="[TEST MEDIA]" ;;
      *)                        continue ;;
    esac
    printf '  %-14s %9s  %-26.26s %-17s %s\n' \
      "$epath" "$esize" "$emodel" "" "$tag"
  done
}

cfg_network_body() {
  local raw="${1:-$RAW_DIR}" n ifn mac st spd model
  for n in /sys/class/net/*; do
    [[ -e "$n/device" ]] || continue
    ifn="$(basename "$n")"
    [[ "$ifn" == "lo" ]] && continue
    mac="$(cat "$n/address" 2>/dev/null || true)"
    st="$(cat "$n/operstate" 2>/dev/null || true)"
    spd="$(cat "$n/speed" 2>/dev/null || true)"
    model="$(awk -F': ' '/^model:/{print $2; exit}' "$raw/nic/${ifn}-driver.txt" 2>/dev/null)"
    [[ -n "$model" ]] || model="$(awk -F': ' '/^driver:/{print $2; exit}' "$raw/nic/${ifn}-driver.txt" 2>/dev/null)"
    [[ -n "$mac" ]] && mac="${mac:0:8}:xx:xx:xx"
    printf '  %-8s %-30.30s %-5s %8s   %s\n' \
      "$ifn" "${model:-unknown}" "$(printf '%s' "${st:-?}" | tr '[:lower:]' '[:upper:]')" \
      "$( [[ "$spd" =~ ^[0-9]+$ ]] && printf '%s Mb/s' "$spd" || printf 'no link' )" \
      "${mac:--}"
  done
}

cfg_gpu_body() {
  local raw="${1:-$RAW_DIR}" f="${1:-$RAW_DIR}/deep/nvidia-inventory.csv"
  [[ -f "$f" ]] || return 0
  awk -F', *' 'NR>1 && NF>=7 {
      mem = $7; sub(/ *MiB */, "", mem)
      if (mem+0 > 0) mem = sprintf("%.0f GB", mem/1024); else mem = "-"
      printf "  %-3s %-28.28s %-10s Driver %s\n", $1, $2, mem, $6
    }' "$f" 2>/dev/null
  : "$raw"
}

cfg_platform_body() {
  local raw="${1:-$RAW_DIR}"
  local raid fw
  raid="$(grep -iE 'RAID bus controller|Serial Attached SCSI|MegaRAID' "$raw/lspci.txt" 2>/dev/null \
          | head -1 | sed -E 's/^[0-9a-f:.]+ [^:]+: //; s/ \[[0-9a-f]{4}:[0-9a-f]{4}\].*$//' || true)"
  if [[ -n "$raid" ]]; then
    fw="$(awk -F'= *' '/^(FW Package Build|Firmware Version)/{print $2; exit}' \
          "$raw/storcli-show.txt" 2>/dev/null)"
    printf '  RAID / HBA   %-40.40s%s\n' "$raid" "${fw:+   FW $fw}"
  fi

  local bmc="not detected"
  [[ "${IPMI_OK:-0}" == "1" ]] && bmc="present (IPMI)"
  local total=0 live=0 st real n ac
  while IFS='|' read -r n _ st real; do
    psu_is_real "$real" "$n" "$raw/ipmi-sensors.txt" "$raw/ipmi-sdr.txt" || continue
    [[ "$st" == *"Present"* && "$st" != *"Not Present"* ]] || continue
    total=$(( total + 1 ))
    ac="$(psu_ac_state_any "$n" "$raw/ipmi-sensors.txt" "$raw/ipmi-sdr.txt")"
    [[ "$ac" == "present" ]] && live=$(( live + 1 ))
  done < <(psu_slot_list "$raw")
  if (( total > 0 )); then
    printf '  BMC          %-20s PSU  %d/%d present, %d with AC input\n' \
      "$bmc" "$total" "$total" "$live"
  else
    printf '  BMC          %s\n' "$bmc"
  fi
}

# ---------------------------------------------------------------- 整屏 + 倒计时
config_review() {
  ui_stage_end
  local UI_PINNED=0 cfg_compact=0
  ui_is_unicode && UI_PINNED=1
  local timeout="${1:-60}" w; w="$(panel_width)"

  cfg_reset
  cfg_add "SYSTEM"  "$(cfg_system_body)"
  cfg_add "CPU"     "$(cfg_cpu_body)"
  cfg_add "MEMORY"  "$(cfg_memory_body)"
  cfg_add "STORAGE" "$(cfg_storage_body)"  6
  cfg_add "NETWORK" "$(cfg_network_body)"  6
  cfg_add "GPU"     "$(cfg_gpu_body)"      8
  cfg_add "PLATFORM" "$(cfg_platform_body)"

  if (( ${#_CFG_TITLES[@]} == 0 )); then
    warn "Nothing collected to review - skipping the configuration review screen."
    return 0
  fi

  BRAND_COMPACT=0
  cfg_fit $(( ROWS - $(brand_rows) - 3 ))
  brand_fit $(( $(_cfg_height) + 3 ))
  (( BRAND_COMPACT )) && cfg_fit $(( ROWS - 1 - 3 ))

  local stamp; stamp="$(date '+%Y-%m-%d %H:%M:%S')"

  # 落一份纯文本存档进 raw/（关掉颜色，且强制纯 ASCII 以保证存档与锚点兼容）。
  (
    KLBURN_LANG=en; KLB_DISK_CJK=0; UI_ASCII=1; KLB_TUI_ASCII=1
    panel_palette 0
    cfg_panel "$w" "$stamp"
  ) > "$RAW_DIR/config-review.txt" 2>/dev/null || true

  info "Configuration review: ${#_CFG_TITLES[@]} sections, ${timeout}s (any key continues)"
  if (( UI_PINNED && $(_cfg_height) + 2 > ROWS )); then cfg_compact=1; fi
  screen_home
  _ui_body "$(cfg_panel "$w" "$stamp")" "$((ROWS - 1))"
  screen_end

  local start now remaining key
  start=$(date +%s)
  while :; do
    now=$(date +%s); remaining=$(( timeout - (now - start) ))
    if (( UI_PINNED )); then
      _ui_bottom "$w" "  $(ui_t cfg_prompt)  [${remaining}s]"
    fi
    (( remaining <= 0 )) && break
    if (( ! UI_PINNED )); then printf '\r\033[K      %s   [%2ds]' "$(ui_t cfg_prompt)" "$remaining"; fi
    if IFS= read -r -s -t 1 -n 1 key; then break; fi
  done

  (( UI_PINNED )) || printf '\n'
  ok "Configuration review done"
  return 0
}

# ---------------------------------------------------------------- 并发压测的仪表盘循环
progress_bar_concurrent() {
  local total="$1" label="$2"; shift 2
  ui_stage_end
  if ui_is_cjk; then label="${label/MEMORY/内存}"; fi
  local pids=("$@")
  local start w tf; start=$(date +%s); w="$(panel_width)"
  tf="${KLBURN_TELEMETRY_FILE:-${KLBURN_RUNTIME_DIR:-/run/klburn}/telemetry.json}"

  cpu_pkg_busy_pct >/dev/null 2>&1 || true

  local now elapsed alive p frame
  while :; do
    alive=0
    for p in "${pids[@]}"; do
      kill -0 "$p" 2>/dev/null && alive=$((alive+1))
    done
    now=$(date +%s); elapsed=$(( now - start ))

    if (( alive == 0 )); then elapsed="$total"; fi
    if frame="$(dash_telemetry_panel "$w" "$tf" "${DURATION_PROFILE:-}" "$elapsed" "$total")"; then
      screen_home
      printf '%s' "$frame"
      screen_end
    else
      dash_burn "$w" "${DURATION_PROFILE:-}" "$(ui_t hdr_burn_in)  $label" "$elapsed" "$total"
    fi

    (( alive == 0 )) && break
    sleep 2
  done
  if ui_is_unicode; then screen_home; fi
}

run_disk_with_dashboard() {
  local pid="$1" total="$2" label="$3"
  ui_stage_end
  if ui_is_cjk; then
    case "$label" in "SEQ WRITE") label="顺序写入" ;; "RANDOM 4K") label="随机 4K 读写" ;; esac
  fi
  local start now elapsed w; start=$(date +%s); w="$(panel_width)"
  disk_io_rates >/dev/null 2>&1 || true
  while kill -0 "$pid" 2>/dev/null; do
    now=$(date +%s); elapsed=$(( now - start ))
    dash_disk "$w" "${DURATION_PROFILE:-}" "$(ui_t hdr_disk_stress)  $label" "$elapsed" "$total"
    sleep 2
  done
  dash_disk "$w" "${DURATION_PROFILE:-}" "$(ui_t hdr_disk_stress)  $label" "$total" "$total"
  ui_is_unicode && screen_home
  wait "$pid"
  return $?
}
