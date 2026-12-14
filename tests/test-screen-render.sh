#!/usr/bin/env bash
# 公开夹具身份为虚构数据：FICT 前缀表示示例标识；FACE 前缀是保留 8 位十六进制形状的虚构序列号。
# 示例 MAC 使用 02:00:00:00:00:xx 本地管理地址；缺失/无效占位符与重复值守卫保持原样。
# 真实传感器/电源回放仍从私有 test_out/ 读取，不将虚构身份当作真机验收。
#
# 现场界面（配置核对面板 + 压测仪表盘）的渲染回归测试。
#
#     ./tests/test-screen-render.sh
#
# 不需要任何硬件：所有渲染函数都是纯函数，喂 fixture 就能断言。
#
# 这套测试守的是三样东西，每一样都对应"现场那块屏幕会不会变成废物"：
#
#   1. **屏幕上不许出现非 ASCII 字节。** 现场是通过 BMC 的 KVM 或串口看的，
#      字体和字符集都不受我们控制。一个 UTF-8 中文字或者一个 Unicode 制表符
#      就能把整屏顶成乱码，而那块屏幕是操作员判断机器状态的唯一依据。
#      单元测试是唯一能便宜地守住这条的地方（e2e 截图能看出来，但要 20 分钟）。
#
#   2. **80 列必须能完整显示、不折行。** 行只要超过终端宽度就会自动换行，
#      整屏重绘的行数就对不上，画出来是滚动的碎片。
#
#   3. **读不到数据要画 "--"，不能画 0，更不能整屏 N/A。** 0°C 看着像读数，
#      "--" 才是实话；而"这台机器没有显卡"应该是整块不画，不是铺一屏 N/A。
#
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$ROOT/rootfs/opt/klburn/lib"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

RAW_DIR="$TMP/raw"; RUN_DIR="$TMP"
mkdir -p "$RAW_DIR/nic" "$RAW_DIR/deep"
DISK_CAND=(); DISK_INFO=(); DISK_EXCLUDED=(); DISK_SMART=()
IPMI_OK=0
KLBURN_VERSION="9.9.9"

# ⚠️ 被测的 lib 必须**先 source**，断言助手才能定义在它们后面。
# core.sh 里也有一个 ok()（打运行日志用的）。顺序反过来的话它会把测试自己的
# ok() 顶掉 —— 屏幕上照样一行行打勾，PASS 却一个都不加，最后汇总
# "通过 0 项"。这正是 §11-13 那条不变量，本套件第一次跑就踩到了。
# 末尾还有一条自检守着这件事。
# shellcheck source=/dev/null
source "$LIB/core.sh"
# shellcheck source=/dev/null
source "$LIB/ui.sh"
# shellcheck source=/dev/null
source "$LIB/collect.sh"      # 配置面板要用 dmi_* / psu_ac_state 这几个解析函数
# shellcheck source=/dev/null
source "$LIB/stress.sh"       # 末尾那组"压测输出不许上屏"的守卫要用

# 下面绝大多数断言（列宽、字符集、行数）验的是**版面**，所以统一在关掉颜色的
# 前提下跑 —— 颜色码是零宽的，混进来只会让每条断言都要先 strip 一遍。
# 颜色本身另有一组专门的断言（见末尾「上色不许动到版面」那一节），
# 钉的是"把颜色码去掉之后必须和这里一模一样"。
PANEL_COLOR=0
panel_palette 0

PASS=0; FAIL=0
ok()   { printf '  \033[32mOK\033[0m   %s\n' "$1"; PASS=$((PASS+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n     期望 [%s] 实际 [%s]\n' "$1" "$2" "$3"; FAIL=$((FAIL+1)); }
check(){ [[ "$2" == "$3" ]] && ok "$1" || bad "$1" "$2" "$3"; }

# 断言函数名打错不能静悄悄地过去（§11-13"断言悄悄停止计数"的同款病）
command_not_found_handle() {
  printf "  \033[31mFAIL\033[0m 调用了不存在的命令 %s —— 多半是断言函数名打错了，\n" "$1"
  printf "       这条断言根本没跑。中止本套件。\n"
  kill -TERM $$
  return 127
}

# ================================================================
# 通用断言：一段渲染输出必须「全是可打印 ASCII」且「每行正好 w 列」
# ================================================================
#
# ⚠️ 别用 [^[:print:]] 之类的字符类挑非 ASCII：本套件跑在 LC_ALL=C 下，
# 而现场那台机器的 locale 也是 C（factory-test.sh 顶部 export LC_ALL=C）。
# 用 ASCII 端点的区间 [\x20-\x7e] 在任何 locale 下都成立。
non_ascii_lines() {
  LC_ALL=C grep -nvE '^[ -~]*$' <<< "$1" || true
}
wrong_width_lines() {
  local text="$1" w="$2"
  awk -v w="$w" 'length($0) != w { printf "%d:%d列 %s\n", NR, length($0), $0 }' <<< "$text"
}

assert_ascii() {   # assert_ascii <标签> <文本>
  local hits; hits="$(non_ascii_lines "$2" | grep -c . || true)"
  [[ "$hits" =~ ^[0-9]+$ ]] || hits=0
  check "$1：输出里没有非 ASCII 字节" "0" "$hits"
  (( hits )) && non_ascii_lines "$2" | head -3 | sed 's/^/       /'
}
assert_width() {   # assert_width <标签> <文本> <宽>
  local hits; hits="$(wrong_width_lines "$2" "$3" | grep -c . || true)"
  [[ "$hits" =~ ^[0-9]+$ ]] || hits=0
  check "$1：每行正好 $3 列（多一列就折行，折行整屏就废了）" "0" "$hits"
  (( hits )) && wrong_width_lines "$2" "$3" | head -3 | sed 's/^/       /'
}
nlines() { printf '%s' "$(printf '%s\n' "$1" | grep -c . || true)"; }

# ================================================================
echo "=== 框线基元 ==="

check "box_rule 是 H2+ Open-Right 细横线（无 +===+ / 无右侧 +）" "------------" "$(box_rule 12)"
check "box_sep  是 H2+ Open-Right 细分隔线（无 +---+ / 无右侧 +）" "------------" "$(box_sep 12)"
check "box_row  左对齐并补满（无右侧 |）"                     "|  hi       " "$(box_row 12 '  hi')"
LONGROW="$(box_row 12 'aaaaaaaaaaaaaaaaaaaa')"
check "box_row  超长内容要截断而不是撑长" "12" "${#LONGROW}"

check "str_put 盖在中间且不改变总长度" "abc CD hi" "$(str_put 'abcdefghi' 3 ' CD ')"
check "str_put 越界要裁掉，不许把行撑长" "9" \
      "$(printf '%s' "$(str_put 'abcdefghi' 7 'XXXXXX')" | wc -c | tr -d ' ')"
check "str_put 起点在行外时原样返回" "abcdefghi" "$(str_put 'abcdefghi' 99 'X')"

HDR="$(box_row3 80 'LEFT' 'MIDDLE' 'RIGHT')"
check "box_row3 三段都在" "yes" \
      "$(if [[ "$HDR" == *LEFT* && "$HDR" == *MIDDLE* && "$HDR" == *RIGHT* ]]; then echo yes; else echo no; fi)"
assert_width "box_row3" "$HDR" 80
check "box_row3 的右段确实贴右边且无右侧竖线" "yes" \
      "$(if [[ "$HDR" == *"RIGHT  " && "$HDR" != *"|" ]]; then echo yes; else echo no; fi)"

# ascii_clean 是整条"屏幕不许有非 ASCII"不变量的唯一收口处
check "ascii_clean 吃掉中文" "abc" "$(ascii_clean 'a中b文c')"
check "ascii_clean 吃掉 ESC 和控制字符" "[31mX" "$(ascii_clean "$(printf '\033[31mX\r')")"
check "含中文的型号串进 box_row 之后仍是纯 ASCII" "0" \
      "$(non_ascii_lines "$(box_row 40 '  Model 华为 TaiShan')" | grep -c . || true)"

# ================================================================
echo
echo "=== 仪表盘：CPU 分区 ==="

CPU2="0|Intel Xeon Gold 6430|3100|67|100
1|Intel Xeon Gold 6430|3090|65|99"

for w in 80 100 120; do
  out="$(dash_cpu_rows "$w" "$CPU2")"
  assert_ascii "CPU 分区（${w}列）" "$out"
  assert_width "CPU 分区（${w}列）" "$out" "$w"
done

out="$(dash_cpu_rows 80 "$CPU2")"
check "两颗 CPU -> 表头 1 行 + 数据 2 行" "3" "$(nlines "$out")"
check "第 0 颗的频率出现在该出现的地方" "1" \
      "$(printf '%s\n' "$out" | grep -c '#0 .*3100 MHz .*  67 C .* 100%' || true)"
check "第 1 颗单独一行（双路机一颗凉一颗烫要看得出来）" "1" \
      "$(printf '%s\n' "$out" | grep -c '#1 .*3090 MHz .*  65 C' || true)"

# 读不到温度/占用率是正常情况（温度驱动不是 coretemp 的机器很多），
# 必须画 "--"，绝不能画 0 —— 0°C 看着像读数，会让人以为传感器坏了
out="$(dash_cpu_rows 80 '0|Some CPU|||')"
check "温度读不到时画 --（不是 0）" "1" "$(printf '%s\n' "$out" | grep -c -- '--' || true)"
check "温度读不到时绝不画 0 C"     "0" "$(printf '%s\n' "$out" | grep -c '  0 C' || true)"
assert_width "CPU 分区（全空读数）" "$out" 80

check "没有 CPU 数据时整块不画（不是打一堆 N/A）" "0" "$(nlines "$(dash_cpu_rows 80 '')")"

# ================================================================
echo
echo "=== 仪表盘：GPU 分区 ==="

gpu_fixture() {   # gpu_fixture <张数>
  local n="$1" i
  for (( i = 0; i < n; i++ )); do
    printf '%d|NVIDIA H200 PCIe|%d|144384|71|598|100\n' "$i" $(( 141000 + i ))
  done
}

out="$(dash_gpu_rows 80 "$(gpu_fixture 2)")"
assert_ascii "GPU 分区" "$out"
assert_width "GPU 分区" "$out" 80
check "两张卡 -> 表头 1 行 + 数据 2 行" "3" "$(nlines "$out")"
check "显存按 已用/总量 GB 显示（逐卡各一行）" "2" \
      "$(printf '%s\n' "$out" | grep -c '137.7/141.0 GB' || true)"
check "温度/功耗/利用率都在该在的列上" "1" \
      "$(printf '%s\n' "$out" | grep -c '^|   0 .*137.7/141.0 GB .*  71 C .*  598 W .* 100%' || true)"

check "8 张卡全显示（表头 + 8）" "9" "$(nlines "$(dash_gpu_rows 80 "$(gpu_fixture 8)")")"
out9="$(dash_gpu_rows 80 "$(gpu_fixture 9)")"
check "9 张卡：显示前 8 张 + 一行收口" "10" "$(nlines "$out9")"
check "第 9 张不上屏（超出的那张不能凭空显示）" "0" \
      "$(printf '%s\n' "$out9" | grep -cE '^\|   8 ' || true)"
check "收口那行要说清楚还有几张、以及报告里都有" "1" \
      "$(printf '%s\n' "$out9" | grep -c 'and 1 more (all included in the report)' || true)"
assert_width "GPU 分区（9 张卡）" "$out9" 80

check "12 张卡时收口写 and 4 more" "1" \
      "$(dash_gpu_rows 80 "$(gpu_fixture 12)" | grep -c 'and 4 more' || true)"

# nvidia-smi 不在 / 没有显卡：整块不渲染
check "没有 GPU 数据时整块不画（无卡机器不该出现 GPU 那一块）" "0" \
      "$(nlines "$(dash_gpu_rows 80 '')")"
out="$(dash_gpu_rows 80 '0|Some GPU||||| ')"
check "显存/温度/功耗都读不到时画 --，不判故障也不画 0" "1" \
      "$(printf '%s\n' "$out" | grep -c -- '--' || true)"
assert_width "GPU 分区（全空读数）" "$out" 80

# ================================================================
echo
echo "=== 仪表盘：显卡掉线时不许再显示掉线前的缓存 ==="
#
# 1.8.0 现场实测：卡掉下总线之后，仪表盘**一直显示掉线那一刻的温度/功耗/
# 利用率**，屏幕上看起来卡还在满载跑，现场完全看不出出了事。
#
# 根因：gpu_status_rows 原先把 `last=$1`（最新采样时刻）写在 NF>=8 的花括号里，
# 而掉线后的行是 "14:07:55,No devices were found"（NF=2）—— 连时间戳都不看，
# last 就永远停在最后一次成功采样上。
GCSV="$TMP/gpu_metrics.csv"

mk_gpu_csv() {   # mk_gpu_csv <好的轮数> <掉线的轮数>
  local good="$1" lost="$2" i
  echo "time,index,name,temp_c,power_w,clock_sm_mhz,util_pct,mem_used_mb" > "$GCSV"
  for (( i = 0; i < good; i++ )); do
    printf '10:%02d:00,0,NVIDIA GeForce RTX 5090,71,485,2542,100,28935\n' "$i" >> "$GCSV"
  done
  for (( i = 0; i < lost; i++ )); do
    printf '11:%02d:00,No devices were found\n' "$i" >> "$GCSV"
  done
}

mk_gpu_csv 5 0
check "卡正常时读得到最新那轮" "1" "$(gpu_status_rows "$GCSV" | grep -c . || true)"
check "卡正常时掉线轮数为 0" "0" "$(gpu_lost_rounds "$GCSV")"

mk_gpu_csv 5 4
check "卡掉线后一行都不返回（绝不能再吐掉线前的缓存）" "0" \
      "$(gpu_status_rows "$GCSV" | grep -c . || true)"
check "掉线轮数数得对" "4" "$(gpu_lost_rounds "$GCSV")"
check "而且返回的不能是掉线前那条 485W 的旧读数" "0" \
      "$(gpu_status_rows "$GCSV" | grep -c '485' || true)"

# 抖动一两轮不算掉卡 —— 压测期间 nvidia-smi 偶尔读不到很正常，
# 一闪一个红字反而会让现场以为是误报。
mk_gpu_csv 5 1
check "只丢 1 轮：算抖动，还没到报警线" "1" "$(gpu_lost_rounds "$GCSV")"
mk_gpu_csv 5 2
check "丢 2 轮：仍未到报警线（GPU_LOST_ROUNDS=3）" "2" "$(gpu_lost_rounds "$GCSV")"

# 空文件 / 只有表头 / 文件不存在，一律不能算成掉卡
echo "time,index,name,temp_c,power_w,clock_sm_mhz,util_pct,mem_used_mb" > "$GCSV"
check "只有表头时不算掉卡" "0" "$(gpu_lost_rounds "$GCSV")"
check "文件不存在时不算掉卡（无显卡的机器不该报警）" "0" "$(gpu_lost_rounds "$TMP/nope.csv")"

# 掉线后又恢复：不算掉卡
mk_gpu_csv 5 4
printf '12:00:00,0,NVIDIA GeForce RTX 5090,70,480,2542,100,28935\n' >> "$GCSV"
check "掉线后又恢复读到 -> 掉线轮数归零" "0" "$(gpu_lost_rounds "$GCSV")"
check "恢复之后又能正常返回那一行" "1" "$(gpu_status_rows "$GCSV" | grep -c . || true)"

# ================================================================
echo
echo "=== 仪表盘：硬盘分区与进度条 ==="

DISKS="nvme0n1|1820|1650|412000|43
sda|180|175|1400|38"
out="$(dash_disk_rows 80 "$DISKS")"
assert_ascii "硬盘分区" "$out"
assert_width "硬盘分区" "$out" 80
check "两块盘 -> 表头 1 行 + 数据 2 行" "3" "$(nlines "$out")"
check "带宽和 IOPS 都在" "1" \
      "$(printf '%s\n' "$out" | grep -c 'nvme0n1 .*1820 MB/s .*1650 MB/s .*412000 .*  43 C' || true)"
check "没有硬盘数据时整块不画" "0" "$(nlines "$(dash_disk_rows 80 '')")"

PROG="$(dash_progress 80 252 600)"
assert_ascii "进度条" "$PROG"
assert_width "进度条" "$PROG" 80
check "进度条两行（耗时 + 条）" "2" "$(nlines "$PROG")"
check "已用/剩余是 HH:MM:SS" "1" \
      "$(printf '%s\n' "$PROG" | grep -c 'ELAPSED 00:04:12   REMAINING 00:05:48' || true)"
check "百分比算对" "1" "$(printf '%s\n' "$PROG" | grep -c ' 42%' || true)"
check "跑过头也不许超过 100%" "1" \
      "$(dash_progress 80 900 600 | grep -c '100%' || true)"
assert_width "进度条（跑过头）" "$(dash_progress 80 900 600)" 80
check "总时长为 0 时不崩、也不除零" "2" "$(nlines "$(dash_progress 80 0 0)")"

# ================================================================
echo
echo "=== 配置核对面板 ==="

cat > "$RAW_DIR/dmidecode-system.txt" <<'EOF'
Handle 0x0100, DMI type 1, 27 bytes
System Information
	Manufacturer: Dell Inc.
	Product Name: PowerEdge R750
	Serial Number: FICT019
	UUID: 00000000-0000-4000
Handle 0x0000, DMI type 0, 26 bytes
BIOS Information
	Vendor: Dell Inc.
	Version: 2.10.2
	Release Date: 03/11/2025

Handle 0x0200, DMI type 2, 15 bytes
Base Board Information
	Manufacturer: Dell Inc.
	Asset Tag: FICT-2026-0042
EOF

cat > "$RAW_DIR/lscpu.txt" <<'EOF'
Architecture:            x86_64
CPU(s):                  128
Thread(s) per core:      2
Core(s) per socket:      32
Socket(s):               2
Model name:              Intel(R) Xeon(R) Gold 6430
NUMA node(s):            2
EOF
printf 'processor\t: 0\nmodel name\t: Intel(R) Xeon(R) Gold 6430\nmicrocode\t: 0x2b000603\n' \
  > "$RAW_DIR/cpuinfo.txt"

{
  for i in 1 2; do
    printf 'Handle 0x001%d, DMI type 17, 92 bytes\nMemory Device\n' "$i"
    printf '\tSize: 32 GB\n\tLocator: CPU0_DIMM%d\n\tType: DDR5\n' "$i"
    printf '\tConfigured Memory Speed: 4800 MT/s\n\n'
  done
  printf 'Handle 0x0020, DMI type 17, 92 bytes\nMemory Device\n\tSize: No Module Installed\n\tLocator: CPU1_DIMMA\n\n'
} > "$RAW_DIR/dmidecode-memory.txt"
printf 'MemTotal:       66584576 kB\n' > "$RAW_DIR/meminfo.txt"

cat > "$RAW_DIR/deep/nvidia-inventory.csv" <<'EOF'
index, name, uuid, serial, vbios_version, driver_version, memory.total [MiB]
0, NVIDIA H200 PCIe, GPU-aaa, 1234, 96.00.1, 595.84, 143771 MiB
1, NVIDIA H200 PCIe, GPU-bbb, 1235, 96.00.1, 595.84, 143771 MiB
EOF

printf '18:00.0 RAID bus controller: Broadcom MegaRAID 9560-16i [1000:10e2] (rev 01)\n' \
  > "$RAW_DIR/lspci.txt"
printf 'FW Package Build = 5.29.00.00\n' > "$RAW_DIR/storcli-show.txt"

cat > "$RAW_DIR/dmidecode-psu.txt" <<'EOF'
Handle 0x0B00, DMI type 39, 22 bytes
System Power Supply
	Location: PSU1
	Status: Present, OK

Handle 0x0B01, DMI type 39, 22 bytes
System Power Supply
	Location: PSU2
	Status: Present, OK
EOF
printf 'PSU1_Vin         | 230.000    | Volts      | ok\nPSU2_Vin         | 0.000      | Volts      | ok\n' \
  > "$RAW_DIR/ipmi-sensors.txt"
IPMI_OK=1

DISK_INFO=("/dev/nvme0n1|1.6TB|SAMSUNG MZQL21T9HCJR|S6CVNE0T|0|nvme|gpt")
DISK_EXCLUDED=("/dev/sda|446.6GB|DELLBOSS VD|has a mounted partition")

check "SYSTEM 段认出厂商/型号/序列号" "1" \
      "$(cfg_system_body "$RAW_DIR" | grep -c 'Dell Inc\..*PowerEdge R750' || true)"
check "SYSTEM 段认出 BIOS 版本和日期" "1" \
      "$(cfg_system_body "$RAW_DIR" | grep -c 'FICT019.*2.10.2 (03/11/2025)' || true)"
check "SYSTEM 段带上资产标签" "1" \
      "$(cfg_system_body "$RAW_DIR" | grep -c 'FICT-2026-0042' || true)"
check "CPU 段：路数 x 型号 + 每颗核数/线程数" "1" \
      "$(cfg_cpu_body "$RAW_DIR" | grep -c '2 x Intel(R) Xeon(R) Gold 6430.*32C/64T' || true)"
check "CPU 段：微码和 NUMA 也要有（现场核对配置时要看）" "1" \
      "$(cfg_cpu_body "$RAW_DIR" | grep -c 'NUMA nodes 2.*Microcode 0x2b000603' || true)"
check "MEMORY 段：装机容量和条数" "1" \
      "$(cfg_memory_body "$RAW_DIR" | grep -c 'Installed 64 GB (2 x 32 GB DDR5' || true)"
check "MEMORY 段：插槽利用率 + 系统识别容量" "1" \
      "$(cfg_memory_body "$RAW_DIR" | grep -c 'Populated 2/3 slots.*OS sees 63' || true)"
check "STORAGE 段：可测的盘标 TESTABLE" "1" \
      "$(cfg_storage_body | grep -c '/dev/nvme0n1.*S6CVNE0T.*\[TESTABLE\]' || true)"
check "STORAGE 段：系统盘标 MOUNTED（不是消失）" "1" \
      "$(cfg_storage_body | grep -c '/dev/sda.*\[MOUNTED\]' || true)"
check "GPU 段：逐卡型号/显存/驱动版本" "2" \
      "$(cfg_gpu_body "$RAW_DIR" | grep -c 'NVIDIA H200 PCIe.*140 GB.*Driver 595.84' || true)"
check "PLATFORM 段：阵列卡型号 + 固件版本" "1" \
      "$(cfg_platform_body "$RAW_DIR" | grep -c 'MegaRAID 9560-16i.*FW 5.29.00.00' || true)"
check "PLATFORM 段：只有一路进电时如实写 1（不写 2）" "1" \
      "$(cfg_platform_body "$RAW_DIR" | grep -c 'PSU  2/2 present, 1 with AC input' || true)"

mkdir "$TMP/zero-slots"
sed 's/Location: PSU[12]/Location: Default string/' "$RAW_DIR/dmidecode-psu.txt" > "$TMP/zero-slots/dmidecode-psu.txt"
printf 'PSU0_Vin | 220 | Volts | ok\nPSU1_Vin | 220 | Volts | ok\n' > "$TMP/zero-slots/ipmi-sensors.txt"
check "配置屏按 PSU0/1 核对两路供电" "1" \
      "$(cfg_platform_body "$TMP/zero-slots" | grep -c 'PSU  2/2 present, 2 with AC input' || true)"

# ---- 缺硬件时整块不画 ----
rm -f "$RAW_DIR/deep/nvidia-inventory.csv"
check "没有显卡时 GPU 段一行都不产出" "0" "$(cfg_gpu_body "$RAW_DIR" | grep -c . || true)"
cfg_reset
cfg_add "GPU" "$(cfg_gpu_body "$RAW_DIR")"
check "cfg_add 收到空内容时整段不加（不会出现空的 GPU 标题）" "0" "${#_CFG_TITLES[@]}"

# ---- 整屏 ----
cat > "$RAW_DIR/deep/nvidia-inventory.csv" <<'EOF'
index, name, uuid, serial, vbios_version, driver_version, memory.total [MiB]
0, NVIDIA H200 PCIe, GPU-aaa, 1234, 96.00.1, 595.84, 143771 MiB
EOF
cfg_reset
cfg_add "SYSTEM"   "$(cfg_system_body   "$RAW_DIR")"
cfg_add "CPU"      "$(cfg_cpu_body      "$RAW_DIR")"
cfg_add "MEMORY"   "$(cfg_memory_body   "$RAW_DIR")"
cfg_add "STORAGE"  "$(cfg_storage_body)"           6
cfg_add "GPU"      "$(cfg_gpu_body      "$RAW_DIR")" 8
cfg_add "PLATFORM" "$(cfg_platform_body "$RAW_DIR")"

for w in 80 100 120; do
  panel="$(cfg_panel "$w" '2026-08-02 14:33:07')"
  assert_ascii "配置面板（${w}列）" "$panel"
  assert_width "配置面板（${w}列）" "$panel" "$w"
done

panel="$(cfg_panel 80 '2026-08-02 14:33:07')"
# 1.7.3 起版本号在标题条上、页名在框内那一行，分两行
check "标题条上有产品名和版本号" "1" \
      "$(printf '%s\n' "$panel" | grep -c 'KLBurn v9.9.9.*Server Factory Burn-in Test.*2026-08-02' || true)"
check "框内那行写着当前是哪一页（Open-Right 无右竖线）" "1" \
      "$(printf '%s\n' "$panel" | grep -c '^|.*CONFIGURATION REVIEW' || true)"
check "六个分区标题都在" "6" \
      "$(printf '%s\n' "$panel" | grep -cE '^\|  (SYSTEM|CPU|MEMORY|STORAGE|GPU|PLATFORM) ' || true)"

# ---- 装不下时要砍，不能滚屏 ----
DISK_INFO=()
for i in $(seq 1 20); do
  DISK_INFO+=("/dev/sd${i}|1.0TB|MODEL${i}|SN${i}|0|sas|gpt")
done
cfg_reset
cfg_add "STORAGE" "$(cfg_storage_body)" 6
check "20 块盘时先按 cap 收到 6 行" "6" "${_CFG_SHOWN[0]}"
cfg_fit 12
H="$(_cfg_height)"
check "cfg_fit 之后总高度不超过给定的行数预算" "yes" \
      "$(if (( H <= 12 )); then echo yes; else echo no; fi)"
panel="$(cfg_panel 80 'x')"
check "砍掉的行数要如实写在屏幕上（装不下 != 报告里没有）" "1" \
      "$(printf '%s\n' "$panel" | grep -c 'and [0-9]* more (all included in the report)' || true)"
assert_width "配置面板（被砍过）" "$panel" 80

# ================================================================
echo
echo "=== 源码层面的守卫 ==="

# §11-14：粘滞刷新区那条不变量。整屏重绘可以，把光标往回挪不行。
#
# 注释行要排掉 —— 上面那段说明里就写着 \033[A（讲的正是"别这么写"），
# 不排的话这条守卫会被自己的文档咬死，那种红是假的，只会逼人去把守卫关掉。
check "ui.sh 里不许再出现 \\033[A 这种把光标往回挪的写法（§11-14）" "0" \
      "$(grep -n '033\[[0-9]*A' "$LIB/ui.sh" | grep -vE '^[0-9]+:[[:space:]]*#' | grep -c . || true)"

# ASCII 回退模式下绝不产出任何 Unicode 制表符或非 ASCII 字节（BMC/串口控制台安全）
ASCII_PRIMS="$(KLB_TUI_ASCII=1; KLB_DISK_CJK=0; panel_palette 0; box_rule 40; box_row3 40 L M R; box_sep 40; box_row 40 '  Model 华为 TaiShan'; dash_progress 40 30 100; box_rule 40)"
BOXDRAW=$(( $(LC_ALL=C grep -c $'\xe2\x94' <<< "$ASCII_PRIMS" || true) \
          + $(LC_ALL=C grep -c $'\xe2\x95' <<< "$ASCII_PRIMS" || true) \
          + $(LC_ALL=C grep -c $'\xe2\x96' <<< "$ASCII_PRIMS" || true) ))
check "ASCII 回退模式下不输出 Unicode 制表符/块字符（BMC KVM 安全）" "0" "$BOXDRAW"

# 整个流程共用一对开关。中途恢复会让内核日志盖住基准或报告屏。
FT="$ROOT/rootfs/opt/klburn/factory-test.sh"
check "两版首屏前静音、仅退出时恢复，调试 shell 临时恢复" "OK" \
  "$(python3 - "$LIB" <<'PY'
from pathlib import Path
import re, sys
lib = Path(sys.argv[1])
for entry in ("factory-test.sh", "memtest.sh"):
    src = (lib.parent / entry).read_text()
    assert re.findall(r"^\s*console_quiet_(on|off)\b", src, re.M) == ["off", "on"]
    assert src.index("trap console_quiet_off EXIT") < src.index('run_console "$0"')
    assert src.index("cleanup() {") < src.index("\n  console_quiet_off") < src.index(
        "trap cleanup EXIT") < src.index("console_quiet_on") < src.index("\nbanner ")
console = (lib / "core.sh").read_text().split("run_console() {", 1)[1]
assert console.index("ttyS") < console.index("console_quiet_on") < console.index(
    r"printf '\033[2J\033[3J\033[H'") < console.index('"${KLB_FBTERM_CMD[@]}"')
shell = (lib / "ui.sh").read_text().split("maintenance_shell() {", 1)[1].split("\n}", 1)[0]
assert shell.index("console_quiet_off") < shell.index("/bin/bash -i") < shell.index("console_quiet_on")
print("OK")
PY
)"
check "fbterm 子进程重复静音也不会覆盖原级别，退出只恢复一次" "-n 6" \
  "$(KLB_FB_PRINTK=6; source "$LIB/core.sh"
     dmesg() { echo "$*" >> "$TMP/printk"; }
     console_quiet_on; console_quiet_off; console_quiet_off
     cat "$TMP/printk")"
for spec in "bad 15 9 18" "1024,768 15 9 18" "1025,768 18 11 22" "1600x900 18 11 22" \
            "1601,900 22 13 26" "2048,1080 22 13 26" "3840,2160 28 17 34"; do
  read -r size px fw fh <<< "$spec"
  check "fbterm 分辨率 $size 字号和字格" "--font-size=$px --font-width=$fw --font-height=$fh" \
    "$(KLB_FB_SIZE="$size"; fbterm_configure; printf '%s' "${KLB_FBTERM_CMD[*]:2:3}")"
done
# 用假 printk 文件、假 dmesg 和子进程模拟 fbterm，跳过机器本身的 VT 检查。
printf '6 4 1 7\n' > "$TMP/level"
fixture_stdin=/proc/self/fd/0
[[ "$OSTYPE" != darwin* ]] || fixture_stdin=/dev/null
sed -e "s|/proc/sys/kernel/printk|$TMP/level|g" -e "s|/proc/self/fd/0|$fixture_stdin|g" \
    -e '/^  \[\[ -r \/sys\/class\/tty\/console\/active /,/^  \[\[ "\$terminal" =~ /c\
  terminal=/dev/tty1' \
    "$LIB/core.sh" > "$TMP/console.sh"
check "原生控制台 exec 重跑后仍恢复最初级别并清除保存值" $'-n 1\n-n 6' \
  "$(source "$TMP/console.sh"
     dmesg() { echo "$*" >> "$TMP/rerun"; }
     export -f dmesg
     export TMP
     console_quiet_on
     exec bash -c 'source "$TMP/console.sh"; console_quiet_on; console_quiet_off
       [[ ! -v KLB_FB_PRINTK ]] && cat "$TMP/rerun"')"
for entry in factory-test.sh memtest.sh; do
  (
    source "$TMP/console.sh"
    dmesg() { echo "$*" >> "$TMP/$entry.printk"; }
    fbterm_configure() { KLB_FBTERM_CMD=(bash -c '[[ "$KLB_FB_PRINTK" == 6 ]] || exit 3
      : > "$KLB_FB_MARKER"; exit 42'); }
    sed -n '/^trap console_quiet_off EXIT$/p' "$LIB/../$entry" > "$TMP/parent-trap.sh"
    source "$TMP/parent-trap.sh"
    run_console "$entry"
  ) > "$TMP/vt"
  check "$entry 的 fbterm 子进程异常退出保留退出码" "42" "$?"
  check "$entry 的父进程兜底恢复 printk" $'-n 1\n-n 6' "$(<"$TMP/$entry.printk")"
done
check "systemd 启动状态不覆盖现场界面" $'[Manager]\nShowStatus=no' \
      "$(<"$ROOT/rootfs/etc/systemd/system.conf.d/10-quiet.conf")"
# ⚠️ 别锚在行首：1.9.7 起这一句被包进了 `if (( SCOPE_ABORT == 0 )); then`
#    （范围里的部件不在这台机器上时连这一屏也跳过），缩进了两格。
#    `^config_review` 会说"现场那一屏凭空消失了"—— 一个不存在的问题。
check "config_review 必须真的被调用（少调 = 现场那一屏凭空消失）" "1" \
      "$(grep -cE '^[[:space:]]*config_review ' "$FT" || true)"

# 配置核对面板绝不能卡住流程：必须有超时分支。
check "config_review 的倒计时到点必须自己往下走（不能等按键）" "yes" \
      "$(if declare -f config_review | grep -q 'remaining <= 0'; then echo yes; else echo no; fi)"

# 压测子进程一个字都不许上屏 —— 否则整屏重绘就是在和它们抢屏幕。
check "stress-ng 的输出全部落日志文件，不上屏" "yes" \
      "$(if declare -f stress_cpu | grep -q -- '--log-file'; then echo yes; else echo no; fi)"
check "stressapptest 的输出也全部落日志文件" "yes" \
      "$(if declare -f stress_mem | grep -q '> "\$log" 2>&1'; then echo yes; else echo no; fi)"
check "硬盘压测改用整屏重绘的仪表盘（不再是单行进度条）" "2" \
      "$(declare -f stress_disk | grep -c 'run_disk_with_dashboard' || true)"

# ================================================================
echo
echo "=== 上色不许动到版面 ==="
# 颜色只加在**边框层**，内容串一个字节都不许变。理由不是风格：
# 列宽全靠 printf '%-*.*s' 补齐，而它数的是字符个数 —— 颜色码混进内容串会被
# 算成可见字符，补出来的行短一截，整屏重绘立刻错位、越刷越花。
#
# 下面这条是整组的核心：**把颜色码去掉之后，必须和不上色时一字不差。**
# 有它在，"上色"就不可能悄悄改掉版面。
# 不能只剥 SGR（m 结尾）—— 行末还有 ESC[K（抹到行尾），
# 只剥颜色的话下面那条"去掉转义码 == 不上色"会漏掉它，等于没验。
strip_ansi() { LC_ALL=C sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g'; }

# 测试里 stdout 不是 tty，core.sh 会把 C_* 置空 —— 那样上不上色都一样，
# 这组断言就成了摆设。所以这里显式塞一组颜色进去再打开调色板。
C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'
C_CYN=$'\033[1;36m'; C_GRY=$'\033[0;37m'; C_BLD=$'\033[1m'; C_RST=$'\033[0m'
panel_palette 1

CPU_HOT="0|Intel Xeon Gold 6430|3100|67|100
1|Intel Xeon Gold 6430|3090|97|99
2|Intel Xeon Gold 6430|2100|102|60"

for label in "CPU 分区" "GPU 分区" "配置面板"; do :; done
colored_cpu="$(dash_cpu_rows 80 "$CPU_HOT")"
colored_gpu="$(dash_gpu_rows 80 "$(gpu_fixture 2)")"
colored_prog="$(dash_progress 80 252 600)"
panel_palette 0
plain_cpu="$(dash_cpu_rows 80 "$CPU_HOT")"
plain_gpu="$(dash_gpu_rows 80 "$(gpu_fixture 2)")"
plain_prog="$(dash_progress 80 252 600)"

check "上色后去掉颜色码 == 不上色（CPU 分区）"  "$plain_cpu"  "$(printf '%s' "$colored_cpu"  | strip_ansi)"
check "上色后去掉颜色码 == 不上色（GPU 分区）"  "$plain_gpu"  "$(printf '%s' "$colored_gpu"  | strip_ansi)"
check "上色后去掉颜色码 == 不上色（进度条）"    "$plain_prog" "$(printf '%s' "$colored_prog" | strip_ansi)"

# 而且**确实上了色**，否则上面三条用"什么都没做"也能过
check "确实加进了颜色码（否则上面几条用空实现也能过）" "yes" \
      "$(if [[ "$colored_cpu" == *$'\033['* ]]; then echo yes; else echo no; fi)"

# 温度按判定那两条线上色：67 度绿、97 度黄（>=WARN 95）、102 度红（>=FAIL 100）。
# 用的就是 klburn.conf 能覆盖的那两个阈值，现场改了阈值颜色跟着变。
panel_palette 1
CPU_TEMP_WARN=95; CPU_TEMP_FAIL=100
colored_cpu="$(dash_cpu_rows 80 "$CPU_HOT")"
check "67 度那行是绿的"   "1" "$(printf '%s\n' "$colored_cpu" | grep -c "$(printf '\033\[1;32m')   #0" || true)"
check "97 度那行是黄的"   "1" "$(printf '%s\n' "$colored_cpu" | grep -c "$(printf '\033\[1;33m')   #1" || true)"
check "102 度那行是红的"  "1" "$(printf '%s\n' "$colored_cpu" | grep -c "$(printf '\033\[1;31m')" || true)"
# 读不到温度不上色 —— 读不到既不是"正常"也不是"异常"，不该给任何暗示
check "读不到温度的行不上颜色" "0" \
      "$(dash_cpu_rows 80 '0|Some CPU|||' | grep -c "$(printf '\033\[1;3[123]m')" || true)"

# 写进 raw/ 的那份必须是纯文本：存档、grep、e2e 的日志锚点都不该带转义码
check "config_review 落盘那份要先把颜色关掉再生成" "yes" \
      "$(if declare -f config_review | grep -q 'panel_palette 0'; then echo yes; else echo no; fi)"

panel_palette 0

# ---- 标题条：每块整屏页面开头都得有 ----
# 现场那块屏经常被拍照发群里，看到的不该是"一屏滚动的日志"，
# 而是一个有名字的软件。所以是**大字**，而且每一页都在。
panel_palette 0

# ---- 高屏：大字标题 ----
ROWS=50
BRAND_COMPACT=0
BIG="$(brand_bar 80 'CONFIGURATION REVIEW')"
assert_ascii "大字标题" "$BIG"
check "大字标题是 5 行艺术字 + 1 行说明" "6" "$(nlines "$BIG")"
check "艺术字拼出来的是 KLBurn（现场认的就是这个）" "1" \
      "$(printf '%s\n' "$BIG" | grep -cF '|_|\_\_____|_|' || true)"
check "说明行有版本号" "1" \
      "$(printf '%s\n' "$BIG" | grep -c 'Server Factory Burn-in Test   v9.9.9' || true)"
check "说明行右侧写着当前是哪一页" "1" \
      "$(printf '%s\n' "$BIG" | grep -c 'CONFIGURATION REVIEW *$' || true)"
check "艺术字任何一行都不许超过面板宽度（超了就折行，折行就滚屏）" "0" \
      "$(printf '%s\n' "$BIG" | awk 'length($0) > 80' | grep -c . || true)"
assert_width "大字标题的说明行" "$(printf '%s\n' "$BIG" | tail -1)" 80
check "brand_rows 报的行数和实际画出来的一致" "$(nlines "$BIG")" "$(brand_rows)"

# ---- 矮屏（80x25 的 BMC 控制台）：退化成一行 ----
# 大字要占六行，25 行的屏上配置核对那一屏就没地方了。
ROWS=25
SMALL="$(brand_bar 80 'CONFIGURATION REVIEW')"
check "矮屏上退化成一行" "1" "$(nlines "$SMALL")"
check "矮屏上 brand_rows 也报 1" "1" "$(brand_rows)"
assert_width "矮屏标题行" "$SMALL" 80
check "退化那行照样有产品名和版本号" "1" \
      "$(printf '%s\n' "$SMALL" | grep -c 'KLBurn v9.9.9' || true)"

# ---- 装不下的时候先牺牲大字，不牺牲数据 ----
# 整屏重绘一旦超出屏幕就滚屏，滚完 ESC[H 回的原点和面板第一行对不上，越刷越歪。
ROWS=40
brand_fit 30; check "放得下就放大字" "6" "$(brand_rows)"
brand_fit 36; check "放不下就退成一行（宁可丢装饰，不丢数据）" "1" "$(brand_rows)"
brand_fit 39; check "刚好差一行也退" "1" "$(brand_rows)"
ROWS=50; BRAND_COMPACT=0

# ---- 颜色：H2+ 冷青（Cold-Cyan），不是反显 ----
panel_palette 1
check "大字标题是冷青色的（H2+ Cold-Cyan）" "yes" \
      "$(if [[ "$(brand_bar 80 x)" == *$'\033[1;36m'* ]]; then echo yes; else echo no; fi)"
# 反显（背景色）在真控制台上是一整条扎眼的色块，和 ASCII 框线是两种视觉语言。
check "普通终端的标题条不使用反显/背景色" "0" \
      "$(brand_bar 80 x | grep -c '4[0-7]m' || true)"
check "去掉转义码之后和不上色时一字不差" "$BIG" \
      "$(brand_bar 80 'CONFIGURATION REVIEW' | strip_ansi)"
panel_palette 0

# 高屏也必须清除上一帧；菜单不能在倒计时前突然插入多行艺术字。
boot="$(banner)"
check "开机清屏后直接显示单行标题" yes \
  "$([[ "$boot" == $'\033[H\033[J'*KLBurn* && "$boot" != *$'\n'* ]] && echo yes || echo no)"
for menu in select_scope select_duration; do
  rendered="$("$menu" <<< 1 2>/dev/null)"
  check "$menu 高屏清屏且无艺术字" yes \
    "$([[ "$rendered" == $'\033[H\033[J'* && "$rendered" != *"${_BRAND_ART[2]}"* ]] && echo yes || echo no)"
done

# 每一块整屏页面都要有它 —— 少一块，那一页就"掉牌子"了
for f in cfg_panel dash_burn dash_disk select_duration select_scope; do
  check "$f 第一行是标题条" "1" "$(declare -f "$f" | grep -c 'brand_bar' || true)"
done
# 破坏性写确认有**两屏**，两屏都要顶栏：第 2 关是整屏重画的（两屏连排会超过
# 44 行，滚动会把顶栏顶出屏幕、提示行贴到最底一行，2026-12 fbterm 像素闸抓过）。
check "破坏性写确认两屏都要有" "2" \
      "$(grep -c 'brand_bar' "$LIB/storage.sh" || true)"
# ⚠️ 不能锚在行首（`^brand_bar`）：1.9.5 起收尾那一屏按范围分了两支
# （TEST COMPLETE / INVENTORY COMPLETE），调用点缩进了两格，
# 行首锚点会说"最终结论那屏没有标题条" —— 一个不存在的问题。
check "最终结论那屏也要有" "yes" \
      "$(grep -qE '^[[:space:]]*brand_bar "\$\(panel_width\)" "(TEST|INVENTORY) COMPLETE"' "$FT" \
         && echo yes || echo no)"

# Render the real entry-point footer against a mixed run; replace only OS actions.
fixture="$TMP/done"
mkdir -p "$fixture"
printf 'html' > "$fixture/report.html"
jq -nc 'range(12) | {id:"collect_fwts",name:"接口检测",status:"WARN"},
  {id:"collect_deep",name:"设备检测",status:"PASS"}' > "$fixture/results.jsonl"
printf '%s\n' '{"share_url":"https://example.invalid/s/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}' > "$fixture/run_manifest.json"
for entry in factory-test memtest; do
  for language in en zh; do
    end_screen="$(
      export LC_ALL=C.UTF-8
      COLS=80; ROWS=24; KLBURN_LANG="$language"; KLB_DISK_CJK=1
      UI_ASCII=0; KLB_TUI_ASCII=0; DATA_OK=0
      KLB_SCOPE=info; RUN_DIR="$fixture"; REPORT_HTML="$RUN_DIR/report.html"
      scope_has_stress() { return 1; }
      unmount_data_partition() { :; }
      systemctl() { :; }
      # shellcheck source=/dev/null
      source <(sed -n '/^completion_frame=/,$p' "$LIB/../$entry.sh") <<< r
    )"
    pass_text="PASS 12"; warn_text="WARN 12"
    if [[ "$language" == zh ]]; then pass_text="通过 12"; warn_text="告警 12"; fi
    check "$entry $language 收尾保留结论、报告与按键，隐藏内部 ID" yes \
      "$([[ "$end_screen" == $'\033[H\033[J'* && "$end_screen" == *"$pass_text"* && "$end_screen" == *"$warn_text"* && "$end_screen" == *'example.invalid/s/'* && "$end_screen" == *'[t]'* && "$end_screen" != *collect_* ]] && echo yes || echo no)"
    check "$entry $language 80x24 收尾屏末两行固定为按键和选择提示" yes "$(python3 -c '
import re, sys, unicodedata
lines = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", sys.stdin.read()).splitlines()
print("yes" if len(lines) == 24 and "[t]" in lines[-2] and lines[-1].endswith("> ") and all(sum(1 + (unicodedata.east_asian_width(c) in ("W","F")) for c in line) <= 80 for line in lines) else "no")
' <<< "$end_screen")"
  done
done

# ---- 抬头三段不许重复（截图看出来的）----
# 第一版把 label 同时当中间段和右边段用，屏幕上就成了
#   KLBurn v1.7.2      BURN-IN  BURN-IN        BURN-IN
# 三处重复。列宽和字符集都是对的，单元测试全绿 —— 这种"字对了、意思重了"
# 的问题只有看截图才发现。现在右边放的是**档位**。
check "仪表盘抬头的右段放的是档位，不是阶段名" "yes" \
      "$(if declare -f progress_bar_concurrent | grep -q 'DURATION_PROFILE'; then echo yes; else echo no; fi)"
check "硬盘那屏同理" "yes" \
      "$(if declare -f run_disk_with_dashboard | grep -q 'DURATION_PROFILE'; then echo yes; else echo no; fi)"
HDR3="$(box_row3 80 'KLBurn v9.9.9' 'BURN-IN  CPU + MEMORY' 'QUICK')"
check "抬头里同一个词不许出现两次" "1" \
      "$(printf '%s\n' "$HDR3" | grep -o 'BURN-IN' | grep -c . || true)"

# ================================================================
echo
echo "=== 测试范围菜单 + 仅导出报告那一档的结论屏（1.9.5）==="
#
# 这一屏是新加的第一块页面，两条硬约束和别的屏一样：
#   1. **一个中文都不许有**（Linux 文本控制台会变成一屏 ◆）
#   2. **绝不能卡住流程** —— 60 秒倒计时，超时自动选 [1] 全量
#
# 菜单本身是交互的（read -n 1），没法在这里真按键，所以分两头钉：
# 内容（六个选项都在、都是 ASCII）在这里验，默认键和倒计时在
# tests/test-hw-checks.sh 里按源码形状验。

# 把菜单那几行 printf 的内容捞出来验字符集 —— 整个函数体里包含注释（中文），
# 所以只能看它**打到屏幕上的那部分**。
SCOPE_MENU="$(declare -f select_scope | grep -oE "'[^']*'" | tr -d "'")"
check "范围菜单打到屏幕上的内容全是可打印 ASCII" "" \
      "$(printf '%s' "$SCOPE_MENU" | LC_ALL=C grep -nvE '^[ -~]*$' | head -3 | tr '\n' ';')"
for opt in 'SHELL' 'FULL BURN-IN' 'CPU ONLY' 'MEMORY ONLY' 'GPU ONLY' 'DISK ONLY' 'INVENTORY ONLY'; do
  check "范围菜单里有「$opt」" "yes" \
        "$(declare -f select_scope | grep -qF "$opt" && echo yes || echo no)"
done
check "六个选项键 [1]~[6] 都在" "6" \
      "$(declare -f select_scope | grep -oE '\[[1-6]\]' | sort -u | grep -c . || true)"
check "启动菜单有独立的 [0] Shell 入口" "1" \
      "$(declare -f select_scope | grep -cF '[0]' || true)"
check "范围向下并回车选择 CPU" cpu \
  "$(select_scope <<< $'\033[B\n' >/dev/null 2>&1; echo "$KLB_SCOPE")"
check "范围向上可选维护终端" 0 "$(menu_pick 1 2 6 test 0 <<< $'\033[A\n' 2>/dev/null)"
check "时长连续向上循环至八小时" 28800 \
  "$(select_duration <<< $'\033[A\033[A\r' >/dev/null 2>&1; echo "$DURATION_SECONDS")"
check "F5 不泄漏数字 5，继续读直选键" 3 "$(menu_pick 1 2 6 test 0 <<< $'\033[15~3' 2>/dev/null)"
check "F9 不泄漏数字 0，回车保留高亮" 2 "$(menu_pick 1 2 6 test 0 <<< $'\033[B\033[20~\n' 2>/dev/null)"
check "CSI 参数和中间字节、SS3 功能键整体忽略，SS3 方向键仍可选" 3 \
  "$(menu_pick 2 2 6 test <<< $'\033[?1;5 $z\033O1;2P\033OB\n' 2>/dev/null)"
check "串口分段送达的 F5 不泄漏数字" 4 \
  "$(menu_pick 1 3 6 test 0 < <(printf '\033[1'; sleep 0.35; printf '5~4') 2>/dev/null)"
check "方向键后数字仍然立即生效" 4 "$(menu_pick 2 2 6 test <<< $'\033[B4' 2>/dev/null)"
check "移动后超时仍回到默认项" 1 "$(printf '\033[B' | menu_pick 1 1 6 test 0 2>/dev/null)"
# 真正喂按键，防止只加了文字却仍把 0 当无效键，或污染时长菜单。
check "范围选择允许零键" "0" "$(printf 0 | menu_pick 1 2 6 test 0 2>/dev/null)"
check "时长选择忽略零键并继续读正常键" "3" "$(printf 03 | menu_pick 2 2 6 test 2>/dev/null)"
check "范围菜单回车仍选全量" "1" "$(printf '\n' | menu_pick 1 2 6 test 0 2>/dev/null)"
check "范围菜单超时仍选全量" "1" "$(menu_pick 1 0 6 test 0 </dev/null 2>/dev/null)"
check "范围菜单忽略越界按键" "6" "$(printf 97x6 | menu_pick 1 2 6 test 0 2>/dev/null)"
# 只替换启动外部 Bash 的边界，实际菜单与按键循环都运行；非零 Shell 退出也可返回。
SHELL_FLOW="$(
  maintenance_shell() { printf 'SHELL_VISIT\n'; return 7; }
  SCOPE_MENU_TIMEOUT=2
  select_scope <<< '006' 2>/dev/null
  printf 'FINAL_SCOPE=%s\n' "$KLB_SCOPE"
)"
check "连续两次进入 Shell 后都能返回菜单" "2" \
      "$(printf '%s\n' "$SHELL_FLOW" | grep -c '^SHELL_VISIT$' || true)"
check "Shell 返回后能选择仅导出报告" "FINAL_SCOPE=info" \
      "$(printf '%s\n' "$SHELL_FLOW" | tail -1)"
# 现场最怕"插上去没反应"。这一屏必须自己往下走。
check "范围菜单必须走 menu_pick（那里面才有倒计时和超时兜底）" "1" \
      "$(declare -f select_scope | grep -c 'menu_pick' || true)"
check "menu_pick 超时时返回默认键，不会一直等" "1" \
      "$(declare -f menu_pick | grep -c 'remaining <= 0' || true)"
# 倒计时提示打在 stderr 上（选中的键走 stdout 交给调用方），
# 两条流混了的话屏幕上要么没有倒计时、要么 KLB_SCOPE 里混进一屏提示语。
check "倒计时提示写 stderr（否则会混进函数的返回值）" "yes" \
      "$(declare -f menu_pick | grep -q '>&2' && echo yes || echo no)"

# 六个范围的标签在屏幕上都是 ASCII（它们会进标题条和收尾那一屏）
for s in full cpu mem gpu disk info; do
  lbl="$(scope_label "$s")"
  check "scope_label $s 在屏幕上是纯 ASCII" "$lbl" \
        "$(printf '%s' "$lbl" | LC_ALL=C tr -cd '\40-\176')"
done

# 配置核对那一屏也要标出本轮范围，否则操作员看不出这一轮要干什么。
#
# ⚠️ 前面几组断言把 ROWS 调高过（验大字那一路），这里要的是**版面宽度**，
#    所以显式退成一行标题条 —— 大字那六行本来就不补齐到面板宽度。
KLB_SCOPE=cpu
_SAVED_COMPACT="$BRAND_COMPACT"
BRAND_COMPACT=1
cfg_reset
cfg_add "CPU" "  2 x Intel Xeon Gold 6530   32C/64T"
SCOPE_PANEL="$(cfg_panel 80 '2026-08-10 10:00:00')"
check "配置核对面板抬头写明本轮范围" "1" \
      "$(printf '%s\n' "$SCOPE_PANEL" | grep -c 'SCOPE: CPU ONLY' || true)"
assert_width "带范围的配置核对面板" "$SCOPE_PANEL" 80
assert_ascii "带范围的配置核对面板" "$SCOPE_PANEL"
BRAND_COMPACT="$_SAVED_COMPACT"
KLB_SCOPE=full

# ---- 仅导出报告那一档不许打绿色 PASS 大字 ----
#
# ⚠️⚠️ **这是整个范围功能的安全项。**那一轮一个压测都没跑、一个部件都没验过，
#    打一个和全量测试一模一样的绿 PASS，现场（和半年后翻照片的人）读到的
#    就是"这台机器合格"。tests/mutate.sh 里有一条变异专门守着它。
# 大字前面紧挨着一段颜色转义（printf '%s' "$C_GRN$C_BLD" 之后才 cat 出艺术字），
# 所以比对之前一律先 strip_ansi —— 直接 grep '^  #' 会因为那段转义而永远不中。
#
# ⚠️⚠️ **别写成 `verdict_banner ... | grep -q ...`。**
#    `grep -q` 命中第一条就退出并关掉管道，上游的 printf/cat 吃到 SIGPIPE
#    退 141，而本脚本开着 `set -o pipefail` —— 整条管道于是返回失败，
#    `&& echo yes` 不执行。**输出短的时候上游可能先写完，所以它时好时坏**：
#    实测同一份代码连跑三遍，结果是 0 1 1。
#    一条时好时坏的断言比没有断言更糟（下一个人会以为是自己改坏了）。
#    所以一律**先把输出接进变量**，再拿 case/grep -c 去比。
INFO_BANNER="$(verdict_banner PASS info | strip_ansi)"
PASS_FULL_RAW="$(verdict_banner PASS full)"
PASS_FULL="$(printf '%s\n' "$PASS_FULL_RAW" | strip_ansi)"
FAIL_INFO="$(verdict_banner FAIL info | strip_ansi)"
has_str() { case "$1" in *"$2"*) echo yes ;; *) echo no ;; esac; }
PASS_ART='^  ########    ###     ######'      # PASS 大字的第一行
FAIL_ART='^  ########    ###    #### ##'      # FAIL 大字的第一行
INFO_ART='^  ######## ##    ## ########'      # INFO 大字的第一行
check "info 档不许出现 PASS 大字" "0" \
      "$(printf '%s\n' "$INFO_BANNER" | grep -c "$PASS_ART" || true)"
check "info 档换成中性的 INFO 大字" "1" \
      "$(printf '%s\n' "$INFO_BANNER" | grep -c "$INFO_ART" || true)"
# ⚠️ 认颜色只匹配 SGR 参数本身（`1;32m`），别去拼 ESC 字符 ——
#    `$'\033\[1;32m'` 那种写法在 grep 里的转义层数很容易差一层，
#    而差了之后这条断言**永远为真**（0 匹配），和没有断言一模一样。
#    下面那条"全量档仍然是绿的"就是配套的反向自检：两条一起才说明它真的在认色。
check "info 档那块大字不许是绿色（绿在这块屏上就是「合格」）" "0" \
      "$(verdict_banner PASS info | grep -c '1;32m' || true)"
check "info 档要当场说清楚这不是一次通过" "yes" \
      "$(has_str "$INFO_BANNER" 'This is NOT a pass')"
check "info 档的结论屏（去掉颜色后）全是可打印 ASCII" "" \
      "$(printf '%s\n' "$INFO_BANNER" | LC_ALL=C grep -nvE '^[ -~]*$' | head -3 | tr '\n' ';')"
# FAIL 照打不误：info 档里 FAIL 的来源是采集/配置核对真的判出了问题
check "info 档里的 FAIL 照常打大字（那是实打实的问题）" "1" \
      "$(printf '%s\n' "$FAIL_INFO" | grep -c "$FAIL_ART" || true)"
# 其余范围一切照旧
check "全量档的 PASS 大字不受影响" "1" \
      "$(printf '%s\n' "$PASS_FULL" | grep -c "$PASS_ART" || true)"
check "全量档的 PASS 大字仍然是绿的（顺便证明上面那条认色断言不是空转）" "yes" \
      "$(has_str "$PASS_FULL_RAW" '1;32m')"

# ---- 重绘不许留空白帧 ----
# 先清屏再逐行画的话，清空和画完之间有个空窗（十几行、每行还要 fork 一次 tr），
# 人眼看到的就是每 2 秒闪一下。e2e 截图逮到过一张只画了两行的。
# 现在是回绝对原点原地覆盖 + 末尾 ESC[J。
check "重绘只回原点，不清屏（ESC[2J 会造成可见的空白帧）" "0" \
      "$(declare -f screen_home | grep -c '2J' || true)"
check "每帧末尾要抹掉上一帧残留的部分（ESC[J）" "1" \
      "$(declare -f screen_end | grep -c '\[J' || true)"
# 面板只有 80~120 列，而上一屏（开机日志）可能是 160 列的 —— 原地覆盖只盖得住
# 前 120 列，右边那截尾巴会一直挂在屏幕上（e2e 截图里看得清清楚楚）。
# 所以每行末尾还要 ESC[K 抹到行尾。
check "每行末尾要抹到行尾（ESC[K），否则右边挂着上一屏的残留" "yes" \
      "$(if [[ "$(PANEL_COLOR=1; panel_palette 1; printf '%s' "${PC[eol]}")" == *'[K'* ]]; then echo yes; else echo no; fi)"
for f in dash_burn dash_disk config_review; do
  check "$f 画完要调 screen_end" "1" "$(declare -f "$f" | grep -c 'screen_end' || true)"
done

# ---- 屏幕上一个中文都不许有：报告生成器也算屏幕输出 ----
# 那两个 python 生成器的 stdout 是 tee 到控制台的，它们原来打的是
#   内部工程报告已生成: ...
# 在 Linux 文本控制台上就是一行 ◆◆◆◆（e2e 截图里逮到的）。
# 屏幕全英文这条规矩管的是"所有会打到屏幕上的东西"，不只是 shell 那部分。
RPT="$ROOT/rootfs/opt/klburn/report"
check "generate_report.py 不许往屏幕上打中文" "0" \
      "$(grep -o 'print(\"[^\"]*\"' "$RPT/generate_report.py" | LC_ALL=C grep -c '[^ -~]' || true)"
check "generate_internal.py 不许往屏幕上打中文" "0" \
      "$(grep -o 'print(\"[^\"]*\"' "$RPT/generate_internal.py" | LC_ALL=C grep -c '[^ -~]' || true)"

# ================================================================
echo
echo "=== 掉卡那一帧：整屏画出来是什么样 ==="
#
# 上面那组测的是数据源（gpu_status_rows / gpu_lost_rounds），这一组测的是
# **真的整屏画一帧**出来对不对。分开测是有原因的：QEMU 里没有 NVIDIA 卡，
# e2e 截图永远拍不到这一帧，所以只能在这里验。
#
# 而且这一帧改动了 body 的行数计算（多了"分隔线 + 一行红字"），
# §11-11「每帧先数行数再画」——数错了就是整屏滚动、越刷越歪。
GD="$TMP/dashgpu"; mkdir -p "$GD"
RUN_DIR="$GD"
# 本组只比较 GPU 正常/掉线的版面；真实 CPU 的首轮 busy 采样没有基线，
# 次轮才会出现逐路数据，不能让宿主机拓扑改变两帧的 CPU 行数。
# 用固定输入隔离数据采集，CPU 采样本身由其它套件验证。
cpu_model_display() { printf 'Fixture CPU'; }
cpu_freq_per_pkg() { printf '0 3200\n'; }
cpu_pkg_busy_pct() { printf '0 100\n'; }
cpu_temp_per_pkg() { printf '55\n'; }
mem_used_total_mb() { printf '512 2048\n'; }
mem_ecc_counts() { printf '0 0\n'; }
ROWS=50
mk_dash_csv() {   # mk_dash_csv <好的轮数> <掉线的轮数>
  local good="$1" lost="$2" i
  echo "time,index,name,temp_c,power_w,clock_sm_mhz,util_pct,mem_used_mb" > "$GD/gpu_metrics.csv"
  for (( i = 0; i < good; i++ )); do
    printf '10:%02d:00,0,NVIDIA GeForce RTX 5090,71,485,2542,100,28935\n' "$i" >> "$GD/gpu_metrics.csv"
  done
  for (( i = 0; i < lost; i++ )); do
    printf '11:%02d:00,No devices were found\n' "$i" >> "$GD/gpu_metrics.csv"
  done
}

mk_dash_csv 5 0
FRAME_OK="$(dash_burn 80 QUICK 'BURN-IN  CPU + MEMORY + GPU' 60 600 | strip_ansi)"
check "卡正常时这一帧里有那张卡的读数" "1" \
      "$(printf '%s\n' "$FRAME_OK" | grep -c '485 W' || true)"
check "卡正常时不许出现掉线红字" "0" \
      "$(printf '%s\n' "$FRAME_OK" | grep -c 'NO RESPONSE' || true)"

mk_dash_csv 5 4
FRAME_LOST="$(dash_burn 80 QUICK 'BURN-IN  CPU + MEMORY + GPU' 60 600 | strip_ansi)"
check "卡掉线后这一帧必须明说卡没了" "1" \
      "$(printf '%s\n' "$FRAME_LOST" | grep -c 'NO RESPONSE' || true)"
check "而且绝不能再出现掉线前那条 485W 的旧读数" "0" \
      "$(printf '%s\n' "$FRAME_LOST" | grep -c '485 W' || true)"
check "掉线那行要告诉现场去看报告" "1" \
      "$(printf '%s\n' "$FRAME_LOST" | grep -c 'see report' || true)"
assert_ascii "掉卡帧" "$FRAME_LOST"

# 框线那部分必须还是齐的（大字标题本来就窄，不参与列宽断言）
box_only() { printf '%s\n' "$1" | grep -E '^[|-]' ; }
assert_width "掉卡帧的框线部分" "$(box_only "$FRAME_LOST")" 80
assert_width "正常帧的框线部分" "$(box_only "$FRAME_OK")" 80

# 行数：一张卡时，正常帧是「分隔 + 表头 + 1 行数据」= 3 行，
# 掉卡帧是「分隔 + 1 行红字」= 2 行，所以正好少 1 行。
# 这两个数必须和 dash_burn 里 body 的算法对得上（§11-11 每帧先数行数再画）——
# 对不上就是整屏滚动、越刷越歪。
check "掉卡帧比正常帧正好少 1 行（数据行换成红字行）" \
      "$(( $(nlines "$FRAME_OK") - 1 ))" "$(nlines "$FRAME_LOST")"
check "两帧都装得下（超出 ROWS 就会滚屏）" "yes" \
      "$( (( $(nlines "$FRAME_OK") <= ROWS && $(nlines "$FRAME_LOST") <= ROWS )) \
          && echo yes || echo no )"

# 抖动一两轮时**不许**报掉卡，也不许把面板弄没 —— 那两轮仍然显示上一次读数
mk_dash_csv 5 1
FRAME_BLIP="$(dash_burn 80 QUICK 'BURN-IN  CPU + MEMORY + GPU' 60 600 | strip_ansi)"
check "只丢 1 轮时不报掉卡（避免一闪一个红字）" "0" \
      "$(printf '%s\n' "$FRAME_BLIP" | grep -c 'NO RESPONSE' || true)"
assert_width "抖动帧的框线部分" "$(box_only "$FRAME_BLIP")" 80

# 压根没有显卡的机器：既不该有 GPU 那块，也绝不该报掉卡
rm -f "$GD/gpu_metrics.csv"
FRAME_NOGPU="$(dash_burn 80 QUICK 'BURN-IN  CPU + MEMORY' 60 600 | strip_ansi)"
check "无显卡的机器不许冒出掉卡红字" "0" \
      "$(printf '%s\n' "$FRAME_NOGPU" | grep -c 'NO RESPONSE' || true)"
assert_width "无显卡帧的框线部分" "$(box_only "$FRAME_NOGPU")" 80
RUN_DIR="$TMP"

# 实际渲染已有 12 条 WARN 的夹具；后写的 FAIL 也必须优先显示。
jq -nc '{id:"stress_gpu",name:"GPU",status:"FAIL"}' >> "$fixture/results.jsonl"
issues="$(RUN_DIR="$fixture" REPORT_HTML="$fixture/report.html" completion_details full)"
check "收尾真实 FAIL 红字、WARN 黄字，优先列出故障" yes \
  "$([[ "$issues" == *"$C_RED  [FAIL] GPU"*"$C_YEL  [WARN]"* && "$issues" != *'[PASS]'* ]] && echo yes || echo no)"

# 自检：断言到底有没有在计数。
# core.sh 里也有一个 ok()，被测的 lib 一旦在断言助手**之后**被 source，
# 它就会把测试自己的 ok() 顶掉 —— 屏幕上一行行打勾、PASS 一个都不加，
# 最后汇总"通过 0 项，失败 0 项"，而 run-all 只看得到那一行。
# 本套件第一次跑就是这么绿的（§11-13）。
echo "=== 中文阶段、双语日志与硬盘双确认 ==="
(
  source "$LIB/core.sh"
  source "$LIB/ui.sh"
  source "$LIB/storage.sh"
  MAIN_LOG="$TMP/localize.log"; RUN_DIR="$TMP/localize"; RAW_DIR="$RUN_DIR/raw"
  mkdir -p "$RAW_DIR"
  export LC_ALL=C.UTF-8
  KLBURN_LANG=zh; KLB_DISK_CJK=1; FBTERM_DISPLAY=1; KLB_SCOPE=full
  COLS=144; ROWS=36; panel_palette 0
  ui_stage_begin 1 "硬件采集" > /dev/null
  section "PHASE 1/5  HARDWARE INVENTORY" >/dev/null
  info "Collecting system / board / CPU / memory ..." > "$TMP/stage-start"
  for n in {1..12}; do ui_stage_log ' 信息' "采集样本 $n" 12:00:00 >/dev/null; done
  result_add check_demo "中文检查" SKIP "报告详情" > "$TMP/stage"
  DISK_CAND=(/dev/FIX); DISK_INFO=('/dev/FIX|32G|Disk|FICT|0|sata|gpt')
  DISK_EXCLUDED=('/dev/USB|32G|Disk|the KLBurn USB stick itself')
  config_review 0 <<< "" > "$TMP/review"
  confirm_disk_write 2 <<< $'yes\ny' > "$TMP/disk" || exit 3
  confirm_disk_write 2 <<< $'yes\nno' > /dev/null && exit 1
  KLB_DISK_CJK=0
  result_add check_demo "中文检查" PASS "报告详情" > "$TMP/serial"
  info "Configuration review done" >> "$TMP/serial"
  LC_ALL=C grep -n '[^ -~]' "$TMP/serial" "$TMP/localize.log" "$RAW_DIR/config-review.txt" && exit 2
  exit 0
)
check "英文串口、日志、配置存档全为 ASCII，第二关拒绝不授权" 0 "$?"
check "中文阶段屏翻译采集状态" yes "$(grep -q '采集系统、主板' "$TMP/stage-start" && echo yes)"
check "阶段屏 36 行，按剩余高度保留日志，不输出结果详情" yes "$(python3 - "$TMP/stage" <<'PY'
import sys
s = open(sys.argv[1]).read()
assert s.startswith('\033[H') and s.endswith('\033[J') and s.count('\n') == 35
assert '01 硬件采集' in s and '05 生成报告' in s and s.count('采集样本') == 12
assert '跳过  中文检查' in s and 'check_demo' not in s and '报告详情' not in s
print("yes")
PY
)"
check "配置屏中文标题及标记" yes "$([[ "$(<"$TMP/review")" == *存储*可测试*启动盘* ]] && echo yes)"
check "配置存档强制英文" yes "$([[ "$(<"$TMP/localize/raw/config-review.txt")" == *STORAGE*TESTABLE* ]] && echo yes)"
check "日志保留 ID 和自动化锚点" yes "$([[ "$(<"$TMP/localize.log")" == *'check_demo: SKIPPED'*'Configuration review:'* ]] && echo yes)"
check "两关中文警告、清单、排除项与授权提示" yes \
  "$([[ "$(<"$TMP/disk")" == *写入测速*序列号*已有数据*启动盘*最终警告*授权覆盖数据* && "$(<"$TMP/disk")" != *'Type y'* ]] && echo yes)"
echo "=== 2.1.1 固定画布与任务清单 ==="
stage_fixture() {
  source "$LIB/core.sh"
  source "$LIB/ui.sh"
  KLBURN_LANG=zh; KLBURN_EDITION=full; UI_ASCII=0; KLB_TUI_ASCII=0
  COLS=120; ROWS=24; panel_palette 0
  RUN_DIR="$TMP/$1"; RAW_DIR="$RUN_DIR/raw"; MAIN_LOG="$RUN_DIR/test.log"
  mkdir -p "$RAW_DIR"
}
for cards in 0 2; do
  (
    stage_fixture "gpu-$cards"
    source "$LIB/bench.sh"
    source "$LIB/validate.sh"
    KLB_SCOPE=gpu; GPU_USABLE="$cards"
    bench_tool() { return 1; }
    ui_bench_stage 0
    bench_all 0
    validate_all
    [[ "${UI_TASK_STATE[bench_gpu]}" == skip && "${UI_TASK_STATE[val_gpu]}" == skip &&
       "$(ui_stage_begin 4 复查)" == *'02 基准验证 –'* ]] || exit 1
    if (( ! cards )); then [[ ! -s "$RUN_DIR/results.jsonl" ]]; fi
  ) >/dev/null
  check "GPU_USABLE=$cards 且无工具时基准和诊断都跳过，不伪造通过" 0 "$?"
done
(
  stage_fixture gpu-result
  source "$LIB/bench.sh"
  source "$LIB/validate.sh"
  KLB_SCOPE=gpu; GPU_USABLE=1
  bench_gpu_bandwidth() { result_add bw 带宽 PASS measured; }
  validate_gpu_diag() { result_add diag 诊断 FAIL failed; }
  ui_bench_stage 0
  bench_all 0
  validate_all
  [[ "${UI_TASK_STATE[bench_gpu]}" == pass && "${UI_TASK_STATE[val_gpu]}" == fail &&
     "$(ui_stage_begin 4 复查)" == *'02 基准验证 ✓'* ]]
) >/dev/null
check "显卡带宽通过且互联跳过时保留通过，诊断失败独立显示" 0 "$?"
for scenario in gpu-unusable gpu-no-tool full-unusable; do
  (
    stage_fixture "$scenario"
    KLB_SCOPE="${scenario%%-*}"; KLB_TOOLS="$RUN_DIR/tools"
    GPU_PRESENT=1; GPU_USABLE=0
    if [[ "$scenario" == gpu-no-tool ]]; then GPU_USABLE=1; fi
    gpu_stress() { result_add stress_gpu 显卡压测 SKIP missing; }
    turbostat_stop() { :; }
    # 运行入口的负载选择和压测收尾，跳过真实压测。
    # shellcheck source=/dev/null
    source <(sed -n '/^gpu_will_run=0$/,/^fi$/p; /^  # ---- 硬盘（单独跑/,/^  turbostat_stop$/p' "$FT") >/dev/null
    [[ "$gpu_will_run" == 0 ]] || exit 1
    jq -e 'select(.id == "stress_gpu" and .status == "SKIP")' "$RUN_DIR/results.jsonl" >/dev/null || exit 1
    marker=–
    if [[ "$KLB_SCOPE" == full ]]; then marker=✓; fi
    [[ "$(ui_verify_stage)" == *"03 满载烤机 $marker › [04 压后差分]"* &&
       "$(ui_stage_begin 5 生成报告)" == *"03 满载烤机 $marker › 04 压后差分 ✓"* ]]
  )
  check "$scenario 无显卡负载时仅显卡专项跳过第三步，复查和报告一致" 0 "$?"
done
for aborted_scope in disk gpu; do
  (
    KLB_SCOPE="$aborted_scope"
    stage_fixture "abort-$KLB_SCOPE"
    SCOPE_ABORT=1
    # shellcheck source=/dev/null
    source <(sed -n '/^report_step=5$/,/^ui_stage_next meta$/p' "$FT") >/dev/null
    [[ "$(ui_stage_render)" == *'01 硬件采集 ✓ › 02 基准验证 – › 03 满载烤机 – › 04 压后差分 – › [05 生成报告]'* ]]
  )
  check "$aborted_scope 专项作废后报告屏只勾选实际执行的采集" 0 "$?"
done
(
  stage_fixture disk-verify
  source "$LIB/verify.sh"
  KLB_SCOPE=disk; DISK_CONFIRMED=1; IPMI_OK=0
  collect_smart() { :; }; verify_smart() { :; }; collect_counters() { :; }
  verify_aer() { :; }; verify_dmesg() { :; }; verify_sel() { :; }; capture() { :; }
  verify_disk_temp() { result_add temp 温度 PASS normal; }
  verify_disk_selftest() { result_add selftest 自检 FAIL failed; }
  ui_verify_stage
  verify_all
  [[ "${UI_TASK_STATE[disk_temp]}" == pass && "${UI_TASK_STATE[disk_selftest]}" == fail &&
     "$(ui_stage_render)" == *'✓  硬盘温度'*'✗  硬盘自检复查'* ]] || exit 1
  DISK_CONFIRMED=0
  ui_verify_stage
  [[ -z "${UI_TASK_LABEL[disk_selftest]:-}" ]]
) >/dev/null
check "已确认写盘的自检失败不污染温度，未授权不登记自检" 0 "$?"
(
  stage_fixture conformance
  KLB_SCOPE=full
  collect_all() {
    local id
    for id in "${UI_TASK_IDS[@]}"; do
      [[ "$id" == conformance ]] || ui_stage_next "$id"
    done
  }
  conformance_all() {
    [[ "$UI_TASK_CURRENT" == conformance &&
       "$(ui_stage_render)" == *'91% 已完成 11/12 项 · 当前：配置一致性核对'* ]] || exit 1
    result_add check 配置 WARN mixed
  }
  # shellcheck source=/dev/null
  source <(sed -n '/^ui_collect_stage$/,/^ui_stage_end$/p' "$FT")
  [[ "${UI_TASK_STATE[baseline]}" == pass && "${UI_TASK_STATE[conformance]}" == warn ]]
) >/dev/null
check "配置核对前采集未到 100%，告警归属配置一致性核对" 0 "$?"
(
  stage_fixture pdf
  KLBURN_LANG=en; KLB_SCOPE=full
  REPORT_HTML="$RUN_DIR/report.html"; INTERNAL_HTML="$RAW_DIR/internal.html"
  touch "$REPORT_HTML" "$INTERNAL_HTML"
  have() { return 0; }
  timeout() { [[ "$3" == "$REPORT_HTML" ]] && printf 'pdf' > "$4"; }
  ui_stage_begin 5 Report pdf:PDF sync:Save >/dev/null
  # shellcheck source=/dev/null
  source <(sed -n '/^render_pdf() {$/,/^# .*校验清单$/p' "$FT") > "$RUN_DIR/conversion"
  ui_stage_next sync >> "$RUN_DIR/conversion"
  [[ "${UI_TASK_STATE[pdf]}" == pass && "$(<"$RUN_DIR/conversion")" != *Internal* &&
     "$(<"$MAIN_LOG")" == *'DEBUG Internal PDF conversion failed'* && "$(<"$MAIN_LOG")" != *WARN* ]]
)
check "内部 PDF 失败只入 DEBUG，不污染英文下一帧与客户 PDF 状态" 0 "$?"
(
  source "$LIB/core.sh"
  source "$LIB/ui.sh"
  MAIN_LOG="$TMP/workers.log"; KLB_SCOPE=full; KLBURN_LANG=zh; UI_ASCII=0; KLB_TUI_ASCII=0
  gpu_will_run=1; DURATION_SECONDS=1; CPU_SECS=1; MEM_SECS=1; GPU_SECS=1; burn_label="CPU + MEMORY + GPU"
  pcie_mark_gpus_loaded() { :; }
  stress_cpu() { info cpu-worker; }
  stress_mem() { warn mem-worker; }
  gpu_stress() { ok gpu-worker; }
  progress_bar_concurrent() { printf 'dashboard'; }
  # shellcheck source=/dev/null
  source <(sed -n '/^    ui_is_unicode && UI_PINNED=1$/,/^    unset UI_PINNED$/p' "$FT") > "$TMP/workers.screen"
  [[ "$(<"$TMP/workers.screen")" == dashboard && -z "${UI_PINNED:-}" &&
     "$(grep -cE '(cpu|mem|gpu)-worker$' "$MAIN_LOG")" == 3 ]]
)
check "并发压测只在日志中记录子进程消息，不挤走仪表盘" 0 "$?"
(
  export LC_ALL=C.UTF-8
  source "$LIB/core.sh"
  source "$LIB/ui.sh"
  source "$LIB/storage.sh"
  KLBURN_LANG=zh; UI_ASCII=0; KLB_TUI_ASCII=0; FBTERM_DISPLAY=1
  MAIN_LOG="$TMP/canvas.log"; RUN_DIR="$TMP/canvas"; RAW_DIR="$RUN_DIR/raw"
  mkdir -p "$RAW_DIR"
  KLB_CLOCK=12:34:56
  unset SECONDS
  C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'
  C_CYN=$'\033[1;36m'; C_GRY=$'\033[1;30m'; C_BLD=$'\033[1m'; C_RST=$'\033[0m'
  DISK_CAND=(/dev/sda /dev/sdb); DISK_INFO=('/dev/sda|1T|SSD|FICT|0|sata|gpt')
  DISK_EXCLUDED=()
  disk_io_rates() { printf 'sda 120 30 990\nsdb 50 5 10\n'; }
  disk_temp_c() { printf '35'; }
  date() { if [[ "$1" == +%s ]]; then echo 500; else echo "2026-12-15 12:34:56"; fi; }
  for size in 60:24 99:25 102:36 192:43; do
    COLS="${size%:*}"; ROWS="${size#*:}"
    for color in 0 1; do
      panel_palette "$color"
      pref="$RUN_DIR/$size-$color"
      select_scope <<< 1 > "$pref-scope"
      select_duration <<< 2 > "$pref-duration"
      ui_collect_stage > "$pref-start"
      SECONDS=100
      ui_stage_next sys >/dev/null
      SECONDS=102
      result_add demo 演示 SKIP 详情 >/dev/null
      result_add demo2 演示 PASS 详情 >/dev/null
      ui_stage_next mem >/dev/null
      ui_stage_task mem warn >/dev/null
      ui_stage_task sensors fail >/dev/null
      ui_stage_task smart skip >/dev/null
      ui_stage_task nic running >/dev/null
      SECONDS=105
      UI_STAGE_LINES=()
      for i in {1..50}; do UI_STAGE_LINES+=("12:34:56 信息  样本-$i"); done
      ui_stage_render > "$pref-stage"
      ui_stage_end >/dev/null
      config_review 0 <<< "" > "$pref-config"
      dash_disk "$(panel_width)" STANDARD 顺序写入 15 60 > "$pref-disk"
    done
  done
  KLB_SCOPE=info
  ui_collect_stage > "$RUN_DIR/info"
  # 只对照登记的任务，使用实际 scope_runs，绝不运行硬件命令。
  ui_stage_begin() {
    shift 2
    local item
    for item in "$@"; do printf '%s ' "${item%%:*}"; done
    printf '\n'
  }
  for KLB_SCOPE in full cpu mem gpu disk; do
    ui_bench_stage 1
    ui_verify_stage
  done > "$RUN_DIR/plan"
  KLB_SCOPE=disk; ui_bench_stage 0 >> "$RUN_DIR/plan"
)
check "阶段任务按实际范围、写盘授权过滤" yes "$(python3 - "$TMP/canvas" <<'PY'
from pathlib import Path
import sys
folder = Path(sys.argv[1])
assert [s.strip() for s in (folder / "plan").read_text().splitlines()] == [
    "bench_mem bench_gpu bench_cpu val_cpu val_gpu",
    "smart_post disk_temp counters ecc throttle aer dmesg sel bmc_sensors pcie",
    "bench_cpu val_cpu", "counters ecc throttle aer dmesg sel",
    "bench_mem", "counters ecc aer dmesg sel",
    "bench_gpu val_gpu", "counters aer dmesg sel pcie",
    "bench_disk", "smart_post disk_temp counters aer dmesg sel", ""]
info = (folder / "info").read_text()
assert "02 配置核对" in info and "03 生成报告" in info
assert all(label not in info for label in ["电源模块", "配置一致性核对", "基准验证", "满载烤机", "压后差分"])
print("yes")
PY
)"
check "菜单、任务、配置及硬盘仪表盘固定行数、颜色等价、无滚屏" yes "$(python3 - "$TMP/canvas" <<'PY'
from pathlib import Path
import re, sys, unicodedata
folder = Path(sys.argv[1])
def plain(s):
    return re.sub(r"\033\[[0-9;]*[A-Za-z]", "", s)
for size in ("60:24", "99:25", "102:36", "192:43"):
    w, h = map(int, size.split(":"))
    if w >= 100:
        w -= 2
    for screen in ("scope", "duration", "start", "stage", "config", "disk"):
        off, on = [(folder / f"{size}-{color}-{screen}").read_text() for color in (0, 1)]
        lines = plain(on).split("\n")
        assert plain(off) == plain(on), (size, screen, "color")
        assert len(lines) == h and lines[-1].strip(), (size, screen, len(lines))
        assert all(sum(1 + (unicodedata.east_asian_width(c) in "WF") for c in line) <= w for line in lines), (size, screen)
        assert "\033[44m" in on.splitlines()[0] and "\033[44" in on.splitlines()[-1]
        if screen in ("scope", "duration", "config"):
            assert f"\033[{h};1H" in on.splitlines()[-1] and "s]" in lines[-1]
        elif screen == "disk":
            assert "[03 满载烤机]" in lines[2] and "25%" in lines[4] and "1000 IOPS" in lines[-3]
        elif screen == "start":
            assert "0/12" in lines[4] and lines[7].count("○") == (2 if w >= 100 else 1)
        else:
            assert "33% 已完成 4/12 项 · 当前：网卡清单" in lines[4]
            assert all(x in plain(on) for x in ("✓  系统", "▲  内存", "✗  传感器", "–  硬盘", "●  网卡", "进行中…", "3s", "2s"))
            assert "样本-50" in lines[-3] and "样本-1 " not in plain(on) and "12:34:56" in lines[-1]
print("yes")
PY
)"
echo "=== 窄屏、收尾栏、预加载契约与 BMC 事件日志 ==="
for lang in zh en; do
  narrow="$(
    COLS=71; ROWS=25; FBTERM_DISPLAY=1; KLBURN_LANG="$lang"; UI_ASCII=0; KLB_TUI_ASCII=0
    RUN_DIR="$fixture"; REPORT_HTML="$fixture/report.html"
    panel_palette 1
    banner full; banner mem
    select_scope <<< 1 2>&1; printf '\n'; select_duration <<< 2 2>&1; printf '\n'
    verdict_banner PASS mem; verdict_banner INFO info; verdict_banner FAIL full
    completion_details full; completion_footer full
  )"
  check "$lang 71 列启动、双菜单、结论和收尾均不折行" yes "$(python3 -c '
import re, sys, unicodedata
lines = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", sys.stdin.read()).splitlines()
assert len(lines) > 70 and any("[c]" in line for line in lines)
assert all(sum(1 + (unicodedata.east_asian_width(c) in ("W","F")) for c in line) <= 71 for line in lines)
print("yes")
' <<< "$narrow")"
  for edition in full mem; do
    footer="$(KLBURN_LANG="$lang"; UI_ASCII=0; KLB_TUI_ASCII=0; COLS=144; FBTERM_DISPLAY=1; panel_palette 1; completion_footer "$edition")"
    check "$lang $edition 收尾栏去色后文本与宽度相同" \
      "$(KLBURN_LANG="$lang"; UI_ASCII=0; KLB_TUI_ASCII=0; COLS=144; FBTERM_DISPLAY=1; panel_palette 0; completion_footer "$edition")" \
      "$(strip_ansi <<< "$footer")"
  done
done
for doc in architecture operating; do
  check "$doc 说明开机预加载、维护终端、压测预热与 info 主动探测边界" yes \
    "$(python3 - "$ROOT/docs/$doc.md" <<'PY'
import sys
s = open(sys.argv[1]).read()
assert all(k in s for k in ('full', '开机异步预加载', '`nvidia`', 'nvidia_uvm', '持久模式',
                             '[0]', 'nvidia-smi', '预热', 'info', 'collect_all', '跳过 GPU、网络和硬盘主动探测'))
assert '`info` 跑基准' not in s
print('yes')
PY
)"
done

# 用函数隔离所有外部操作，验证真实整行输入，绝不连接 BMC。
sel_fixture() (
  KLBURN_LANG=zh; UI_ASCII="$1"; KLB_TUI_ASCII="$1"
  local scenario="$2" cleared=0
  have() { [[ "$scenario" != missing ]]; }
  sleep() { :; }
  timeout() {
    case "$*" in
      '60 ipmitool mc info') [[ "$scenario" != absent ]] ;;
      '60 ipmitool sel list')
        if (( ! cleared )); then printf 'a\nb\n'; return 0; fi
        case "$scenario" in
          reset) echo reset ;;
          reread_timeout) return 124 ;;
          reread_error) echo partial; return 1 ;;
        esac ;;
      '120 ipmitool sel clear') cleared=1; [[ "$scenario" != refused ]] ;;
      *) return 1 ;;
    esac
  }
  if [[ "$scenario" == timeout ]]; then read_line_countdown() { return 1; }; fi
  local rc=0
  bmc_clear_sel <<< "$3" || rc=$?
  printf 'rc=%s cleared=%s' "$rc" "$cleared"
)
sel="$(sel_fixture 0 ok yes)"
check "中文清 SEL 提示、不可逆警告、复核结果" yes \
  "$([[ "$sel" == *清除*事件日志*无法恢复*输入*yes*已清空*'rc=0 cleared=1' ]] && echo yes)"
check "中文清 SEL 单字母 y 仍拒绝" yes \
  "$([[ "$(sel_fixture 0 ok y)" == *未确认*'rc=1 cleared=0' ]] && echo yes)"
check "清 SEL 拒绝 yes 内部空格或制表符" yes \
  "$([[ "$(sel_fixture 0 ok 'y e s')" == *未确认*'rc=1 cleared=0' &&
      "$(sel_fixture 1 ok $'y\tes')" == *'Not confirmed'*'rc=1 cleared=0' ]] && echo yes)"
check "清 SEL 接受首尾空白和大小写混合的 yes" yes \
  "$([[ "$(sel_fixture 0 ok $' \tYeS  ')" == *已清空*'rc=0 cleared=1' ]] && echo yes)"
for scenario in reread_timeout reread_error; do
  sel_zh="$(sel_fixture 0 "$scenario" yes)"
  sel_en="$(sel_fixture 1 "$scenario" yes)"
  check "清 SEL 后 $scenario 中英文提示无法复核，不误报清空" yes \
    "$([[ "$sel_zh" == *无法确认*'rc=1 cleared=1' && "$sel_zh" != *已清空* &&
        "$sel_en" == *'unable to verify'*'rc=1 cleared=1' && "$sel_en" != *'SEL cleared:'* ]] && echo yes)"
done
check "中文清 SEL 超时不执行清除" yes \
  "$([[ "$(sel_fixture 0 timeout yes)" == *等待输入超时*'rc=1 cleared=0' ]] && echo yes)"
check "中文清 SEL 缺工具、无 BMC、命令失败与日志重置均有说明" yes \
  "$([[ "$(sel_fixture 0 missing yes)" == *缺少* && "$(sel_fixture 0 absent yes)" == *未检测到* &&
       "$(sel_fixture 0 refused yes)" == *清除命令失败* && "$(sel_fixture 0 reset yes)" == *日志重置* ]] && echo yes)"
sel="$(sel_fixture 1 ok yes)"
check "串口清 SEL 保持原英文和 ASCII" yes \
  "$([[ "$sel" == *'CLEAR BMC EVENT LOG (SEL)'*'Type yes to clear the SEL >'*'SEL cleared: 2 entries -> 0.'* ]] && echo yes)"
assert_ascii "串口清 SEL" "$(strip_ansi <<< "$sel" | tr -d '\r')"
if (( PASS < 40 )); then
  printf '  \033[31mFAIL\033[0m 只统计到 %d 条断言，明显偏少 —— 多半是 ok() 被 core.sh 顶掉了\n' "$PASS"
  FAIL=$((FAIL+1))
fi

echo
printf '通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
exit $(( FAIL > 0 ? 1 : 0 ))
