#!/usr/bin/env bash
# KLBurn 2.1.1 H2+ Open-Right Cold-Cyan 2-Column ANSI-16 Cockpit & i18n 回归测试
#
#   ./tests/test-ui-h2plus.sh
#
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$ROOT/rootfs/opt/klburn/lib"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# shellcheck source=../rootfs/opt/klburn/lib/core.sh
source "$LIB/core.sh"
# shellcheck source=../rootfs/opt/klburn/lib/ui.sh
source "$LIB/ui.sh"

# ⚠️ 断言函数定义在 source core.sh 之后，避免被 core.sh 的 ok() 覆盖
PASS=0; FAIL=0
ok()  { printf '  \033[32mOK\033[0m   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n     期望 [%s] 实际 [%s]\n' "$1" "$2" "$3"; FAIL=$((FAIL+1)); }
check() { [[ "$2" == "$3" ]] && ok "$1" || bad "$1" "$2" "$3"; }
strip_ansi() { LC_ALL=C sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g'; }

check_disp_width() {
  local expected="$1" text="$2"
  python3 -c '
import sys, unicodedata
exp = int(sys.argv[1])
bad = 0
for line in sys.stdin.read().splitlines():
    w = sum(2 if unicodedata.east_asian_width(c) in ("W", "F") else 1 for c in line)
    if w != exp:
        bad += 1
print(bad)
' "$expected" <<< "$text"
}

KLBURN_VERSION="2.1.1"
PRODUCT_NAME="KLBurn"
BRAND_TAGLINE="Server Factory Burn-in Test"
KLB_CLOCK="14:30:18"
KLB_SERIAL="KL2609A04182"
ROWS=34
BRAND_COMPACT=1
C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'
C_CYN=$'\033[1;36m'; C_GRY=$'\033[0;37m'; C_BLD=$'\033[1m'; C_RST=$'\033[0m'

printf '{"phase":' > "$TMP/truncated.json"
for broken in "$TMP/truncated.json" "$TMP"; do
  dash_telemetry_panel 100 "$broken" > "$TMP/broken.out" 2> "$TMP/broken.err"
  rc=$?
  check "遥测文件 ${broken##*/} 截断或无法读取时返回 1，屏幕无残帧与 traceback" yes \
    "$([[ "$rc" == 1 && ! -s "$TMP/broken.out" && ! -s "$TMP/broken.err" ]] && echo yes)"
done
(
  KLBURN_LANG=zh; UI_ASCII=0; KLB_TUI_ASCII=0; COLS=100
  KLBURN_TELEMETRY_FILE="$TMP/truncated.json"
  cpu_pkg_busy_pct() { :; }
  alive_count=1
  kill() { (( alive_count-- > 0 )); }
  sleep() { :; }
  dash_burn() { printf 'fallback %s/%s\n' "$4" "$5"; }
  progress_bar_concurrent 120 CPU 123
) > "$TMP/fallback.out" 2> "$TMP/fallback.err"
check "损坏遥测在压测中和最终帧均回退到基础仪表盘，不输出 traceback" yes \
  "$([[ ! -s "$TMP/fallback.err" && "$(grep -c '^fallback ' "$TMP/fallback.out")" == 2 &&
     "$(<"$TMP/fallback.out")" == *'fallback 120/120'* ]] && echo yes)"

cat > "$TMP/telemetry_burn.json" <<'EOF'
{
  "v": 2,
  "phase": "burn",
  "state": "running",
  "scope": "full",
  "edition": "full",
  "cpu": [
    {"socket": 0, "temp_c": 67.0, "freq_mhz": 3100.0, "power_w": 195.0, "headroom_c": 28.0, "trend_c": [62, 63, 64, 65, 66, 67]},
    {"socket": 1, "temp_c": 70.0, "freq_mhz": 3080.0, "power_w": 198.0, "headroom_c": 25.0, "trend_c": [65, 66, 67, 68, 69, 70]}
  ],
  "gpu": [
    {"bdf": "0000:41:00.0", "model": "RTX 4090", "link": "G4x16", "temp_c": 70.0, "power_w": 302.0, "clock_mhz": 2250.0, "fan_pct": 55.0, "ecc": {"ce": 0, "ue": 0}, "driver": "ready", "gsp": null}
  ],
  "mem": {"topology": [{"slot": "A1", "size": "32 GB"}], "coverage_pct": 95.0, "verified_bytes": 1099511627776, "edac_ce": 0.0, "edac_ue": 0.0, "serial_duplicates": 0.0},
  "psu": [
    {"slot": "PS1", "watts": 270.0, "share_pct": 50.9},
    {"slot": "PS2", "watts": 260.0, "share_pct": 49.1}
  ],
  "power_w": [440, 480, 512, 530],
  "fan_rpm": [{"name": "FAN1", "rpm": 7800}],
  "smart": [{"device": "sda", "reading": {"model": "Demo SSD", "temperature_c": 37, "smart_passed": true}}],
  "aer": 0,
  "sel": 0,
  "bert": 0,
  "events": [
    {"seq": 1, "code": "stress_gpu", "name": "显卡压力测试", "status": "PASS"},
    {"seq": 2, "code": "upload_stage2", "name": "Stage 2 已推送 正在上传 内部报告", "status": "INFO"}
  ],
  "upload": {"enabled": false, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF

cat > "$TMP/telemetry_gpu_fail.json" <<'EOF'
{
  "v": 2,
  "phase": "burn",
  "state": "running",
  "scope": "gpu",
  "edition": "full",
  "cpu": [],
  "gpu": [
    {"bdf": "0000:41:00.0", "model": "RTX 4090", "link": "G4x16", "temp_c": 70.0, "power_w": 302.0, "clock_mhz": 2250.0, "fan_pct": 55.0, "ecc": {}, "driver": "failed", "gsp": "failed"}
  ],
  "mem": null,
  "psu": [],
  "power_w": [],
  "fan_rpm": [],
  "smart": [],
  "events": [{"seq": 1, "code": "stress_gpu", "name": "显卡压力测试", "status": "FAIL"}],
  "upload": {"enabled": true, "stage": 2, "ack_seq": 1, "queued": 1}
}
EOF

cat > "$TMP/telemetry_offline.json" <<'EOF'
{
  "v": 2,
  "phase": "burn",
  "scope": "full",
  "upload": {"enabled": true, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF

# 离线排队：本地出队已推进到 stage 2、queued>0，但从未收到服务端 ACK。
# 这不是“联网中”，必须显示离线；stage/queued 不能当作在线证据。
cat > "$TMP/telemetry_queued.json" <<'EOF'
{
  "v": 2,
  "phase": "burn",
  "scope": "full",
  "upload": {"enabled": true, "stage": 2, "ack_seq": 0, "queued": 3}
}
EOF

cat > "$TMP/telemetry_explicit_online.json" <<'EOF'
{
  "v": 2,
  "phase": "burn",
  "scope": "full",
  "upload": {"enabled": true, "online": true, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF

cat > "$TMP/telemetry_explicit_connected.json" <<'EOF'
{
  "v": 2,
  "phase": "burn",
  "scope": "full",
  "upload": {"enabled": true, "connected": true, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF

# 显式 online=false 即使 ack_seq>0 也只能算离线（回退仅在 online 缺席时生效）。
cat > "$TMP/telemetry_explicit_offline.json" <<'EOF'
{
  "v": 2,
  "phase": "burn",
  "scope": "full",
  "upload": {"enabled": true, "online": false, "stage": 2, "ack_seq": 7, "queued": 2}
}
EOF

# 公开构建：即使携带 online/ack 字段也绝不能出现同步字样。
cat > "$TMP/telemetry_public_online.json" <<'EOF'
{
  "v": 2,
  "phase": "burn",
  "scope": "full",
  "upload": {"enabled": false, "online": true, "ack_seq": 9, "queued": 0}
}
EOF

echo "=== 1. H2+ 真正双列 Unicode 驾驶舱（匹配视觉规范，无 +===+ / +---+，100% 纯中英文）==="
KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
for w in 80 100 120; do
  zh_frame="$(dash_telemetry_panel "$w" "$TMP/telemetry_burn.json" "STANDARD" 612 900)"
  check "zh (${w}列) 每行显示宽度恰好 ${w} 列" "0" "$(check_disp_width "$w" "$zh_frame")"
  check "zh (${w}列) 零右侧竖线/加号" "0" "$(printf '%s\n' "$zh_frame" | grep -cE '[|+▎│]$' || true)"
  check "zh (${w}列) 零旧式 +===+ 或 +---+" "0" "$(printf '%s\n' "$zh_frame" | grep -cE '\+[=-]{3,}' || true)"
  check "zh (${w}列) 含左竖轨 ▎、细横线 ─、重进度条 ━" "yes" \
    "$([[ "$zh_frame" == *"▎"* && "$zh_frame" == *"─"* && "$zh_frame" == *"━"* ]] && echo yes || echo no)"
done

zh_120="$(dash_telemetry_panel 120 "$TMP/telemetry_burn.json" "STANDARD" 612 900)"
check "zh 120列顶栏含 KLBURN、SN、USB 已挂载与时钟" "yes" \
  "$([[ "$zh_120" == *"KLBURN 2.1.1 · 全量"* && "$zh_120" == *"SN: KL2609A04182"* && "$zh_120" == *"● USB 已挂载"* && "$zh_120" == *"14:30:18"* ]] && echo yes || echo no)"
check "zh 120列含 5 步阶段步进器与 68% 进度条" "yes" \
  "$([[ "$zh_120" == *"01 硬件采集 ✓"* && "$zh_120" == *"02 基准验证 ✓ › [03 满载烤机] › 04 压后差分 › 05 生成报告"*"10:12 / 15:00"* && "$zh_120" == *"68%"* && "$zh_120" == *"剩余 04:48"* ]] && echo yes || echo no)"
check "zh 120列 CPU 与 内存 双列并排在同一行" "1" \
  "$(printf '%s\n' "$zh_120" | grep -cE '^▎ CPU · 双路处理器.*▎ 内存 · 系统内存' || true)"
check "zh 120列 供电与散热 与 总线 / 存储 / 校验 双列并排在同一行" "1" \
  "$(printf '%s\n' "$zh_120" | grep -cE '^▎ 供电与散热.*▎ 总线 / 存储 / 校验' || true)"
check "zh 120列 全宽 GPU BDF 表包含链路、风扇与 ● 就绪" "1" \
  "$(printf '%s\n' "$zh_120" | grep -cE '0000:41:00\.0.*RTX 4090.*G4×16.*55%.*● 就绪' || true)"
check "zh 120列 100% 纯中文（零英文旧标签混杂）" "0" \
  "$(printf '%s\n' "$zh_120" | grep -cE 'MEMORY|CHASSIS|HEADRM|EVENT|Verified|\[PASS\]|STATE |FREQ |TEMP |POWER |STANDARD' || true)"

KLBURN_LANG=en; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
en_120="$(dash_telemetry_panel 120 "$TMP/telemetry_burn.json" "STANDARD" 612 900)"
check "英文五步条区分基准和满载" yes "$([[ "$en_120" == *'01 COLLECT ✓ › 02 BENCH ✓ › [03 BURN-IN] › 04 VERIFY › 05 REPORT'* ]] && echo yes)"
check "en Unicode (120列) 每行显示宽度恰好 120 列" "0" "$(check_disp_width 120 "$en_120")"
check "en Unicode (120列) 含左竖轨 ▎、细横线 ─、重进度条 ━" "yes" \
  "$([[ "$en_120" == *"▎"* && "$en_120" == *"─"* && "$en_120" == *"━"* ]] && echo yes || echo no)"
check "en Unicode (120列) CPU 与 MEMORY 双列并排" "1" \
  "$(printf '%s\n' "$en_120" | grep -cE '^▎ CPU · 2 SOCKETS.*▎ MEMORY · SYSTEM RAM' || true)"
check "en Unicode (120列) POWER & THERMAL 与 BUS / STORAGE / CHECKS 双列并排" "1" \
  "$(printf '%s\n' "$en_120" | grep -cE '^▎ POWER & THERMAL.*▎ BUS / STORAGE / CHECKS' || true)"
check "en Unicode (120列) 100% 纯英文（零 CJK 汉字泄漏）" "0" \
  "$(python3 -c 'import sys; s=sys.stdin.read(); print(sum(1 for c in s if "\u4e00"<=c<="\u9fff"))' <<< "$en_120")"

echo
echo "=== 2. 干净 ASCII 回退模式（UI_ASCII=1，零非 ASCII，零 +===+ / +---+）==="
KLBURN_LANG=en; KLB_DISK_CJK=0; UI_ASCII=1; KLB_TUI_ASCII=1; panel_palette 0
for w in 80 100 120; do
  frame="$(dash_telemetry_panel "$w" "$TMP/telemetry_burn.json" "STANDARD" 612 900)"
  check "ASCII (${w}列) 零右侧竖线/加号" "0" "$(printf '%s\n' "$frame" | grep -cE '[|+]$' || true)"
  check "ASCII (${w}列) 零旧式 +===+ 或 +---+" "0" "$(printf '%s\n' "$frame" | grep -cE '\+[=-]{3,}' || true)"
  check "ASCII (${w}列) 每行宽度恰好 ${w} 列" "0" "$(awk -v w="$w" 'length($0) != w { c++ } END { printf "%d", c+0 }' <<< "$frame")"
  check "ASCII (${w}列) 纯可打印 ASCII" "0" "$(LC_ALL=C grep -nvE '^[ -~]*$' <<< "$frame" | grep -c . || true)"
done
ascii_120="$(dash_telemetry_panel 120 "$TMP/telemetry_burn.json" "STANDARD" 612 900)"
check "ASCII 120列同样保留双列 CPU | MEMORY" "1" "$(printf '%s\n' "$ascii_120" | grep -cE '^\| CPU.*\| MEMORY' || true)"
check "ASCII 120列显示 Verified 1.00 TB" "1" "$(printf '%s\n' "$ascii_120" | grep -c 'Verified 1.00 TB' || true)"
check "ASCII 120列显示 PSU 分担与 SMART" "yes" \
  "$([[ "$ascii_120" == *"PS1 270W 51%"* && "$ascii_120" == *"sda 37C OK"* ]] && echo yes || echo no)"

echo
echo "=== 3. ANSI 16-Color SGR（冷青 + 绿 + 红底故障标，去色 == 无色版）==="
KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0
panel_palette 1
col_zh="$(dash_telemetry_panel 120 "$TMP/telemetry_burn.json" "STANDARD" 612 900)"
col_fail="$(dash_telemetry_panel 120 "$TMP/telemetry_gpu_fail.json" "QUICK" 180 600)"
panel_palette 0
plain_zh="$(dash_telemetry_panel 120 "$TMP/telemetry_burn.json" "STANDARD" 612 900)"
plain_fail="$(dash_telemetry_panel 120 "$TMP/telemetry_gpu_fail.json" "QUICK" 180 600)"
check "zh 120列上色去转义 == 不上色" "$plain_zh" "$(printf '%s' "$col_zh" | strip_ansi)"
check "zh GPU 故障帧上色去转义 == 不上色" "$plain_fail" "$(printf '%s' "$col_fail" | strip_ansi)"
check "Unicode 帧使用标准青、绿与灰" "yes" \
  "$([[ "$col_zh" == *$'\033[1;36m'* && "$col_zh" == *$'\033[1;32m'* && "$col_zh" == *$'\033[37m'* ]] && echo yes || echo no)"
# grep status 1 means a complete search with zero matches; 2 is an error.
color_scan_rc=0
grep -rEn '(38|48);(5|2);' "$ROOT/rootfs/opt/klburn" || color_scan_rc=$?
check "盘内所有脚本与资源均无扩展色 SGR" 1 "$color_scan_rc"
# Exercise the same binary PPM gate used by the QEMU harness.
if python3 - "$ROOT/tests/lib/fbterm-pixels.py" "$TMP/frame.ppm" <<'PYPIX'
import subprocess
import sys
from pathlib import Path

gate, frame = sys.argv[1], Path(sys.argv[2])
bg, ink = bytes((11, 17, 27)), bytes((89, 107, 130))
raster = bytearray(bg * (1280 * 800))
rule = 26 * 1280 * 3
raster[rule:rule+1278*3] = ink * 1278

def probe(data, expected, reason=""):
    frame.write_bytes(b"P6\n1280 800\n255\n" + data)
    result = subprocess.run([sys.executable, gate, "--require-rule", frame],
                            capture_output=True, text=True)
    assert result.returncode == expected and reason in result.stderr, result

probe(raster, 0)
footer, cursor = bytes((28, 48, 71)), bytes((168, 185, 206))
for width, height in ((9, 18), (11, 22)):
    pinned = raster.copy()
    grid = 1280 // width * width
    bar = grid - 2 * width
    for y in range(792 - height, 792):
        start = y * 3840
        pinned[start:start+bar*3] = footer * bar
        pinned[start+grid*3:start+3840] = bytes((1280 - grid) * 3)
    probe(pinned, 0)
    for x, y in ((42, 790), (42, 791), (1279, 791), (42, 792)):
        broken = pinned.copy()
        pos = (1280*y + x) * 3
        broken[pos:pos+3] = cursor
        probe(broken, 1, "bottom")

    # Only a complete one-cell underline at the end of the 11x22 bar is valid.
    if width == 11:
        pos = (1280*791 + bar) * 3
        pinned[pos:pos+width*3] = cursor * width
        probe(pinned, 0)
        for offset, color in ((pos, bg), (pos-3840, cursor)):
            broken = pinned.copy()
            broken[offset:offset+3] = color
            probe(broken, 1, "bottom")
broken = raster.copy()
for x in range(8, 1278, 9):
    broken[rule+x*3:rule+x*3+3] = bg
probe(broken, 1, "horizontal rule")
probe(raster[:-3] + ink, 1, "bottom")
probe(bytearray(len(raster)), 1, "background")
broken = raster.copy()
for y in range(100, 118):
    broken[y*3840:y*3840+54] = bytes((85, 255, 85))*18
probe(broken, 1, "VGA background")
PYPIX
then ok "QEMU 像素守卫接受完整横线，拦截断续横线、底边裁切、黑底及局部 VGA 色块"
else bad "QEMU 像素守卫正反样本" "全部符合预期" "见上方断言"; fi

# Use a real PTY for the negative cases: TERM or a stale launcher marker alone
# must never initialize an SSH, serial or ordinary local terminal.
cat > "$TMP/probe-palette.sh" <<'PROBE'
source "$LIB/core.sh"
source "$LIB/ui.sh"
echo "$FBTERM_DISPLAY"
PROBE
for scenario in pipe ssh serial tty; do
  (
    export LIB
    export KLBURN_FBTERM_VT=/dev/tty1 KLBURN_FBTERM=1 TERM=fbterm
    case "$scenario" in
      pipe) bash "$TMP/probe-palette.sh" ;;
      ssh|serial|tty)
        case "$scenario" in
          ssh) export SSH_TTY=/dev/pts/3 ;;
          serial) export KLBURN_FBTERM_VT=/dev/ttyS0 TERM=linux ;;
          tty) unset KLBURN_FBTERM ;;
        esac
        if [[ "$OSTYPE" == darwin* ]]; then
          python3 - "$TMP/probe-palette.sh" <<'PY'
import os, pty, subprocess, sys
master, slave = pty.openpty()
result = subprocess.run(["bash", sys.argv[1]], stdin=slave, stdout=slave, stderr=slave, check=True)
sys.stdout.buffer.write(os.read(master, 65536))
os.close(slave)
os.close(master)
PY
        else
          script -qec "bash '$TMP/probe-palette.sh'" /dev/null
        fi ;;
    esac
  ) > "$TMP/palette-$scenario"
  check "$scenario 不触发 fbterm 私有调色或 VT 切换" 0 "$(tr -d '\r\n' < "$TMP/palette-$scenario")"
done
check "Unicode 正常帧背景限深蓝灰" "0" "$(python3 -c '
import re, sys
s = sys.stdin.read()
bad = 0
for m in re.finditer(r"\x1b\[([0-9;]*)m", s):
    parts = [p for p in m.group(1).split(";") if p != ""]
    i = 0
    while i < len(parts):
        code = int(parts[i])
        if code == 38:
            i += 3 if (i + 1 < len(parts) and parts[i + 1] == "5") else 5
            continue
        if code == 48 or (40 <= code <= 47 and code != 44) or (100 <= code <= 107) or code == 7:
            bad += 1
        i += 1
print(bad)
' <<< "$col_zh")"
check "GPU GSP 故障帧带红底反显故障标（41;1;37m）与 故障: GSP" "yes" \
  "$([[ "$col_fail" == *"41;1;37m"* && "$plain_fail" == *"故障: GSP"* ]] && echo yes || echo no)"

echo
for lang in zh en; do
  KLBURN_LANG="$lang"
  for sample in 'null null 巡检中 CHECKING' '0 null 巡检中 CHECKING' '0 0 0_错误 0_ERR' '2 0 存在告警 WARN' 'null 2 发现异常 FAULT'; do
    read -r ce ue zh en <<< "$sample"
    jq --argjson ce "$ce" --argjson ue "$ue" '.mem.edac_ce=$ce | .mem.edac_ue=$ue' \
      "$TMP/telemetry_burn.json" > "$TMP/memory.json"
    for width in 80 120; do
      expected="$en"; [[ "$lang" == zh ]] && expected="$zh"
      expected="${expected//_/ }"
      frame="$(dash_telemetry_panel "$width" "$TMP/memory.json" STANDARD 612 900)"
      check "$lang ${width}列 EDAC($ce,$ue) 显示 $expected" yes \
        "$([[ "$frame" == *"$expected"* ]] && echo yes || echo no)"
    done
  done
done

echo "=== 4. 顶栏隐蔽同步状态（仅内部构建 upload.enabled=true 时显示）==="
KLBURN_LANG=en; KLB_DISK_CJK=0; UI_ASCII=1; KLB_TUI_ASCII=1; panel_palette 0
KLBURN_TELEMETRY_FILE="$TMP/nonexistent.json"
bar_none="$(brand_bar 80 'BURN-IN')"
KLBURN_TELEMETRY_FILE="$TMP/telemetry_burn.json"
bar_off="$(brand_bar 80 'BURN-IN')"
KLBURN_TELEMETRY_FILE="$TMP/telemetry_gpu_fail.json"
bar_on="$(brand_bar 80 'BURN-IN')"
KLBURN_TELEMETRY_FILE="$TMP/telemetry_offline.json"
bar_idle="$(brand_bar 80 'BURN-IN')"
check "公开构建（enabled=false）与无文件一致，零同步字样" "$bar_none" "$bar_off"
check "内部构建在线（ASCII）显示 * ONLINE" "yes" "$([[ "$bar_on" == *"* ONLINE "* ]] && echo yes || echo no)"
check "内部构建离线（ASCII）显示 o OFFLINE" "yes" "$([[ "$bar_idle" == *"o OFFLINE "* ]] && echo yes || echo no)"
check "带状态的 ASCII 标题行仍恰好 80 列" "80" "${#bar_on}"

KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
KLBURN_TELEMETRY_FILE="$TMP/telemetry_gpu_fail.json"
bar_zh_on="$(brand_bar 80 '压力测试')"
KLBURN_TELEMETRY_FILE="$TMP/telemetry_offline.json"
bar_zh_idle="$(brand_bar 80 '压力测试')"
check "CJK 在线显示 ● 联网中·同步启用" "yes" "$([[ "$bar_zh_on" == *"● 联网中·同步启用"* ]] && echo yes || echo no)"
check "CJK 离线显示 ○ 离线模式" "yes" "$([[ "$bar_zh_idle" == *"○ 离线模式"* ]] && echo yes || echo no)"

# 回归 P2 #8b：stage/queued 是本地出队进度，不能证明“联网中”。
KLBURN_LANG=en; KLB_DISK_CJK=0; UI_ASCII=1; KLB_TUI_ASCII=1; panel_palette 0
KLBURN_TELEMETRY_FILE="$TMP/telemetry_queued.json"
bar_queued="$(brand_bar 80 'BURN-IN')"
check "离线排队 stage=2/queued>0 但无 ACK（ASCII）必须显示 o OFFLINE" "yes" \
  "$([[ "$bar_queued" == *"o OFFLINE "* && "$bar_queued" != *"* ONLINE"* ]] && echo yes || echo no)"
KLBURN_TELEMETRY_FILE="$TMP/telemetry_explicit_online.json"
bar_explicit_online="$(brand_bar 80 'BURN-IN')"
check "显式 upload.online=true（ASCII）显示 * ONLINE" "yes" \
  "$([[ "$bar_explicit_online" == *"* ONLINE "* ]] && echo yes || echo no)"
KLBURN_TELEMETRY_FILE="$TMP/telemetry_explicit_connected.json"
bar_explicit_connected="$(brand_bar 80 'BURN-IN')"
check "显式 upload.connected=true（ASCII）显示 * ONLINE" "yes" \
  "$([[ "$bar_explicit_connected" == *"* ONLINE "* ]] && echo yes || echo no)"
KLBURN_TELEMETRY_FILE="$TMP/telemetry_explicit_offline.json"
bar_explicit_offline="$(brand_bar 80 'BURN-IN')"
check "显式 online=false 即使 ack_seq>0（ASCII）仍显示 o OFFLINE" "yes" \
  "$([[ "$bar_explicit_offline" == *"o OFFLINE "* && "$bar_explicit_offline" != *"* ONLINE"* ]] && echo yes || echo no)"
KLBURN_TELEMETRY_FILE="$TMP/telemetry_public_online.json"
bar_public_online="$(brand_bar 80 'BURN-IN')"
check "公开构建（enabled=false）即使带 online=true 也零同步字样" "$bar_none" "$bar_public_online"

KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
KLBURN_TELEMETRY_FILE="$TMP/telemetry_queued.json"
bar_zh_queued="$(brand_bar 80 '压力测试')"
check "CJK 离线排队（stage=2/queued>0 无 ACK）显示 ○ 离线模式" "yes" \
  "$([[ "$bar_zh_queued" == *"○ 离线模式"* && "$bar_zh_queued" != *"● 联网中"* ]] && echo yes || echo no)"
KLBURN_TELEMETRY_FILE="$TMP/telemetry_explicit_online.json"
bar_zh_explicit_online="$(brand_bar 80 '压力测试')"
check "CJK 显式 online=true 显示 ● 联网中·同步启用" "yes" \
  "$([[ "$bar_zh_explicit_online" == *"● 联网中·同步启用"* ]] && echo yes || echo no)"

# dash_telemetry_panel 走的是内嵌 Python 渲染器（ui.sh ~1265），同样必须守这条规则。
KLBURN_LANG=en; KLB_DISK_CJK=0; UI_ASCII=1; KLB_TUI_ASCII=1; panel_palette 0
panel_queued="$(dash_telemetry_panel 120 "$TMP/telemetry_queued.json" "STANDARD" 612 900)"
check "面板渲染（Python）离线排队显示 o OFFLINE" "yes" \
  "$([[ "$panel_queued" == *"o OFFLINE"* && "$panel_queued" != *"* ONLINE"* ]] && echo yes || echo no)"
panel_explicit_online="$(dash_telemetry_panel 120 "$TMP/telemetry_explicit_online.json" "STANDARD" 612 900)"
check "面板渲染（Python）显式 online=true 显示 * ONLINE" "yes" \
  "$([[ "$panel_explicit_online" == *"* ONLINE"* ]] && echo yes || echo no)"
panel_explicit_connected="$(dash_telemetry_panel 120 "$TMP/telemetry_explicit_connected.json" "STANDARD" 612 900)"
check "面板渲染（Python）显式 connected=true 显示 * ONLINE" "yes" \
  "$([[ "$panel_explicit_connected" == *"* ONLINE"* ]] && echo yes || echo no)"
panel_explicit_offline="$(dash_telemetry_panel 120 "$TMP/telemetry_explicit_offline.json" "STANDARD" 612 900)"
check "面板渲染（Python）显式 online=false + ack_seq>0 仍显示 o OFFLINE" "yes" \
  "$([[ "$panel_explicit_offline" == *"o OFFLINE"* && "$panel_explicit_offline" != *"* ONLINE"* ]] && echo yes || echo no)"
panel_public_online="$(dash_telemetry_panel 120 "$TMP/telemetry_public_online.json" "STANDARD" 612 900)"
check "面板渲染（Python）公开构建带 online=true 也零同步字样" "yes" \
  "$([[ "$panel_public_online" != *"ONLINE"* && "$panel_public_online" != *"OFFLINE"* ]] && echo yes || echo no)"

KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
panel_zh_queued="$(dash_telemetry_panel 120 "$TMP/telemetry_queued.json" "STANDARD" 612 900)"
check "面板渲染（Python）CJK 离线排队显示 ○ 离线模式" "yes" \
  "$([[ "$panel_zh_queued" == *"○ 离线模式"* && "$panel_zh_queued" != *"● 联网中"* ]] && echo yes || echo no)"

echo
echo "=== 5. 现场安全红线：屏幕零提及内部报告 / 客户版 / 正在上传 / 同步中 / 补传队列 / Stage 2 ==="
for mode in "en:0:1" "en:1:0" "zh:1:0"; do
  IFS=: read -r KLBURN_LANG KLB_DISK_CJK UI_ASCII <<< "$mode"
  KLB_TUI_ASCII="$UI_ASCII"
  panel_palette 0
  KLBURN_TELEMETRY_FILE="$TMP/telemetry_gpu_fail.json"
  ALL_SCREEN="$(
    brand_bar 80 "TEST"
    dash_telemetry_panel 80 "$TMP/telemetry_burn.json" "STANDARD" 612 900
    dash_telemetry_panel 120 "$TMP/telemetry_burn.json" "STANDARD" 612 900
    dash_telemetry_panel 120 "$TMP/telemetry_gpu_fail.json" "QUICK" 180 600
    verdict_banner PASS full
    verdict_banner PASS info
    verdict_banner FAIL full
  )"
  leaks="$(printf '%s\n' "$ALL_SCREEN" | grep -iE '内部报告|internal|客户版|正在上传|同步中|补传队列|stage 2|upload|portal' | grep -c . || true)"
  check "模式 ${mode} 屏幕零违规词（含恶意注入事件行过滤）" "0" "$leaks"
done

echo
echo "=== 6. 8 卡单卡故障冷静隔离（120x34 容纳全部 8 卡，仅故障行与异常计数标红，其余 7 卡与阶段条/CPU/MEM 保持冷静）==="
cat > "$TMP/telemetry_8gpu_1fault.json" <<'EOF'
{
  "v": 2, "phase": "burn", "state": "running", "scope": "full", "edition": "full",
  "cpu_model": "Xeon Gold 6530",
  "cpu": [
    {"socket": 0, "temp_c": 71.0, "freq_mhz": 3120.0, "power_w": 245.0, "headroom_c": 24.0, "trend_c": [62, 65, 68, 70, 71]},
    {"socket": 1, "temp_c": 69.0, "freq_mhz": 3100.0, "power_w": 238.0, "headroom_c": 26.0, "trend_c": [60, 63, 66, 68, 69]}
  ],
  "gpu": [
    {"bdf": "0000:18:00.0", "model": "NVIDIA RTX 4090", "link": "Gen4x16", "temp_c": 68.0, "power_w": 420.0, "clock_mhz": 2520.0, "fan_pct": 58.0, "ecc": {"ce": 0, "ue": 0}, "driver": "ready", "gsp": null},
    {"bdf": "0000:3b:00.0", "model": "NVIDIA RTX 4090", "link": "Gen4x16", "temp_c": 69.0, "power_w": 425.0, "clock_mhz": 2520.0, "fan_pct": 60.0, "ecc": {"ce": 0, "ue": 0}, "driver": "ready", "gsp": null},
    {"bdf": "0000:5e:00.0", "model": "NVIDIA RTX 4090", "link": "Gen4x16", "temp_c": 70.0, "power_w": 422.0, "clock_mhz": 2505.0, "fan_pct": 61.0, "ecc": {"ce": 0, "ue": 0}, "driver": "ready", "gsp": null},
    {"bdf": "0000:86:00.0", "model": "NVIDIA RTX 4090", "link": "Gen4x16", "temp_c": 71.0, "power_w": 428.0, "clock_mhz": 2510.0, "fan_pct": 62.0, "ecc": {"ce": 0, "ue": 0}, "driver": "failed", "gsp": "failed"},
    {"bdf": "0000:af:00.0", "model": "NVIDIA RTX 4090", "link": "Gen4x16", "temp_c": 67.0, "power_w": 418.0, "clock_mhz": 2520.0, "fan_pct": 57.0, "ecc": {"ce": 0, "ue": 0}, "driver": "ready", "gsp": null},
    {"bdf": "0000:c4:00.0", "model": "NVIDIA RTX 4090", "link": "Gen4x16", "temp_c": 68.0, "power_w": 421.0, "clock_mhz": 2520.0, "fan_pct": 58.0, "ecc": {"ce": 0, "ue": 0}, "driver": "ready", "gsp": null},
    {"bdf": "0000:d8:00.0", "model": "NVIDIA RTX 4090", "link": "Gen4x16", "temp_c": 69.0, "power_w": 424.0, "clock_mhz": 2515.0, "fan_pct": 59.0, "ecc": {"ce": 0, "ue": 0}, "driver": "ready", "gsp": null},
    {"bdf": "0000:ec:00.0", "model": "NVIDIA RTX 4090", "link": "Gen4x16", "temp_c": 70.0, "power_w": 423.0, "clock_mhz": 2510.0, "fan_pct": 60.0, "ecc": {"ce": 0, "ue": 0}, "driver": "ready", "gsp": null}
  ],
  "mem": {"topology": [{"slot": "A1", "size": "32 GB"}, {"slot": "A2", "size": "32 GB"}], "coverage_pct": 94.0, "verified_bytes": 4398046511104, "edac_ce": 0.0, "edac_ue": 0.0, "serial_duplicates": 0.0},
  "psu": [{"slot": "PS1", "watts": 980.0}, {"slot": "PS2", "watts": 970.0}, {"slot": "PS3", "watts": 965.0}, {"slot": "PS4", "watts": 960.0}],
  "power_w": [1800, 2600, 3400, 3875],
  "fan_rpm": [{"name": "FAN1", "rpm": 9200}],
  "smart": [
    {"device": "nvme0n1", "reading": {"temperature_c": 37, "smart_passed": true}},
    {"device": "nvme1n1", "reading": {"temperature_c": 38, "smart_passed": true}},
    {"device": "nvme2n1", "reading": {"temperature_c": 39, "smart_passed": true}},
    {"device": "nvme3n1", "reading": {"temperature_c": 38, "smart_passed": true}}
  ],
  "aer": 0, "sel": 0, "bert": 0,
  "events": [{"seq": 1, "code": "stress_gpu", "name": "GPU 0000:86:00.0 GSP 固件异常", "status": "FAIL"}],
  "upload": {"enabled": false, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF
KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 1
f8_col="$(dash_telemetry_panel 120 "$TMP/telemetry_8gpu_1fault.json" "STANDARD" 612 900)"
f8_plain="$(printf '%s' "$f8_col" | strip_ansi)"
f8_lines="$(printf '%s\n' "$f8_plain" | wc -l | tr -d ' ')"
check "8 卡全量帧完整装入 120x34（行数 <= 34）" "yes" "$( (( f8_lines <= 34 )) && echo yes || echo no )"
check "8 卡全量帧每行显示宽度恰好 120 列" "0" "$(check_disp_width 120 "$f8_plain")"
f8_fb="$(dash_telemetry_panel 142 "$TMP/telemetry_8gpu_1fault.json" STANDARD 612 900 | strip_ansi)"
check "142×44 fbterm 八卡双列每行恰为 142 列" 0 "$(check_disp_width 142 "$f8_fb")"
check "八卡屏连同底部光标可放入 44 行" yes \
  "$( [[ "$(wc -l <<< "$f8_fb")" -le 43 && "$f8_fb" == *'故障: GSP'* ]] && echo yes || echo no )"
check "8 卡全部列出：7 张 ● 就绪 + 1 张 故障: GSP 异常" "yes" \
  "$( [[ "$(printf '%s\n' "$f8_plain" | grep -c '● 就绪' || true)" == "7" && "$(printf '%s\n' "$f8_plain" | grep -c '故障: GSP 异常' || true)" == "1" ]] && echo yes || echo no )"
check "单卡故障时阶段条与进度条保持冷静冷青（零 1;31m 红字污染）" "0" \
  "$(printf '%s\n' "$f8_col" | grep -E '03 满载烤机|68%' | grep -c '1;31m' || true)"
check "单卡故障时仅故障卡那一行使用红左轨/红底标，其余 7 张健康卡行零红字" "0" \
  "$(printf '%s\n' "$f8_col" | grep '● 就绪' | grep -cE '1;31m|41;1;37m' || true)"
check "单卡故障时 CPU / 内存 / 供电与散热 / 总线与存储全部冷静可见" "yes" \
  "$( [[ "$f8_plain" == *"CPU · 双路处理器"* && "$f8_plain" == *"内存 · 系统内存"* && "$f8_plain" == *"供电与散热"* && "$f8_plain" == *"总线 / 存储 / 校验"* ]] && echo yes || echo no )"

echo
echo "=== 7. Phase-1 真实 Linux 遥测 Schema 兼容（link dict / ecc_ce*+ecc_ue* / aer|sel|bert 列表与字典）==="
cat > "$TMP/telemetry_phase1_real.json" <<'EOF'
{
  "v": 2, "phase": "burn", "state": "running", "scope": "full", "edition": "full",
  "cpu_model": "Xeon Platinum 8468",
  "cpu": [
    {"socket": 0, "temp_c": 68.0, "freq_mhz": 3100.0, "power_w": 240.0, "headroom_c": 27.0, "trend_c": [58, 62, 65, 68]}
  ],
  "gpu": [
    {
      "bdf": "0000:18:00.0", "model": "NVIDIA H100 PCIe",
      "link": {"speed": "32.0 GT/s PCIe", "width": 16},
      "temp_c": 64.0, "power_w": 320.0, "clock_mhz": 1755.0, "fan_pct": 52.0,
      "ecc": {"ecc_ce_sram": 2, "ecc_ce_dram": 1, "ecc_ue_sram_parity": 0, "ecc_ue_dram": 0},
      "driver": "nvidia", "gsp": "570.124.06"
    },
    {
      "bdf": "0000:3b:00.0", "model": "NVIDIA RTX 4090",
      "link": {"speed": "16.0 GT/s", "width": 16},
      "temp_c": 67.0, "power_w": 420.0, "clock_mhz": 2520.0, "fan_pct": 58.0,
      "ecc": {"ecc_ce_sram": null, "ecc_ue_dram": null},
      "driver": "nvidia", "gsp": null
    },
    {
      "bdf": "0000:5e:00.0", "model": "NVIDIA L40S",
      "link": {"speed": "8.0 GT/s", "width": 8},
      "temp_c": 63.0, "power_w": 280.0, "clock_mhz": 2100.0, "fan_pct": 50.0,
      "ecc": {"ecc_ce_dram": 0, "ecc_ue_dram": 1},
      "driver": "nvidia", "gsp": null
    },
    {
      "bdf": "0000:86:00.0", "model": "Custom Accel",
      "link": {"speed": "12.0 GT/s", "width": 4},
      "temp_c": 60.0, "power_w": 210.0, "clock_mhz": 1800.0, "fan_pct": 45.0,
      "ecc": {"ce": 0, "ue": 0},
      "driver": "ready", "gsp": null
    }
  ],
  "mem": {"topology": [{"slot": "A1", "size": "64 GB"}], "coverage_pct": 92.0, "verified_bytes": 1099511627776, "edac_ce": 0, "edac_ue": 0, "serial_duplicates": 0},
  "psu": [{"name": "PSU1_Pout", "watts": 900.0, "share_pct": 50.0}, {"name": "PSU2_Pout", "watts": 900.0, "share_pct": 50.0}],
  "power_w": [1400, 1800],
  "fan_rpm": [{"name": "FAN1", "rpm": 7200}],
  "smart": [{"device": "nvme0n1", "reading": {"temperature_c": 36, "smart_passed": true}}],
  "aer": ["PASS"],
  "sel": ["WARN"],
  "bert": {"status": "PASS"},
  "events": [],
  "upload": {"enabled": false, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF
KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 1
p1_col="$(dash_telemetry_panel 120 "$TMP/telemetry_phase1_real.json" "STANDARD" 600 1800)"
p1_rc=$?
p1_plain="$(printf '%s' "$p1_col" | strip_ansi)"
check "Phase-1 真实 schema（link dict + ecc_ce* + aer/sel 列表 + bert dict）渲染零报错" "0" "$p1_rc"
check "Phase-1 渲染帧每行显示宽度恰好 120 列" "0" "$(check_disp_width 120 "$p1_plain")"
check "link dict 32.0 GT/s PCIe x16 -> Gen5×16" "yes" "$([[ "$p1_plain" == *"Gen5×16"* ]] && echo yes || echo no)"
check "link dict 16.0 GT/s x16 -> Gen4×16" "yes" "$([[ "$p1_plain" == *"Gen4×16"* ]] && echo yes || echo no)"
check "link dict 8.0 GT/s x8 -> Gen3×8" "yes" "$([[ "$p1_plain" == *"Gen3×8"* ]] && echo yes || echo no)"
check "link dict 未知速率 12.0 GT/s x4 回退显示 12.0 GT/s×4" "yes" "$([[ "$p1_plain" == *"12.0 GT/s×4"* ]] && echo yes || echo no)"
check "ecc_ce_sram(2)+ecc_ce_dram(1) 聚合显示 CE 3 / UE 0" "yes" "$([[ "$p1_plain" == *"CE 3 / UE 0"* ]] && echo yes || echo no)"
check "无 ECC 卡（全 null 字典）显示 -- 而不伪造 CE 0 / UE 0" "yes" \
  "$(printf '%s\n' "$p1_plain" | grep '0000:3b:00.0' | grep -q ' -- ' && ! printf '%s\n' "$p1_plain" | grep '0000:3b:00.0' | grep -q 'CE 0 / UE 0' && echo yes || echo no)"
check "ecc_ue_dram(1) 聚合显示 CE 0 / UE 1" "yes" "$([[ "$p1_plain" == *"CE 0 / UE 1"* ]] && echo yes || echo no)"
check "兼容显式 ce/ue 字段仍显示 CE 0 / UE 0" "yes" "$(printf '%s\n' "$p1_plain" | grep '0000:86:00.0' | grep -q 'CE 0 / UE 0' && echo yes || echo no)"
check "aer=['PASS'] / sel=['WARN'] / bert={'status':'PASS'} 正确渲染且标示存在告警" "yes" \
  "$([[ "$p1_plain" == *"AER 正常"* && "$p1_plain" == *"SEL 告警"* && "$p1_plain" == *"BERT 正常"* && "$p1_plain" == *"存在告警"* ]] && echo yes || echo no)"

# 再测 FAIL 列表 + dict delta + None 混合场景（英文模式）
cat > "$TMP/telemetry_phase1_fail.json" <<'EOF'
{
  "v": 2, "phase": "verify", "state": "running", "scope": "full", "edition": "full",
  "cpu": [{"socket": 0, "temp_c": 52.0, "freq_mhz": 2400.0, "power_w": 110.0, "headroom_c": 43.0}],
  "gpu": [],
  "mem": {"topology": [{"slot": "A1", "size": "64 GB"}], "coverage_pct": 100.0, "verified_bytes": 1099511627776, "edac_ce": 0, "edac_ue": 0, "serial_duplicates": 0},
  "psu": [{"slot": "PS1", "watts": 320.0}],
  "power_w": [320],
  "fan_rpm": [{"name": "FAN1", "rpm": 4800}],
  "smart": [{"device": "nvme0n1", "reading": {"temperature_c": 34, "smart_passed": true}}],
  "aer": ["PASS", "FAIL"],
  "sel": {"delta": 2},
  "bert": null,
  "events": [],
  "upload": {"enabled": false, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF
KLBURN_LANG=en; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 1
p1f_plain="$(dash_telemetry_panel 120 "$TMP/telemetry_phase1_fail.json" "STANDARD" 1800 1800 | strip_ansi)"
check "EN 模式 aer=['PASS','FAIL'] / sel={'delta':2} / bert=null 安全渲染为 FAULT" "yes" \
  "$([[ "$p1f_plain" == *"AER FAIL"* && "$p1f_plain" == *"SEL +2"* && "$p1f_plain" == *"BERT PENDING"* && "$p1f_plain" == *"FAULT"* ]] && echo yes || echo no)"

echo
echo "=== 8. disk-confirm-console.sh 字体与 UTF-8 接线 ==="
DCC="$ROOT/rootfs/opt/klburn/disk-confirm-console.sh"
check "disk-confirm-console.sh 语法正确" "0" "$(bash -n "$DCC" >/dev/null 2>&1; echo $?)"
check "disk-confirm-console.sh 启用 C.UTF-8 与 KLBURN_LANG=zh" "yes" \
      "$(grep -q 'KLBURN_LANG=zh' "$DCC" && grep -q 'KLB_DISK_CJK=1' "$DCC" && echo yes || echo no)"

echo
echo "=== 9. 存储面板 >=3 块盘类型分组（NVMe/SAS/SATA/SCSI）、宽度溢出回退与故障盘显式点名 ==="
cat > "$TMP/telemetry_mixed_disks_ok.json" <<'EOF'
{
  "v": 2, "phase": "burn", "state": "running", "scope": "full", "edition": "full",
  "cpu": [{"socket": 0, "temp_c": 62.0, "freq_mhz": 3100.0, "power_w": 180.0, "headroom_c": 33.0}],
  "gpu": [],
  "mem": {"topology": [{"slot": "A1", "size": "32 GB"}], "coverage_pct": 90.0, "verified_bytes": 1099511627776, "edac_ce": 0, "edac_ue": 0, "serial_duplicates": 0},
  "psu": [{"slot": "PS1", "watts": 310.0}],
  "power_w": [310],
  "fan_rpm": [{"name": "FAN1", "rpm": 6200}],
  "smart": [
    {"device": "nvme0n1", "tran": "nvme", "reading": {"model": "Samsung PM9A3", "temperature_c": 34, "smart_passed": true}},
    {"device": "nvme1n1", "tran": "nvme", "reading": {"model": "Samsung PM9A3", "temperature_c": 36, "smart_passed": true}},
    {"device": "sda", "tran": "sata", "reading": {"model": "ST4000NM000A", "temperature_c": 37, "smart_passed": true}},
    {"device": "sdb", "tran": "sata", "reading": {"model": "ST4000NM000A", "temperature_c": 38, "smart_passed": true}},
    {"device": "sdc", "tran": "sata", "reading": {"model": "ST4000NM000A", "temperature_c": 39, "smart_passed": true}},
    {"device": "sdd", "tran": "sata", "reading": {"model": "ST4000NM000A", "temperature_c": 40, "smart_passed": true}}
  ],
  "aer": 0, "sel": 0, "bert": 0,
  "events": [],
  "upload": {"enabled": false, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF

KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
mix_zh="$(dash_telemetry_panel 120 "$TMP/telemetry_mixed_disks_ok.json" "STANDARD" 300 900)"
check "zh 120列 混合盘分组显示 2×NVMe + 4×SATA 34-40°C 正常" "yes" \
  "$([[ "$mix_zh" == *"2×NVMe + 4×SATA 34-40°C 正常"* ]] && echo yes || echo no)"
check "zh 120列 混合盘帧每行显示宽度恰好 120 列" "0" "$(check_disp_width 120 "$mix_zh")"

KLBURN_LANG=en; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
mix_en="$(dash_telemetry_panel 120 "$TMP/telemetry_mixed_disks_ok.json" "STANDARD" 300 900)"
check "en Unicode 120列 混合盘分组显示 2×NVMe + 4×SATA 34-40°C OK" "yes" \
  "$([[ "$mix_en" == *"2×NVMe + 4×SATA 34-40°C OK"* ]] && echo yes || echo no)"
check "en Unicode 120列 混合盘帧零 CJK 泄漏" "0" \
  "$(python3 -c 'import sys; s=sys.stdin.read(); print(sum(1 for c in s if "\u4e00"<=c<="\u9fff"))' <<< "$mix_en")"

KLBURN_LANG=en; KLB_DISK_CJK=0; UI_ASCII=1; KLB_TUI_ASCII=1; panel_palette 0
mix_ascii="$(dash_telemetry_panel 120 "$TMP/telemetry_mixed_disks_ok.json" "STANDARD" 300 900)"
check "ASCII 120列 混合盘分组显示 2xNVMe + 4xSATA 34-40C OK" "yes" \
  "$([[ "$mix_ascii" == *"2xNVMe + 4xSATA 34-40C OK"* ]] && echo yes || echo no)"
check "ASCII 120列 混合盘帧纯可打印 ASCII" "0" \
  "$(LC_ALL=C grep -nvE '^[ -~]*$' <<< "$mix_ascii" | grep -c . || true)"

# SAS + SCSI 显式分类验证（sda 标 tran=scsi 不得被 ^sd[a-z] 误归为 SATA）
cat > "$TMP/telemetry_mixed_sas_scsi.json" <<'EOF'
{
  "v": 2, "phase": "burn", "state": "running", "scope": "full", "edition": "full",
  "cpu": [{"socket": 0, "temp_c": 60.0, "freq_mhz": 3000.0, "power_w": 170.0, "headroom_c": 35.0}],
  "gpu": [],
  "mem": {"topology": [{"slot": "A1", "size": "32 GB"}], "coverage_pct": 90.0, "verified_bytes": 1099511627776, "edac_ce": 0, "edac_ue": 0, "serial_duplicates": 0},
  "psu": [{"slot": "PS1", "watts": 280.0}],
  "power_w": [280],
  "fan_rpm": [{"name": "FAN1", "rpm": 6000}],
  "smart": [
    {"device": "nvme0n1", "reading": {"model": "PM9A3", "temperature_c": 35, "smart_passed": true}},
    {"device": "nvme1n1", "reading": {"model": "PM9A3", "temperature_c": 36, "smart_passed": true}},
    {"device": "sdb", "reading": {"model": "ST2400MM0129 SAS", "temperature_c": 37, "smart_passed": true}},
    {"device": "sda", "tran": "scsi", "reading": {"model": "Generic SCSI Disk", "temperature_c": 38, "smart_passed": true}}
  ],
  "aer": 0, "sel": 0, "bert": 0,
  "events": [],
  "upload": {"enabled": false, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF
KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
mix_sas_scsi="$(dash_telemetry_panel 120 "$TMP/telemetry_mixed_sas_scsi.json" "STANDARD" 300 900)"
check "zh 120列 正确区分 NVMe/SAS/SCSI（tran=scsi 的 sda 归 SCSI）" "yes" \
  "$([[ "$mix_sas_scsi" == *"2×NVMe + 1×SAS + 1×SCSI 35-38°C 正常"* ]] && echo yes || echo no)"

# 5 种混杂类型在 100 列窄双列下触发宽度溢出 -> 优雅回退为「8 块盘」
cat > "$TMP/telemetry_mixed_overflow.json" <<'EOF'
{
  "v": 2, "phase": "burn", "state": "running", "scope": "full", "edition": "full",
  "cpu": [{"socket": 0, "temp_c": 60.0, "freq_mhz": 3000.0, "power_w": 170.0, "headroom_c": 35.0}],
  "gpu": [],
  "mem": {"topology": [{"slot": "A1", "size": "32 GB"}], "coverage_pct": 90.0, "verified_bytes": 1099511627776, "edac_ce": 0, "edac_ue": 0, "serial_duplicates": 0},
  "psu": [{"slot": "PS1", "watts": 280.0}],
  "power_w": [280],
  "fan_rpm": [{"name": "FAN1", "rpm": 6000}],
  "smart": [
    {"device": "nvme0n1", "tran": "nvme", "reading": {"temperature_c": 34, "smart_passed": true}},
    {"device": "nvme1n1", "tran": "nvme", "reading": {"temperature_c": 35, "smart_passed": true}},
    {"device": "sdb", "tran": "sas", "reading": {"temperature_c": 36, "smart_passed": true}},
    {"device": "sdc", "tran": "sas", "reading": {"temperature_c": 37, "smart_passed": true}},
    {"device": "sdd", "tran": "sata", "reading": {"temperature_c": 38, "smart_passed": true}},
    {"device": "sde", "tran": "sata", "reading": {"temperature_c": 39, "smart_passed": true}},
    {"device": "sdf", "tran": "scsi", "reading": {"temperature_c": 40, "smart_passed": true}},
    {"device": "vda", "tran": "virtio", "reading": {"temperature_c": 36, "smart_passed": true}}
  ],
  "aer": 0, "sel": 0, "bert": 0,
  "events": [],
  "upload": {"enabled": false, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF
KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
mix_ovf="$(dash_telemetry_panel 100 "$TMP/telemetry_mixed_overflow.json" "STANDARD" 300 900)"
check "zh 100列 过多类型宽度溢出时回退为 8 块盘 34-40°C 正常" "yes" \
  "$([[ "$mix_ovf" == *"8 块盘 34-40°C 正常"* ]] && echo yes || echo no)"
check "zh 100列 溢出回退帧每行显示宽度恰好 100 列" "0" "$(check_disp_width 100 "$mix_ovf")"

# 故障盘显式点名（6 盘中 sda smart_passed=false）
cat > "$TMP/telemetry_mixed_disk_fail.json" <<'EOF'
{
  "v": 2, "phase": "burn", "state": "running", "scope": "full", "edition": "full",
  "cpu": [{"socket": 0, "temp_c": 62.0, "freq_mhz": 3100.0, "power_w": 180.0, "headroom_c": 33.0}],
  "gpu": [],
  "mem": {"topology": [{"slot": "A1", "size": "32 GB"}], "coverage_pct": 90.0, "verified_bytes": 1099511627776, "edac_ce": 0, "edac_ue": 0, "serial_duplicates": 0},
  "psu": [{"slot": "PS1", "watts": 310.0}],
  "power_w": [310],
  "fan_rpm": [{"name": "FAN1", "rpm": 6200}],
  "smart": [
    {"device": "nvme0n1", "tran": "nvme", "reading": {"temperature_c": 34, "smart_passed": true}},
    {"device": "nvme1n1", "tran": "nvme", "reading": {"temperature_c": 36, "smart_passed": true}},
    {"device": "/dev/sda", "tran": "sata", "reading": {"temperature_c": 40, "smart_passed": false}},
    {"device": "sdb", "tran": "sata", "reading": {"temperature_c": 37, "smart_passed": true}},
    {"device": "sdc", "tran": "sata", "reading": {"temperature_c": 38, "smart_passed": true}},
    {"device": "sdd", "tran": "sata", "reading": {"temperature_c": 39, "smart_passed": true}}
  ],
  "aer": 0, "sel": 0, "bert": 0,
  "events": [],
  "upload": {"enabled": false, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF
KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 1
df_zh_col="$(dash_telemetry_panel 120 "$TMP/telemetry_mixed_disk_fail.json" "STANDARD" 300 900)"
df_zh="$(printf '%s' "$df_zh_col" | strip_ansi)"
check "zh 120列 故障盘显式点名 6 盘 1 故障(sda) 34-40°C 且右侧标 异常" "yes" \
  "$([[ "$df_zh" == *"6 盘 1 故障(sda) 34-40°C"* && "$df_zh" == *"异常"* ]] && echo yes || echo no)"
check "zh 120列 故障盘行使用红字高亮（1;31m）" "1" \
  "$(printf '%s\n' "$df_zh_col" | grep '6 盘 1 故障(sda)' | grep -c '1;31m' || true)"
check "zh 120列 故障盘帧每行显示宽度恰好 120 列" "0" "$(check_disp_width 120 "$df_zh")"

KLBURN_LANG=en; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
df_en="$(dash_telemetry_panel 120 "$TMP/telemetry_mixed_disk_fail.json" "STANDARD" 300 900)"
check "en 120列 故障盘显式点名 6 disks 1 FAIL(sda) 34-40°C 且右侧标 FAULT" "yes" \
  "$([[ "$df_en" == *"6 disks 1 FAIL(sda) 34-40°C"* && "$df_en" == *"FAULT"* ]] && echo yes || echo no)"

KLBURN_LANG=en; KLB_DISK_CJK=0; UI_ASCII=1; KLB_TUI_ASCII=1; panel_palette 0
df_ascii="$(dash_telemetry_panel 120 "$TMP/telemetry_mixed_disk_fail.json" "STANDARD" 300 900)"
check "ASCII 120列 故障盘显式点名 6 disks 1 FAIL(sda) 34-40C" "yes" \
  "$([[ "$df_ascii" == *"6 disks 1 FAIL(sda) 34-40C"* ]] && echo yes || echo no)"

# 多故障盘（3 块故障：sda, sdb, nvme0n1 -> 显式列出前 2 块 +1）
cat > "$TMP/telemetry_mixed_disk_fail3.json" <<'EOF'
{
  "v": 2, "phase": "burn", "state": "running", "scope": "full", "edition": "full",
  "cpu": [{"socket": 0, "temp_c": 62.0, "freq_mhz": 3100.0, "power_w": 180.0, "headroom_c": 33.0}],
  "gpu": [],
  "mem": {"topology": [{"slot": "A1", "size": "32 GB"}], "coverage_pct": 90.0, "verified_bytes": 1099511627776, "edac_ce": 0, "edac_ue": 0, "serial_duplicates": 0},
  "psu": [{"slot": "PS1", "watts": 310.0}],
  "power_w": [310],
  "fan_rpm": [{"name": "FAN1", "rpm": 6200}],
  "smart": [
    {"device": "sda", "tran": "sata", "reading": {"temperature_c": 40, "smart_passed": false}},
    {"device": "sdb", "tran": "sata", "reading": {"temperature_c": 39, "smart_passed": false}},
    {"device": "nvme0n1", "tran": "nvme", "reading": {"temperature_c": 38, "smart_passed": false}},
    {"device": "nvme1n1", "tran": "nvme", "reading": {"temperature_c": 34, "smart_passed": true}},
    {"device": "sdc", "tran": "sata", "reading": {"temperature_c": 35, "smart_passed": true}},
    {"device": "sdd", "tran": "sata", "reading": {"temperature_c": 36, "smart_passed": true}}
  ],
  "aer": 0, "sel": 0, "bert": 0,
  "events": [],
  "upload": {"enabled": false, "stage": 0, "ack_seq": 0, "queued": 0}
}
EOF
KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; panel_palette 0
df3_zh="$(dash_telemetry_panel 120 "$TMP/telemetry_mixed_disk_fail3.json" "STANDARD" 300 900)"
check "zh 120列 多故障盘显示 6 盘 3 故障(sda,sdb+1) 34-40°C" "yes" \
  "$([[ "$df3_zh" == *"6 盘 3 故障(sda,sdb+1) 34-40°C"* ]] && echo yes || echo no)"

echo
echo "=== 10. FbTerm 连续线条与 H2+ 菜单/收尾屏回归 ==="
KLBURN_LANG=zh; KLB_DISK_CJK=1; UI_ASCII=0; KLB_TUI_ASCII=0; FBTERM_DISPLAY=1; panel_palette 1
fb142_col="$(dash_telemetry_panel 142 "$TMP/telemetry_8gpu_1fault.json" "STANDARD" 612 900)"
fb142_plain="$(printf '%s' "$fb142_col" | strip_ansi)"
check "fbterm 142列使用连续细横线 ― 与实心进度条 ▬" "yes" \
  "$([[ "$fb142_plain" == *"―"* && "$fb142_plain" == *"▬"* ]] && echo yes || echo no)"
check "fbterm 142列每行显示宽度恰好 142 列" "0" "$(check_disp_width 142 "$fb142_plain")"
check "fbterm 142列零右侧竖线/加号" "0" "$(printf '%s\n' "$fb142_plain" | grep -cE '[|+▎│]$' || true)"

scope_cjk="$(_select_scope_cjk_rows 142 | strip_ansi)"
check "CJK 范围菜单含左竖轨 ▎、● 默认 与 [6] 只读说明" "yes" \
  "$([[ "$scope_cjk" == *"▎"* && "$scope_cjk" == *"● 默认"* && "$scope_cjk" == *"只读"* && "$scope_cjk" == *"[6] 仅读取硬件信息"* ]] && echo yes || echo no)"
dur_cjk="$(_select_duration_cjk_rows 142 "全量老化测试" "CPU / 内存 / GPU 并发跑满上述时长。" "全量模式不执行破坏性写盘；需要测盘请选择硬盘专项。" | strip_ansi)"
check "CJK 时长菜单含左竖轨 ▎、当前范围与 ● 默认" "yes" \
  "$([[ "$dur_cjk" == *"▎"* && "$dur_cjk" == *"范围：全量老化测试"* && "$dur_cjk" == *"● 默认"* ]] && echo yes || echo no)"

info_uni_col="$(verdict_banner PASS info)"
info_uni_plain="$(printf '%s' "$info_uni_col" | strip_ansi)"
check "Unicode info 档结论屏不含绿色 1;32m 且标明非合格结论" "yes" \
  "$([[ "$info_uni_col" != *"1;32m"* && "$info_uni_plain" == *"这不是合格结论"* ]] && echo yes || echo no)"
echo "=== 11. 现场宽屏、真实事件时间与未知读数 ==="
ROWS=43; COLS=192
check "fbterm 宽屏不受 160 列上限" 190 "$(panel_width)"
check "普通终端仍保留 120 列上限" 120 "$(FBTERM_DISPLAY=0; panel_width)"
jq '.mem.verified_bytes=null | .aer=null | .sel=[] | .bert=null
    | .psu[0].slot="PSU0_Output_Powe" | .psu[1].slot="PSU1 Input Power"
    | .gpu[0] += {model:"NVIDIA GeForce RTX 4090",temp_c:34,power_w:23,
        link:{speed:"2.5 GT/s PCIe",width:16,max_speed:"16 GT/s PCIe",max_width:16}}
    | .events=[range(1;10) | {name:("事件"+tostring),code:"stress_gpu",time:("2026-12-01 10:00:0"+tostring),status:"PASS"}]' \
    "$TMP/telemetry_burn.json" > "$TMP/photo.json"
photo_col="$(dash_telemetry_panel 190 "$TMP/photo.json" STANDARD 600 1800)"
photo="$(printf '%s' "$photo_col" | strip_ansi)"
check "43 行宽屏页脚固定在末行" 43 "$(wc -l <<< "$photo" | tr -d ' ')"
check "190 列行宽" 0 "$(check_disp_width 190 "$photo")"
check "顶栏与页脚具有蓝灰背景" 2 "$(grep -cF $'\033[44m' <<< "$photo_col")"
check "宽屏去色后一致" "$photo" "$(panel_palette 0; dash_telemetry_panel 190 "$TMP/photo.json" STANDARD 600 1800)"
check "时间轨按可用高度展开九条真实事件" yes \
  "$([[ "$photo" == *10:00:01*10:00:09*现场监测* ]] && echo yes)"
check "无样本显示压测中与待复查" yes \
  "$([[ "$photo" == *'校验状态 压测中'*'AER 待复查'*'SEL 待复查'*'BERT 待复查'* && "$photo" != *总线正常* ]] && echo yes)"
check "电源传感器后缀去除" yes "$([[ "$photo" == *'PSU0 270W'*'PSU1 260W'* && "$photo" != *Powe* ]] && echo yes)"
check "进度条填满可用列，趋势线扩为 32 格" yes "$(python3 -c '
import re,sys
s=sys.stdin.read()
print("yes" if re.search("[▬―]{150,}  33%",s) and len(re.findall("[▁-█]{32}",s)) == 2 else "no")
' <<< "$photo")"
for w in 80 100 114 120 142 190; do
  card="$(dash_telemetry_panel "$w" "$TMP/photo.json" STANDARD 600 1800 | strip_ansi)"
  check "$w 列保留完整卡名、节能状态与就绪标记" yes \
    "$([[ "$card" == *'0000:41:00.0'*'NVIDIA GeForce RTX 4090'*'Gen1×16 节能'*'● 就绪'* ]] && echo yes)"
done
check "英文串口使用 ACTIVE、PENDING、IDLE" yes \
  "$(UI_ASCII=1; panel_palette 0; ascii="$(dash_telemetry_panel 142 "$TMP/photo.json" STANDARD 600 1800)"
     [[ "$ascii" == *ACTIVE*'Gen1x16 IDLE'*PENDING* ]] && echo yes)"
jq '.gpu[0].power_w=220 | .events[8].time=null' "$TMP/photo.json" > "$TMP/busy.json"
busy="$(dash_telemetry_panel 142 "$TMP/busy.json" STANDARD 600 1800 | strip_ansi)"
check "高功耗降速不提示节能，缺失时间不伪造" yes "$([[ "$busy" != *节能* && "$busy" == *'--:--:--'* ]] && echo yes)"
for size in 71:24 80:25 100:36 190:43; do
  w="${size%:*}"
  height="${size#*:}"
  ROWS="$height" dash_telemetry_panel "$w" "$TMP/photo.json" STANDARD 600 1800 > "$TMP/viewport"
  check "$size 遥测整帧无尾换行，末行固定" yes "$(python3 - "$TMP/viewport" "$height" <<'PY'
import sys
frame = open(sys.argv[1]).read()
assert frame.count("\n") == int(sys.argv[2]) - 1 and not frame.endswith("\n")
assert "现场监测" in frame.splitlines()[-1] and "[03 满载烤机]" in frame
print("yes")
PY
)"
done
echo "=== 12. 掉卡、显存 ECC、PCIe 上限与内存终态 ==="
jq '.gpu = [.gpu[0], (.gpu[0] + {bdf:"0000:42:00.0",driver:"lost"}),
           (.gpu[0] + {bdf:"0000:43:00.0",driver:"failed",gsp:"failed"})]
    | .gpu[0].ecc = {ce:123,ue:2} | del(.gpu[0].link.max_width)' "$TMP/photo.json" > "$TMP/lost.json"
lost_col="$(dash_telemetry_panel 114 "$TMP/lost.json" STANDARD 600 1800)"
lost="$(strip_ansi <<< "$lost_col")"
check "114 列在线数扣除掉卡和驱动故障，分别计数" yes \
  "$([[ "$lost" == *'1 / 3 在线'*'1 掉卡 · 1 固件异常'* ]] && echo yes)"
check "掉卡计数标红、卡行红轨并反显总线失联" yes \
  "$([[ "$lost_col" == *$'\033[1;31m1 掉卡 · 1 固件异常'* &&
      "$(grep '0000:42:00.0' <<< "$lost_col")" == $'\033[1;31m▎'*$'\033[41;1;37m 掉卡: 总线失联 '* ]] && echo yes)"
check "114 列显存 ECC 完整保留 UE 计数与型号" yes \
  "$([[ "$lost" == *'NVIDIA GeForce RTX 4090'*'CE 123 / UE 2'*'● 就绪'* ]] && echo yes)"
check "114 列混合异常行宽" 0 "$(check_disp_width 114 "$lost")"
check "缺最大宽度、掉卡或驱动故障均不标节能" yes \
  "$([[ "$lost" == *'Gen1×16'* && "$lost" != *节能* ]] && echo yes)"
jq '.gpu = [.gpu[0] + {driver:"lost",gsp:"failed"}]' "$TMP/lost.json" > "$TMP/overlap.json"
overlap="$(panel_palette 0; dash_telemetry_panel 114 "$TMP/overlap.json" STANDARD 600 1800)"
check "同一卡掉线且 GSP 异常只计掉卡，在线数为零" yes \
  "$([[ "$overlap" == *'基线: 0 / 1 在线'*'1 掉卡 · 0 固件异常'*'掉卡: 总线失联'* ]] && echo yes)"

jq '(.gpu[1].ecc, .gpu[2].ecc) = .gpu[0].ecc
    | .gpu += [.gpu[0] + {bdf:"0000:44:00.0",ecc:{ce:3,ue:0}}]' "$TMP/lost.json" > "$TMP/narrow-ue.json"
for w in 71 80; do
  narrow_ue="$(dash_telemetry_panel "$w" "$TMP/narrow-ue.json" STANDARD 600 1800)"
  ue_row="$(grep -F '0000:41:00.0' <<< "$narrow_ue")"
  check "$w 列省略 ECC 时显存 UE 红轨反显且不显示就绪" yes \
    "$([[ "$ue_row" == $'\033[1;31m▎'*$'\033[41;1;37m 故障: 显存UE '* && "$ue_row" != *就绪* ]] && echo yes)"
  check "$w 列掉卡和 GSP 故障优先，只有 CE 的卡保留就绪" yes \
    "$([[ "$narrow_ue" == *'0000:42:00.0'*'掉卡: 总线失联'*'0000:43:00.0'*'故障: GSP 异常'*'0000:44:00.0'*'● 就绪'* ]] && echo yes)"
  narrow_en="$(UI_ASCII=1; panel_palette 0; dash_telemetry_panel "$w" "$TMP/narrow-ue.json" STANDARD 600 1800)"
  check "$w 列英文串口显示显存 UE 故障并保持行宽" yes \
    "$([[ "$narrow_en" == *'0000:41:00.0'*'FAIL: ECC UE'*'0000:42:00.0'* && "$(check_disp_width "$w" "$narrow_en")" == 0 ]] && echo yes)"
done
jq '.gpu |= .[:2] | .gpu[0].ecc = {ce:1234567,ue:456}' "$TMP/lost.json" > "$TMP/lost-only.json"
lost_en="$(KLBURN_LANG=en; dash_telemetry_panel 114 "$TMP/lost-only.json" STANDARD 600 1800)"
check "英文仅掉卡时计数仍红色，反显 LOST" yes \
  "$([[ "$lost_en" == *'1/2 ONLINE'*$'\033[1;31m1 DROP · 0 GSP/DRV FAULT'*$'\033[41;1;37m FAIL: LOST '* ]] && echo yes)"
check "显存 ECC 超过 15 列改用紧凑计数" yes "$([[ "$lost_en" == *'CE1234567/UE456'* ]] && echo yes)"
jq '.gpu[0].ecc = {ce:12345678,ue:123456789012345}' "$TMP/lost-only.json" > "$TMP/large-ue.json"
large_ue="$(dash_telemetry_panel 114 "$TMP/large-ue.json" STANDARD 600 1800)"
check "超长 UE 计数优先保留完整数字" yes "$([[ "$large_ue" == *'UE123456789012345'* ]] && echo yes)"
lost_ascii="$(UI_ASCII=1; panel_palette 0; dash_telemetry_panel 114 "$TMP/lost-only.json" STANDARD 600 1800)"
check "英文串口掉卡和未知宽度无误报" yes \
  "$([[ "$lost_ascii" == *'1 DROP / 0 GSP/DRV FAULT'*'FAIL: LOST'* && "$lost_ascii" != *IDLE* ]] && echo yes)"
for status in PASS:通过 FAIL:失败 WARN:告警 SKIP:跳过; do
  jq --arg st "${status%:*}" '.events = [{code:"stress_mem",status:$st}] + .events' \
    "$TMP/photo.json" > "$TMP/mem-end.json"
  mem_zh="$(panel_palette 0; dash_telemetry_panel 142 "$TMP/mem-end.json" STANDARD 600 1800)"
  mem_en="$(UI_ASCII=1; panel_palette 0; dash_telemetry_panel 142 "$TMP/mem-end.json" STANDARD 600 1800)"
  check "并发压测未结束时内存已${status#*:}，中英文均显示终态" yes \
    "$([[ "$mem_zh" == *"校验状态 ${status#*:}"* && "$mem_en" == *"Check ${status%:*}"* ]] && echo yes)"
done

KLBURN_GPU_PRELOAD_STATE="$TMP/preload"
printf '%s\n' STATE=ready CARDS=2 USABLE=1 PM=1 DETAIL=ready > "$KLBURN_GPU_PRELOAD_STATE"
check "预加载状态含可用卡数与持久模式" yes "$([[ "$(_gpu_preload_status)" == *就绪*1/2*持久模式*开启* ]] && echo yes)"
printf '%s\n' STATE=failed DETAIL=nvidia_smi_missing > "$KLBURN_GPU_PRELOAD_STATE"
check "驱动加载失败有原因" yes "$([[ "$(_gpu_preload_status)" == *失败*缺少*nvidia-smi* ]] && echo yes)"
check "菜单初选与方向键移动均高亮" yes \
  "$(menu="$(select_duration <<< $'\033[B\n' 2>&1)"
     [[ "$menu" == *$'\033[44m'$'\033[1;32m▎'*'> '*'[2]'*'标准'*$'\033[44m'$'\033[1;36m▎'*'> '*'[3]'*'加长'* ]] && echo yes)"
FBTERM_DISPLAY=0; panel_palette 0

echo
printf '通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
exit $(( FAIL > 0 ? 1 : 0 ))
