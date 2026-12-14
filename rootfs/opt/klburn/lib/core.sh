#!/usr/bin/env bash
# KLBurn 运行时核心：全局路径、日志、结果记录
#
# 中文界面在 fbterm 中运行，串口和原生文本控制台保持英文。

# ---------------------------------------------------------------- 常量
KLB_ROOT="/opt/klburn"
KLB_LIB="$KLB_ROOT/lib"
KLB_TOOLS="$KLB_ROOT/tools"

# 结果状态
ST_PASS="PASS"
ST_FAIL="FAIL"
ST_SKIP="SKIP"     # 没这个硬件 / 现场选择跳过，不算不合格
ST_WARN="WARN"     # 有异常读数但不足以判 FAIL

# ---------------------------------------------------------------- 颜色
if [[ -t 1 ]]; then
  C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'
  C_CYN=$'\033[1;36m'; C_GRY=$'\033[37m'; C_BLD=$'\033[1m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_GRY=""; C_BLD=""; C_RST=""
fi

# ---------------------------------------------------------------- 日志
# RUN_DIR 确定之前先写 /tmp，确定之后 log_attach 会把内容接过去
MAIN_LOG="/tmp/klburn-early.log"

# ⚠️ 外面这层 `{ ...; } 2>/dev/null` 不是多余的。
# 重定向失败（日志文件不可写）时，报错是 **shell 在执行命令之前**打出来的，
# 打在 shell 自己的 stderr 上：
#     core.sh: line NN: /tmp/klburn-early.log: Permission denied
# 命令级的 `2>/dev/null` 和 `|| true` 都管不着它 —— 前者只管 printf 自己的
# stderr，后者只吞退出码。和 capture() 里吃掉 bash 那行 "Killed" 是同一类问题。
# 日志写不进去绝不能在现场屏幕上刷红字，更不能因此中断测试。
_log_raw() { { printf '%s\n' "$*" >> "$MAIN_LOG"; } 2>/dev/null || true; }

ts()   { date '+%Y-%m-%d %H:%M:%S'; }
tss()  { date '+%H:%M:%S'; }

# 英文原文只写一次。显示名只在中文控制台生效，不把报告详情带上屏。
_log_message() {
  local level="$1" text="$2" result_name="${3:-}" color label stamp raw_level
  case "$level" in
    OK)   color="$C_GRN"; label=" OK  " ;;
    WARN) color="$C_YEL"; label=" WARN" ;;
    FAIL) color="$C_RED"; label=" FAIL" ;;
    *)    color="$C_CYN"; label="" ;;
  esac
  stamp="$(ts)"
  printf -v raw_level '%-5s' "$level"
  if [[ "$text" == *[!\ -~]* ]]; then
    text="$(printf '%s' "$text" | LC_ALL=C tr -cd '\40-\176')"
  fi
  _log_raw "[$stamp] $raw_level $text"
  [[ "${UI_PINNED:-0}" != 1 ]] || return 0
  # 清单汇总当前任务的消息，失败和告警优先，仅跳过时显示跳过。
  if [[ -n "${UI_TASK_CURRENT:-}" ]]; then
    case "${4:-$level}:${UI_TASK_STATUS:-}" in
      FAIL:*) UI_TASK_STATUS=fail ;;
      WARN:fail) ;;
      WARN:*) UI_TASK_STATUS=warn ;;
      OK:|OK:skip) UI_TASK_STATUS=pass ;;
      SKIP:) UI_TASK_STATUS=skip ;;
    esac
  fi
  if [[ -n "${UI_STAGE:-}" ]] && ! ui_is_cjk; then
    ui_stage_log " $level" "$text" "${stamp##* }"
    return
  fi
  if [[ "${KLBURN_LANG:-en}" == zh ]] && declare -F ui_is_cjk >/dev/null && ui_is_cjk; then
    if [[ -n "$result_name" ]]; then
      text="$result_name"
    else
      text="$(ui_log_t "$text")"
    fi
    case "$level" in
      OK) label=" 通过" ;; WARN) label=" 告警" ;; FAIL) label=" 失败" ;;
      INFO) label=" 信息"; [[ "${4:-}" != SKIP ]] || label=" 跳过" ;;
    esac
    if [[ -n "${UI_STAGE:-}" ]]; then
      ui_stage_log "$label" "$text" "${stamp##* }"
      return
    fi
  fi
  printf '%s[%s]%s%s %s\n' "$color" "${stamp##* }" "$label" "$C_RST" "$text"
}

info() { _log_message INFO "$*"; }
ok()   { _log_message OK "$*"; }
warn() { _log_message WARN "$*"; }
fail() { _log_message FAIL "$*"; }
dbg()  { _log_raw "[$(ts)] DEBUG $*"; }

# RUN_DIR 就绪后调用，把早期日志并进去
log_attach() {
  local newlog="$1"
  mkdir -p "$(dirname "$newlog")"
  if [[ -f "$MAIN_LOG" && "$MAIN_LOG" != "$newlog" ]]; then
    cat "$MAIN_LOG" >> "$newlog" 2>/dev/null || true
    rm -f "$MAIN_LOG"
  fi
  MAIN_LOG="$newlog"
}

# ---------------------------------------------------------------- 采集执行
# capture [-t 秒] <输出文件名(相对 raw/)> <命令...>
# 命令的 stdout+stderr 一起落盘；返回命令自己的退出码。
# 统一加超时：现场遇到过 lshw / ipmitool 在异常 BMC 上卡死不返回，
# 出厂测试不能因为一条采集命令就整个挂住。
#
# 注意别写成 `CAPTURE_TIMEOUT=90 capture ...` —— bash 里这种前缀赋值对函数调用
# 结束后仍然残留，会悄悄改掉后面所有采集的超时。所以用显式 -t 参数。
capture() {
  local t=120
  if [[ "${1:-}" == "-t" ]]; then t="$2"; shift 2; fi
  local out="$RAW_DIR/$1"; shift
  mkdir -p "$(dirname "$out")"
  dbg "capture($t s) $* -> $out"
  if ! command -v "$1" >/dev/null 2>&1; then
    printf '(command not found: %s)\n' "$1" > "$out"
    return 127
  fi
  # 外面这层 `{ ...; } 2>/dev/null` 是专门用来吃掉 bash 自己打的那行
  #     /opt/klburn/lib/core.sh: line NN: 1234 Killed  timeout --kill-after=10s ...
  # 采集命令超时被 --kill-after 用 SIGKILL 收掉时，bash 会把这条子进程死亡报告
  # 写到**它自己的** stderr 上（不是子进程的 stderr），现场屏幕上就冒出一行
  # 看着像崩了的红字。子进程自己的 stdout/stderr 由里面的 `> "$out" 2>&1`
  # 收进采集文件，不受这层影响。
  { timeout --kill-after=10s "$t" "$@" > "$out" 2>&1 ; } 2>/dev/null
  local rc=$?
  if (( rc == 124 || rc == 137 )); then
    printf '\n(TIMEOUT after %ss: %s)\n' "$t" "$*" >> "$out"
    # 以前只写进日志文件（dbg），屏幕上只剩 bash 那行 Killed，现场根本不知道
    # 是哪条采集超时了。改成明确告诉人：超时了、超时的是谁、不影响继续跑。
    warn "capture timed out after ${t}s: $1 (non-fatal, continuing)"
  fi
  return $rc
}

# capture_json [-t 秒] <输出文件名(相对 raw/，以 .json 结尾)> <命令...>
#
# JSON 不能沿用 capture() 的 stdout+stderr 合流：不少工具会在 stderr 打告警，
# stdout 仍然是合法 JSON；两路一合，文件扩展名虽然叫 .json，内容却无法解析。
# 正常 stdout 留在 .json，stderr 单独留在 .stderr.txt。stdout 不是合法 JSON
# 时改存 .invalid.txt，绝不留下一个看起来可供程序读取的假 JSON。
capture_json() {
  local t=120
  if [[ "${1:-}" == "-t" ]]; then t="$2"; shift 2; fi
  local rel="$1"; shift
  local out="$RAW_DIR/$rel"
  local stem="${out%.json}"
  local err="${stem}.stderr.txt"
  local invalid="${stem}.invalid.txt"
  local tmp="${out}.tmp.$$"
  mkdir -p "$(dirname "$out")"
  rm -f "$out" "$invalid" "$tmp"
  : > "$err"
  dbg "capture_json($t s) $* -> $out"

  if ! command -v "$1" >/dev/null 2>&1; then
    printf '(command not found: %s)\n' "$1" > "$err"
    return 127
  fi

  { timeout --kill-after=10s "$t" "$@" > "$tmp" 2> "$err" ; } 2>/dev/null
  local rc=$?
  if (( rc == 124 || rc == 137 )); then
    printf '\n(TIMEOUT after %ss: %s)\n' "$t" "$*" >> "$err"
    warn "capture timed out after ${t}s: $1 (non-fatal, continuing)"
  fi

  if [[ -s "$tmp" ]] && python3 -c \
       'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' \
       "$tmp" >/dev/null 2>&1; then
    mv "$tmp" "$out"
  else
    [[ -e "$tmp" ]] && mv "$tmp" "$invalid"
    printf '(stdout was not valid JSON; saved as %s)\n' \
      "$(basename "$invalid")" >> "$err"
  fi
  return $rc
}

# have <cmd> —— 命令是否存在
have() { command -v "$1" >/dev/null 2>&1; }

# count_lines <文件> —— 非空行数，保证输出是一个干干净净能直接做算术的整数。
#
# ⚠️ 别再写 `n="$(grep -c . "$f" || echo 0)"` 了。grep -c 在计数为 0 时会
#    **既打印 "0" 又返回 1**，于是 || 分支再补一个 0，变量就成了两行的 "0\n0"。
#    拿它做 `(( n > 0 ))` 会在现场屏幕上直接抛
#        ((: 0
#        0: arithmetic syntax error in expression
#    而且条件恒为假。最阴的是它只在"计数为 0"时发作 —— 也就是
#    **每一台健康的机器**都会中招（干净机器的 dmesg-errors.txt 必然是空的），
#    反倒是有问题的机器不会。所有计数一律走这个函数。
count_lines() {
  local f="${1:-}" n
  [[ -f "$f" ]] || { printf '0'; return; }
  n="$(grep -c . "$f" 2>/dev/null)"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s' "$n"
}

# ---------------------------------------------------------------- 结果记录
# result_add <id> <显示名(中文)> <状态> <一句话结论(中文)> [详情文件相对路径] [origin]
#
# 第六个参数 `origin` 只有一个合法值：**self**，意思是
# 「这条 SKIP 的原因在我们这边，不在被测机器上」——
# 盘里没带某个基准/诊断程序、程序跑了没给出有效结果，都属于这一类。
#
# ⚠️ 它**只对 SKIP 有意义**，而且**只影响交付报告印不印这一行**：
#    `results.jsonl`、内部工程报告、屏幕输出全都一个字不少。
#
# 为什么要有它（1.9.4，客户当面骂过一次）：交付报告里印一行
#    「SKIP  显卡专项诊断  当前测试环境未包含显卡厂商诊断程序」
# 客户读到的不是"这台机器没问题"，是"这家供应商的工具箱是破的"。
# 我们没带程序，跟他这台机器好不好毫无关系，那一行对他做"收还是不收"
# 的决定没有任何帮助 —— 属于 report-policy 二-5 那把尺子
# （判的是我们、不是机器）。
#
# **判据写在产生这条结论的地方，不写在报告生成器里。**
# 报告那边只认 origin，不去猜文案 —— 猜文案的做法（"看看句子里有没有
# '未包含'"）在改一次措辞之后就会静悄悄失效，而失效的方向是漏出去。
#
# 反过来一样要守住：**「这台机器上没有可测的东西」不是 self**。
# 「本机只安装了 1 张显卡，没有卡间互联可测」「未发现可测试的本机硬盘」
# 讲的是被测机器的事实，客户有权知道，照常进报告。
result_add() {
  local id="$1" name="$2" status="$3" detail="$4" ref="${5:-}" origin="${6:-}"
  mkdir -p "$RUN_DIR"
  if [[ -f "$RUN_DIR/run_manifest.json" ]]; then
    python3 -I "${BASH_SOURCE[0]%/*}/run_state.py" result "$RUN_DIR" \
      "$id" "$name" "$status" "$detail" "$ref" "$origin" "$(ts)" "${7:-}" 2>>"$MAIN_LOG" || return 1
  else
    jq -cn \
      --arg id "$id" --arg name "$name" --arg status "$status" \
      --arg detail "$detail" --arg ref "$ref" --arg t "$(ts)" \
      --arg origin "$origin" \
      '{id:$id,name:$name,status:$status,detail:$detail,ref:$ref,time:$t}
       + (if $origin == "" then {} else {origin:$origin} end)' \
      >> "$RUN_DIR/results.jsonl"
  fi

  case "$status" in
    "$ST_PASS") _log_message OK   "$id" "$name" ;;
    "$ST_FAIL") _log_message FAIL "$id" "$name" ;;
    "$ST_SKIP") _log_message INFO "$id: SKIPPED" "$name" SKIP ;;
    *)          _log_message WARN "$id" "$name" ;;
  esac
}

# 在真实调用边界切换清单。无界面的采集器及串口沿用原流程。
ui_stage_next() {
  [[ -n "${UI_STAGE:-}" ]] || return 0
  if [[ -n "$UI_TASK_CURRENT" ]]; then
    ui_stage_task "$UI_TASK_CURRENT" "${UI_TASK_STATUS:-pass}"
  fi
  if [[ -n "${1:-}" ]]; then
    ui_stage_task "$1" running
    # 可选基准和诊断必须取得结果才能显示通过，提前返回时保留跳过。
    UI_TASK_STATUS="${2:-}"
  fi
}

# metric_add <组> <键> <值> —— 给报告用的零散数值
metric_add() {
  mkdir -p "$RUN_DIR"
  jq -cn --arg g "$1" --arg k "$2" --arg v "$3" \
    '{group:$g,key:$k,value:$v}' >> "$RUN_DIR/metrics.jsonl"
}

# ---------------------------------------------------------------- 温度阈值
# 可在 /opt/klburn/klburn.conf 里覆盖
# 服务器 CPU 满载跑到 80 多度是常态，88 告警太灵敏，现场每台机器都刷黄。
# 0.6.0 起放宽到 95 告警 / 100 判故障：Intel 服务器 CPU 的 Tjmax 一般在 100~105°C，
# 到 100 度已经在降频保护了，那才是真的散热不行。
: "${CPU_TEMP_WARN:=95}"
: "${CPU_TEMP_FAIL:=100}"
# 显卡这两个只是**兜底**：真正用的是每张卡自己上报的降频/关机温度
# （见 lib/gpu.sh 的 gpu_resolve_temp_thresholds，它会就地改写这两个变量）。
# 1.9.3 之前钉死 83/90，而 RTX 4090 自报的最高工作温度就是 84°C —— 好卡每轮都刷黄。
# 兜底只在"驱动一个温度限值都不给"时生效，所以取一个各代卡都不至于误伤的值。
: "${GPU_TEMP_WARN:=90}"
: "${GPU_TEMP_FAIL:=95}"
# 硬盘温度。以前叫 NVME_TEMP_*，但定义了之后一直没人用（任何盘的温度都不参与判定）。
# 改名成 DISK_TEMP_* 并在 verify.sh 里真正接上：SMART 上报温度的盘都按这个判，
# 不限于 NVMe —— 机械盘跑到 70°C 一样是散热出了问题。
: "${DISK_TEMP_WARN:=70}"
: "${DISK_TEMP_FAIL:=80}"

# 读 CPU 最高温度（摄氏整数）。读不到输出空。
# 直接读 hwmon，比每次 fork 一个 sensors 快得多——压测期间每 5 秒采一次。
cpu_temp_max_c() {
  local max="" f v name d
  for d in /sys/class/hwmon/hwmon*; do
    [[ -r "$d/name" ]] || continue
    name="$(<"$d/name")"
    case "$name" in
      coretemp|k10temp|zenpower|cpu_thermal) ;;
      *) continue ;;
    esac
    for f in "$d"/temp*_input; do
      [[ -r "$f" ]] || continue
      v="$(<"$f")"
      [[ "$v" =~ ^[0-9]+$ ]] || continue
      v=$(( v / 1000 ))
      (( v > 0 && v < 150 )) || continue
      [[ -z "$max" || v -gt max ]] && max="$v"
    done
  done
  if [[ -z "$max" && -n "${RAW_DIR:-}" ]]; then
    max="$(python3 -I "${BASH_SOURCE[0]%/*}/inventory.py" temps "$RAW_DIR" "${BMC_LIVE_FILE:-/dev/null}" |
      awk 'NR==1 || $2>m {m=$2} END{print m}')"
  fi
  # Only CPU thermal zones describe a processor temperature.
  if [[ -z "$max" ]]; then
    for f in /sys/class/thermal/thermal_zone*/temp; do
      [[ -r "$f" && -r "${f%/temp}/type" ]] || continue
      case "$(<"${f%/temp}/type")" in x86_pkg_temp|cpu_thermal|cpu-thermal) ;; *) continue ;; esac
      v="$(<"$f")"
      [[ "$v" =~ ^[0-9]+$ ]] || continue
      v=$(( v / 1000 ))
      (( v > 0 && v < 150 )) || continue
      [[ -z "$max" || v -gt max ]] && max="$v"
    done
  fi
  printf '%s' "$max"
}

# ---------------------------------------------------------------- 采样状态
# "要两次采样求差"的那几个函数（RAPL 功耗、CPU 占用率、磁盘 I/O 速率）
# 把"上一次的读数"存在这里。
#
# ⚠️ **绝不能存在 shell 全局变量里。**调用点全长这样：
#       p="$(cpu_power_w)"                      # 命令替换
#       while read ... < <(cpu_pkg_busy_pct)    # 进程替换
#       while read ... < <(disk_io_rates)
#    两种都在**子 shell**里跑，函数里对全局的赋值出了子 shell 就没了（§11-28）。
#    调用方通常会先在父 shell 里调一次"打基准"，于是"上一次"就**永远停在那次
#    基准上** —— 每个采样点算出来的都是"从压测开始到现在的平均值"，
#    不是此刻的瞬时值。
#
#    这不是理论问题。1.7.8 现场那台 2x Xeon Gold 6530 的功耗曲线：前 14 分钟
#    稳稳一条直线（平均值当然平），RAPL 计数器第一次回绕之后整条线塌到
#    429 W 再每个采样点爬 4 瓦，爬到测试结束都没爬回去，中间还塌了四次。
#    屏幕上的 CPU 占用率和硬盘速率是同一个病，只是满载时平均值和瞬时值差不多，
#    看不出来。
#
#    落到文件里，跨子 shell 才留得住。/run 是 tmpfs，盘里跑的时候一定有；
#    脱机跑测试时用 KLBURN_STATE_DIR 指到临时目录。
sample_state_file() {
  local d
  for d in "${KLBURN_STATE_DIR:-/run/klburn}" "${TMPDIR:-/tmp}/klburn-state"; do
    [[ -d "$d" ]] || mkdir -p "$d" 2>/dev/null || continue
    [[ -w "$d" ]] || continue
    printf '%s/%s' "$d" "$1"
    return 0
  done
  return 1
}

# ---------------------------------------------------------------- CPU 功耗
# 读 RAPL 能量计数器算封装功耗（瓦）。
#
# RAPL 给的是**累计能量**（微焦耳），不是瞬时功率，所以必须两次采样求差再除以时间。
# 第一次调用只能记下基准、没法给出数字，返回空——调用方要能接受空值
# （读不到数据绝不能当成 0 瓦或者故障）。
#
# 只取 package 域（intel-rapl:0、intel-rapl:1 ...），不取里面的 core/uncore 子域
# （intel-rapl:0:0 之类），否则会重复计算。多路机器把每颗 CPU 加起来。
# AMD 的 zen 系列在新内核上也走 intel-rapl 这套接口，名字如此而已。
#
# ⚠️ **同一个 package 域在 /sys/class/powercap 下能被两条路径同时匹配到**，
#    照单全加就是整份报告的功耗曲线**翻一倍**：
#      /sys/class/powercap/intel-rapl:0                 ← zone 自己的 class 软链
#      /sys/class/powercap/intel-rapl/intel-rapl:0      ← 从 control type 目录进去
#    powercap 框架把 control type（intel-rapl）和每个 zone（intel-rapl:N）
#    都注册进 class 目录，而 zone 的 device 父节点又正是 control type，
#    于是同一块硬件在两条路径下各出现一次。原意是"第一条取不到再退第二条"，
#    写成一个 for 就成了相加。
#
#    这不是理论问题：1.7.8~1.8.2 现场那台 2x Xeon Gold 6530 报出 **1034 W**
#    封装功耗，而它的 MSR_PKG_POWER_LIMIT(0x610) PL1 = 270 W/颗、两颗顶天
#    540 W，BMC 的 Sys_Total_Power 整机才 570~627 W。1034 / 2 = 517 W
#    才是真值。2x Jintide C5218R（PL1 125 W/颗）报 567 W 同理。
#
#    去重按 zone 名（intel-rapl:N 在一个 control type 里唯一），不用 realpath，
#    省掉每次采样几个子进程。
#
# 计数器会回绕，超出 max_energy_range_uj 就从 0 重来；差值为负时按一次回绕补回来。

# 该求和的 package 域目录，一个 zone 只出现一次。
# 抽成单独一个函数是为了能脱机测（tests/test-hw-checks.sh 用 KLBURN_POWERCAP
# 指到一棵假的 sysfs 上，把"两条路径指同一个 zone"这件事复现出来）。
rapl_pkg_zones() {
  local root="${KLBURN_POWERCAP:-/sys/class/powercap}"
  local d zone seen=" "
  for d in "$root"/intel-rapl:[0-9]* "$root"/intel-rapl/intel-rapl:[0-9]*; do
    zone="${d##*/}"
    # 只要 package 层：名字里带两个冒号的是子域，跳过
    [[ "$zone" == *:*:* ]] && continue
    # 同一个 zone 从两条路径各来一次，只认第一次
    [[ "$seen" == *" $zone "* ]] && continue
    [[ -r "$d/energy_uj" ]] || continue
    seen+="$zone "
    printf '%s\n' "$d"
  done
}

cpu_power_w() {
  local total=0 found=0 d f v now sf prev_uj="" prev_ts=""
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    f="$d/energy_uj"
    v="$(<"$f")" 2>/dev/null || continue
    [[ "$v" =~ ^[0-9]+$ ]] || continue
    total=$(( total + v ))
    found=1
  done < <(rapl_pkg_zones)
  (( found )) || { printf ''; return; }

  now="$(date +%s%N)"
  sf="$(sample_state_file rapl.prev)" || { printf ''; return; }
  [[ -r "$sf" ]] && read -r prev_uj prev_ts < "$sf"
  printf '%s %s\n' "$total" "$now" > "$sf"
  # 第一次没有可比的基准
  [[ "$prev_uj" =~ ^[0-9]+$ && "$prev_ts" =~ ^[0-9]+$ ]] || { printf ''; return; }

  local duj=$(( total - prev_uj ))
  local dns=$(( now - prev_ts ))

  (( dns > 0 )) || { printf ''; return; }
  # 回绕：差值为负说明计数器翻过一轮，用第一个域的量程补一次，补不出来就放弃这个点
  # （同一台机器上各 package 的量程是一样的，取第一个就够）
  if (( duj < 0 )); then
    local max="" z
    z="$(rapl_pkg_zones | head -1)"
    [[ -n "$z" && -r "$z/max_energy_range_uj" ]] && max="$(<"$z/max_energy_range_uj")"
    [[ "$max" =~ ^[0-9]+$ ]] || { printf ''; return; }
    duj=$(( duj + max ))
    (( duj < 0 )) && { printf ''; return; }
  fi

  # 瓦 = 微焦 / 微秒 = duj / (dns/1000)
  awk -v uj="$duj" -v ns="$dns" 'BEGIN{ w = uj * 1000 / ns; if (w >= 0 && w < 3000) printf "%d", w }'
}

# 逐颗物理 CPU 的封装温度 -> 每行 "CPU<N> <摄氏度>"，读不到就不输出那一行。
#
# 一个 coretemp/k10temp 的 hwmon 目录对应一颗物理 CPU。优先取带
# "Package id N"（Intel）或 "Tctl"/"Tdie"（AMD）标签的那一路 —— 那是整颗
# 封装的温度；取不到才退回该颗 CPU 所有核心里的最高值。
#
# 为什么要逐颗而不是只报一个最大值：双路机器上一颗 52°C、另一颗 78°C
# 是典型的散热器没装好/风道偏，只报最大值看不出来是哪一颗。
cpu_temp_per_pkg() {
  local d name f label v best idx=0
  for d in /sys/class/hwmon/hwmon*; do
    [[ -r "$d/name" ]] || continue
    name="$(<"$d/name")"
    case "$name" in
      coretemp|k10temp|zenpower|cpu_thermal) ;;
      *) continue ;;
    esac
    best=""
    for f in "$d"/temp*_input; do
      [[ -r "$f" ]] || continue
      label=""
      [[ -r "${f%_input}_label" ]] && label="$(<"${f%_input}_label")"
      v="$(<"$f")"
      [[ "$v" =~ ^[0-9]+$ ]] || continue
      v=$(( v / 1000 ))
      (( v > 0 && v < 150 )) || continue
      case "$label" in
        Package*|Tctl*|Tdie*) best="$v"; break ;;   # 整颗封装的读数，优先
      esac
      [[ -z "$best" || v -gt best ]] && best="$v"
    done
    if [[ -n "$best" ]]; then
      printf 'CPU%d %s\n' "$idx" "$best"
      idx=$(( idx + 1 ))
    fi
  done
}

# 全核平均频率 MHz
cpu_freq_avg_mhz() {
  local sum=0 n=0 f v
  for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; do
    [[ -r "$f" ]] || continue
    v="$(<"$f")"
    [[ "$v" =~ ^[0-9]+$ ]] || continue
    sum=$(( sum + v / 1000 )); n=$(( n + 1 ))
  done
  if (( n > 0 )); then
    printf '%s' $(( sum / n ))
  else
    # 退路：/proc/cpuinfo
    awk -F': ' '/cpu MHz/{s+=$2; n++} END{if(n>0) printf "%d", s/n}' /proc/cpuinfo 2>/dev/null
  fi
}

# 逐颗物理 CPU 的平均频率 -> 每行 "<封装号> <MHz>"
#
# 和 cpu_temp_per_pkg 配对用：温度按 hwmon 目录分颗，频率按 topology 分颗。
# 两边的"第几颗"都是从 0 数起，仪表盘上就能并成一行。
cpu_freq_per_pkg() {
  cpu_pkg_map_init
  local -A sum=() cnt=()
  local d n p f v
  for d in /sys/devices/system/cpu/cpu[0-9]*; do
    n="${d##*/cpu}"
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    f="$d/cpufreq/scaling_cur_freq"
    [[ -r "$f" ]] || continue
    v="$(<"$f")"
    [[ "$v" =~ ^[0-9]+$ ]] || continue
    p="${_PKG_OF_CPU[$n]:-0}"
    sum[$p]=$(( ${sum[$p]:-0} + v / 1000 ))
    cnt[$p]=$(( ${cnt[$p]:-0} + 1 ))
  done
  for p in $(printf '%s\n' "${!cnt[@]}" | sort -n); do
    printf '%s %s\n' "$p" $(( sum[$p] / cnt[$p] ))
  done
}

# 逻辑 CPU -> 物理封装号 的映射，只建一次。
# 取不到 topology（虚拟机里常见）时一律算第 0 颗 —— 宁可把两颗并成一颗显示，
# 也不要因为读不到就整块不画。
declare -A _PKG_OF_CPU=()
_PKG_MAP_DONE=0
cpu_pkg_map_init() {
  (( _PKG_MAP_DONE )) && return 0
  local d n p
  for d in /sys/devices/system/cpu/cpu[0-9]*; do
    n="${d##*/cpu}"
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    p=0
    if [[ -r "$d/topology/physical_package_id" ]]; then
      p="$(<"$d/topology/physical_package_id")"
      [[ "$p" =~ ^[0-9]+$ ]] || p=0
    fi
    _PKG_OF_CPU[$n]="$p"
  done
  _PKG_MAP_DONE=1
}

# 逐颗物理 CPU 的占用率 -> 每行 "<封装号> <百分比>"
#
# 只读一次 /proc/stat（一个文件，很便宜），按封装把各逻辑核的时间片加起来。
# 占用率是两次采样之间的**差值**，所以第一次调用给不出数字、什么都不输出 ——
# 调用方要能接受空（读不到 ≠ 0%，更不是故障）。
# 上一次的读数存在文件里，理由见 sample_state_file。
cpu_pkg_busy_pct() {
  cpu_pkg_map_init
  local -A tot=() idl=()
  local cpu us ni sy id io ir sq st rest n p have=0
  while read -r cpu us ni sy id io ir sq st rest; do
    [[ "$cpu" == cpu[0-9]* ]] || continue
    n="${cpu#cpu}"
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    [[ "$us$ni$sy$id" =~ ^[0-9]+$ ]] || continue
    p="${_PKG_OF_CPU[$n]:-0}"
    tot[$p]=$(( ${tot[$p]:-0} + us + ni + sy + id + io + ir + sq + st ))
    idl[$p]=$(( ${idl[$p]:-0} + id + io ))
    have=1
  done < /proc/stat
  (( have )) || return 0

  local sf; sf="$(sample_state_file cpubusy.prev)" || return 0
  local -A ptot=() pidl=()
  local pt pi
  if [[ -r "$sf" ]]; then
    while read -r p pt pi; do
      [[ "$p" =~ ^[0-9]+$ && "$pt" =~ ^[0-9]+$ && "$pi" =~ ^[0-9]+$ ]] || continue
      ptot[$p]="$pt"; pidl[$p]="$pi"
    done < "$sf"
  fi

  local dt di
  for p in $(printf '%s\n' "${!tot[@]}" | sort -n); do
    if [[ -n "${ptot[$p]:-}" ]]; then
      dt=$(( tot[$p] - ptot[$p] ))
      di=$(( idl[$p] - pidl[$p] ))
      (( dt > 0 )) && printf '%s %s\n' "$p" $(( (dt - di) * 100 / dt ))
    fi
  done

  # 存新基准放在最后：上面那圈还要用旧值，写文件不能插在中间
  : > "$sf"
  for p in "${!tot[@]}"; do
    printf '%s %s %s\n' "$p" "${tot[$p]}" "${idl[$p]}" >> "$sf"
  done
}

# CPU 型号，给屏幕用（不是文件名，所以保留空格）
cpu_model_display() {
  local m
  m="$(awk -F': ' '/^model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null)"
  [[ -n "$m" ]] || m="Unknown CPU"
  m="${m//(R)/}"; m="${m//(TM)/}"; m="${m//(tm)/}"
  printf '%s' "$m" \
    | sed -E 's/@.*$//; s/\bCPU\b//g; s/\bProcessor\b//g; s/[[:space:]]+/ /g; s/^ +| +$//g'
}

# 内存占用 -> "<已用MB> <总量MB>"
mem_used_total_mb() {
  awk '/MemTotal/{tot=$2} /MemAvailable/{av=$2}
       END{ if (tot > 0) printf "%d %d", (tot-av)/1024, tot/1024 }' /proc/meminfo 2>/dev/null
}

# 内存 ECC 计数 -> "<可纠正> <不可纠正>"，读不到给 "-- --"
#
# 走内核自带的 EDAC sysfs，不需要任何额外工具 —— 现场那一屏必须便宜。
# 结构化的逐 DIMM 计数（rasdaemon）在采集阶段单独取，那份进报告。
#
# ⚠️ 读不到就是读不到（这台机器的内存控制器没有 EDAC 驱动，很常见），
# 绝不能当成 0，更不能当成故障。
mem_ecc_counts() {
  local ce=0 ue=0 f v got=0
  for f in /sys/devices/system/edac/mc/mc[0-9]*/ce_count \
           /sys/devices/system/edac/mc/mc[0-9]*/ce_noinfo_count; do
    [[ -r "$f" ]] || continue
    v="$(<"$f")"; [[ "$v" =~ ^[0-9]+$ ]] || continue
    ce=$(( ce + v )); got=1
  done
  for f in /sys/devices/system/edac/mc/mc[0-9]*/ue_count \
           /sys/devices/system/edac/mc/mc[0-9]*/ue_noinfo_count; do
    [[ -r "$f" ]] || continue
    v="$(<"$f")"; [[ "$v" =~ ^[0-9]+$ ]] || continue
    ue=$(( ue + v )); got=1
  done
  if (( got )); then printf '%s %s' "$ce" "$ue"; else printf -- '-- --'; fi
}

# 单块盘的温度（摄氏整数），读不到输出空。
#
# /sys/block/<盘>/device/hwmon*/temp1_input 一条路同时覆盖 SATA（drivetemp，
# 内核 5.5+）和 NVMe（nvme 驱动自带 hwmon）。压测期间不能去跑 smartctl ——
# 那会和 fio 抢同一块盘的队列，把带宽数字搞脏。
disk_temp_c() {
  local base="${1:-}" f v
  [[ -n "$base" ]] || return 0
  for f in /sys/block/"$base"/device/hwmon*/temp1_input \
           /sys/block/"$base"/device/device/hwmon*/temp1_input; do
    [[ -r "$f" ]] || continue
    v="$(<"$f")"
    [[ "$v" =~ ^-?[0-9]+$ ]] || continue
    v=$(( v / 1000 ))
    (( v > 0 && v < 150 )) || continue
    printf '%s' "$v"
    return 0
  done
}

# 逐盘的读写速率 -> 每行 "<盘名> <读MB/s> <写MB/s> <IOPS>"
#
# 读 /proc/diskstats 两次求差。和 RAPL 一样是累计计数器，第一次调用只记基准、
# 不输出任何行。字段（内核文档 iostats.rst）：
#   $1 major $2 minor $3 name $4 读完成数 $6 读扇区 $8 写完成数 $10 写扇区
# 扇区一律按 512 字节算（这是块层的固定单位，和盘的物理扇区大小无关）。
# 上一次的读数存在文件里，理由见 sample_state_file。
disk_io_rates() {
  local now dt name rs ws rio wio prev sf prev_ts=""
  now="$(date +%s)"
  local -A cur=()
  while read -r _ _ name rio _ rs _ wio _ ws _; do
    [[ "$name" =~ ^(sd[a-z]+|nvme[0-9]+n[0-9]+|vd[a-z]+|hd[a-z]+)$ ]] || continue
    [[ "$rs$ws$rio$wio" =~ ^[0-9]+$ ]] || continue
    cur[$name]="$rs $ws $rio $wio"
  done < /proc/diskstats

  sf="$(sample_state_file diskstat.prev)" || return 0
  # 状态文件第一行是时间戳，之后每行 "<盘名> <读扇区> <写扇区> <读次数> <写次数>"
  local -A pv=()
  if [[ -r "$sf" ]]; then
    local first=1 k rest
    while read -r k rest; do
      if (( first )); then prev_ts="$k"; first=0; continue; fi
      [[ -n "$k" ]] && pv[$k]="$rest"
    done < "$sf"
  fi

  if [[ "$prev_ts" =~ ^[0-9]+$ ]]; then
    dt=$(( now - prev_ts ))
    (( dt < 1 )) && dt=1
    for name in "${!cur[@]}"; do
      prev="${pv[$name]:-}"
      [[ -n "$prev" ]] || continue
      # shellcheck disable=SC2086
      set -- $prev
      local prs="$1" pws="$2" prio="$3" pwio="$4"
      # shellcheck disable=SC2086
      set -- ${cur[$name]}
      local crs="$1" cws="$2" crio="$3" cwio="$4"
      (( crs < prs || cws < pws )) && continue     # 计数器重置，这一轮跳过
      printf '%s %s %s %s\n' "$name" \
        $(( (crs - prs) * 512 / 1048576 / dt )) \
        $(( (cws - pws) * 512 / 1048576 / dt )) \
        $(( (crio - prio + cwio - pwio) / dt ))
    done | sort
  fi

  { printf '%s\n' "$now"
    for name in "${!cur[@]}"; do printf '%s %s\n' "$name" "${cur[$name]}"; done
  } > "$sf"
}

# ---------------------------------------------------------------- 杂项
# 秒 -> 人类可读
fmt_dur() {
  local s="$1"
  printf '%dh%02dm%02ds' $((s/3600)) $((s%3600/60)) $((s%60))
}

# 秒 -> HH:MM:SS（仪表盘上等宽好对齐，fmt_dur 那种变长的对不齐）
fmt_hms() {
  local s="${1:-0}"
  [[ "$s" =~ ^[0-9]+$ ]] || s=0
  printf '%02d:%02d:%02d' $((s/3600)) $((s%3600/60)) $((s%60))
}

# ================================================================
# 测试范围（单项专测）
# ================================================================
#
# 现场经常只想验一个部件（或者只想导一份配置清单），跑一遍全量既费时间又费电。
# 所以开机后先选**范围**，再选时长。范围写在 KLB_SCOPE 里，取值就下面这六个。
#
# ⚠️ **默认必须是 full。**这份 lib 会被脱机测试和老 run-dir 的工具直接 source，
#    不设默认值的话它们全都会在 `set -u` 下炸；而"没人选"的语义就是全量测试
#    （菜单超时也是回落到 full）。
: "${KLB_SCOPE:=full}"

# ---------------------------------------------------------------- 范围本身
# scope_valid <范围> —— 认不认识这个值
scope_valid() {
  case "${1:-}" in full|cpu|mem|gpu|disk|info) return 0 ;; *) return 1 ;; esac
}

# scope_tag <范围> -> 目录名/报告文件名的后缀
#
# ⚠️ **只能是 ASCII。**这个串会打在 Linux 文本控制台上（显示不了中文，
#    1.7.2 栽过一屏 ◆），还要当 exFAT 目录名和报告文件名。
#    中文范围名只出现在 HTML 报告里（那边没这个问题），由报告生成器自己映射。
scope_tag() {
  case "${1:-full}" in
    cpu)  printf 'CPU'  ;; mem)  printf 'MEM'  ;; gpu) printf 'GPU'  ;;
    disk) printf 'DISK' ;; info) printf 'INFO' ;; *)   printf 'Full' ;;
  esac
}

# scope_label <范围> -> 屏幕上那句话（纯 ASCII，同上）
scope_label() {
  case "${1:-full}" in
    cpu)  printf 'CPU ONLY'       ;; mem)  printf 'MEMORY ONLY' ;;
    gpu)  printf 'GPU ONLY'       ;; disk) printf 'DISK ONLY'   ;;
    info) printf 'INVENTORY ONLY' ;; *)    printf 'FULL BURN-IN' ;;
  esac
}

# ---------------------------------------------------------------- 范围 -> 跑不跑
#
# scope_runs <判定组> [范围] —— 返回 0 = 这一轮要跑；返回 1 = **整项不跑**
#
# ⚠️ "不跑"的意思是**连结论行都不产生**，不是"跑了再藏起来"。
#    后者白白浪费现场的时间，而且 tests/test-report-render.sh 里那条
#    "报告里的判定条数 = results.jsonl 条数 − 故意藏起来的" 会算不明白。
#
# 下面这张表就是这个功能的全部语义，改一格就是改一次产品行为，
# 对应的断言在 tests/test-hw-checks.sh 里逐格钉着。几条要记住的：
#
#   * **采集 / 平台核对 / 一致性核对 / 网卡** 在所有范围下都跑。它们合起来
#     几十秒，回答的是"这台机器装了什么、装得对不对"—— 那正是"仅导出报告"
#     这一档要的东西，也是任何一份报告的底座。
#   * **整机复查那四条**（dmesg / SEL / AER / BMC 传感器）在任何跑了压测的
#     范围里都要跑：它们查的是"这一轮机器整体有没有报错"，和压了哪个部件无关。
#     info 没压测，所以不跑。
#   * **verify_ecc 在 cpu 范围也跑**：CPU 满载会把内存也带起来，ECC 计数照样有意义。
#   * info 只采集已有的硬件状态，跳过网络自检、性能基准和加载态判定。
scope_runs() {
  local group="${1:-}" scope="${2:-${KLB_SCOPE:-full}}" allow=""
  case "$group" in
    inventory|platform|conform)      allow="full cpu mem gpu disk info" ;;
    nic)                             allow="full cpu mem gpu disk" ;;
    gpu_health)                      allow="full gpu" ;;
    bench_cpu)                       allow="full cpu" ;;
    bench_mem)                       allow="full mem" ;;
    bench_gpu)                       allow="full gpu" ;;
    bench_disk)                      allow="disk" ;;
    validate_cpu)                    allow="full cpu" ;;
    validate_gpu)                    allow="full gpu" ;;
    stress_cpu)                      allow="full cpu" ;;
    stress_mem)                      allow="full mem" ;;
    stress_gpu)                      allow="full gpu" ;;
    stress_disk)                     allow="disk" ;;
    verify_ecc)                      allow="full cpu mem" ;;
    verify_throttle)                 allow="full cpu" ;;
    verify_disk)                     allow="full disk" ;;
    verify_common)                   allow="full cpu mem gpu disk" ;;
    # ⚠️⚠️ **下面这两条是"整机部件的当前状态"，不是"这一轮出没出错"。**（1.10.1）
    #
    # 上面 verify_common 那四条（dmesg / SEL / AER / BMC 传感器里的 dmesg 类）
    # 判的是**差值**：压测前后比一比，这一轮机器有没有报错。差值和压了哪个
    # 部件无关，所以每个范围都跑，这没问题。
    #
    # 但这两条不是差值，是**绝对状态**：
    #   sensors_state  风扇转速 / 各路电压 / 电源有没有进电
    #   pcie_link      插槽上每张扩展卡的链路宽度和速率
    # 拿它们去染一份「内存专项测试」报告的结论，就是范围红线正着说的那件事：
    # 范围之外的部件**整项不跑、也不产生结论行**。1.10.0 现场那台 6530 的
    # 内存专项报告顶上挂着两条黄：一条是没插线的 PSU3，一条是没人碰过的
    # 显卡链路速率 —— 两条都和内存毫无关系，而客户看到的是"这台机器有两个问题"。
    #
    # ⚠️ 检出能力没有丢：风扇真停转 / 电源真掉电，BMC 会记一条 SEL 事件，
    #    而「BMC 事件日志复查」在**每一个范围**里都跑（verify_common）。
    #    这里去掉的是"再用绝对状态复述一遍"，不是唯一的那条检出路径。
    sensors_state)                   allow="full" ;;
    # 链路判定要有意义，前提是这一轮真把卡跑起来过（见 collect.sh 的
    # PCIE_LOADED_BDFS）。仅 full / gpu 有显卡加载阶段。
    pcie_link)                       allow="full gpu" ;;
    # 认不出来的组名一律跑。新加判定忘了登记的后果应该是"多跑一项"，
    # 不是"从报告里静悄悄消失"——后者没有任何人会发现。
    *)                               return 0 ;;
  esac
  [[ " $allow " == *" $scope "* ]]
}

# 这一轮到底压不压测。info 那一档整个 PHASE 3/5 都不进。
scope_has_stress() {
  local s="${1:-${KLB_SCOPE:-full}}"
  scope_runs stress_cpu "$s" || scope_runs stress_mem "$s" \
    || scope_runs stress_gpu "$s" || scope_runs stress_disk "$s"
}

# ---------------------------------------------------------------- 机器标识
# 报告文件名要一眼看得出是哪台机器，用 CPU 型号 + 内存容量。

# CPU 简称，例如 "Intel-Xeon-Gold-6430"、"AMD-EPYC-7763"
# 多路机器前面加路数："2x-Intel-Xeon-Gold-6430"
get_cpu_tag() {
  local model="" sockets=1
  if have dmidecode; then
    model="$(dmidecode -s processor-version 2>/dev/null | grep -v '^#' | head -1)"
    sockets="$(dmidecode -t 4 2>/dev/null | grep -c '^Processor Information')"
  fi
  [[ -n "$model" ]] || model="$(awk -F': ' '/^model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null)"
  [[ -n "$model" ]] || model="CPU"

  # 去掉商标符号和一堆没信息量的词
  model="${model//(R)/}"; model="${model//(TM)/}"; model="${model//(tm)/}"
  model="$(printf '%s' "$model" \
           | sed -E 's/@.*$//; s/\b(CPU|Processor|Genuine|Intel|AMD)?[[:space:]]*[0-9]+-Core\b//gI' \
           | sed -E 's/\bCPU\b//gI; s/\bProcessor\b//gI' \
           | sed -E 's/[[:space:]]+/ /g; s/^ +| +$//g')"
  # 文件名安全化
  model="$(printf '%s' "$model" | tr ' ' '-' | tr -cd 'A-Za-z0-9._-' | sed -E 's/-+/-/g; s/^-|-$//g')"
  [[ -n "$model" ]] || model="CPU"

  [[ "$sockets" =~ ^[0-9]+$ ]] || sockets=1
  if (( sockets > 1 )); then
    printf '%dx-%s' "$sockets" "${model:0:40}"
  else
    printf '%s' "${model:0:40}"
  fi
}

# 物理内存总量，单位 GB。
# 优先用 dmidecode 累加内存条容量（是整数，比如 512），
# /proc/meminfo 的 MemTotal 会被固件占掉一部分，算出来是 503 之类的难看数字。
get_mem_gb() {
  local gb=0
  if have dmidecode; then
    gb="$(dmidecode -t 17 2>/dev/null | awk '
      /^\tSize:/ {
        if ($2 ~ /^[0-9]+$/) {
          if ($3 == "GB") s += $2;
          else if ($3 == "MB") s += $2/1024;
          else if ($3 == "TB") s += $2*1024;
        }
      }
      END { printf "%d", s }')"
  fi
  if [[ ! "$gb" =~ ^[0-9]+$ ]] || (( gb == 0 )); then
    gb="$(awk '/MemTotal/{printf "%d", ($2/1048576)+0.5}' /proc/meminfo 2>/dev/null)"
  fi
  [[ "$gb" =~ ^[0-9]+$ ]] || gb=0
  printf '%dGB' "$gb"
}

# 报告文件/目录名：日期_时间_CPU_内存_范围
#   20260730_110512_2x-Intel-Xeon-Gold-6430_512GB_Full
#   20260730_110512_2x-Intel-Xeon-Gold-6430_512GB_CPU
#
# 范围后缀是**安全项**，不是装饰：一台只测了 CPU 的机器和一台全量测过的机器，
# 报告目录长得一模一样的话，半年后没人分得清哪份能当验收依据。
# 只能用 ASCII（这个串要当 exFAT 目录名，也会打在文本控制台上）。
#
# 同一分钟内连测两次时 factory-test.sh 会在**最末尾**再加 _01 _02，
# 所以完整形状是 <日期>_<时间>_<CPU>_<内存>_<范围>[_<序号>]。
get_machine_tag() {
  local stamp="${1:-$(date '+%Y%m%d_%H%M%S')}" scope="${2:-${KLB_SCOPE:-full}}"
  printf '%s_%s_%s_%s' "$stamp" "$(get_cpu_tag)" "$(get_mem_gb)" "$(scope_tag "$scope")"
}

# 取整机序列号：优先系统序列号，其次主板，再不行用 MAC
# BIOS 没填序列号时的各种写法。整机序列号命中就退到主板序列号，
# 主板也命中就退到网卡 MAC。
#
# ⚠️ **这份名单要和 report/generate_report.py 的 BOGUS 一致。**两边不一致的
# 后果是现成的：海光 H210-G30 那台 DMI 里写的是 `Serial Number: N/A`，
# 这边不认、Python 那边认，于是报告抬头「整机序列号 NA」、报告目录也叫 NA，
# 而它主板序列号 24003702CHK04234 是真的、就在同一份 DMI 里。
_serial_is_bogus() {
  local s; s="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"
  case "$s" in
    ""|"to be filled by o.e.m."|"not specified"|"default string"|"none" \
      |"unknown"|"n/a"|"na"|"o.e.m."|"empty"|"not present"|"0123456789" \
      |"no dimm"|"system manufacturer"|"system product name" \
      |"system serial number"|"<bad index>"|"<out of spec>"|"-"|"--" \
      |"tbd by oem"|"not applicable"|"/psn/") return 0 ;;
  esac
  # "To be filled by O.E.M." 各家大小写和尾巴都不一样，前缀再兜一道
  # BIOS/FRU 常用全标点占位；两边相同不代表读到了有效序列号。
  [[ "$s" =~ ^[._[:space:]-]+$ ]] && return 0
  # 字段名本身被当成值填进来：`Type2 - Board Serial Number`、`Chassis Serial Number`
  [[ "$s" == *"serial number"* ]] && return 0
  [[ "$s" == "to be filled"* ]]
}

# 整机/主板序列号专用的第二道：`123456789`、`0123456789ABCDEF` 这类顺数串。
# 真机上见过多台不同机器都写 `123456789`，报告目录和日志归档就按它把
# 几台机器并成了一台。
#
# ⚠️ **不并进 _serial_is_bogus。**那份名单还管内存条序列号去重
#    （memcheck.sh 的 mem_sn_valid_pairs）：一批假条子全写 `12345678`，
#    在那边是"序列号重复 -> FAIL"的铁证，当成占位符滤掉就只剩"读不出来"。
_serial_is_sequential() {
  local s run="0123456789abcdefghijklmnopqrstuvwxyz"
  s="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"
  (( ${#s} >= 6 )) || return 1
  [[ "$run" == "$s"* || "${run:1}" == "$s"* ]]
}

_machine_serial_is_bogus() { _serial_is_bogus "${1:-}" || _serial_is_sequential "${1:-}"; }

get_serial() {
  local s=""
  if have dmidecode; then
    s="$(dmidecode -s system-serial-number 2>/dev/null | grep -v '^#' | head -1)"
    if _machine_serial_is_bogus "$s"; then
      s="$(dmidecode -s baseboard-serial-number 2>/dev/null | grep -v '^#' | head -1)"
    fi
  fi
  if _machine_serial_is_bogus "$s" && [[ -s "${RAW_DIR:-}/ipmi-fru.txt" ]]; then
    s="$(fru_serial "$RAW_DIR/ipmi-fru.txt" product)"
  fi
  if _machine_serial_is_bogus "$s"; then
    local mac
    mac="$(cat /sys/class/net/*/address 2>/dev/null | grep -v '00:00:00:00:00:00' | head -1 | tr -d ':')"
    s="UNKNOWN-${mac: -6}"
  fi
  # 文件名安全化
  printf '%s' "$s" | tr -cd 'A-Za-z0-9._-' | cut -c1-40
}

# One stable UUID per run. RTC only determines display and folder names.
run_identity() {
  CLIENT_RUN_ID="$(cat /proc/sys/kernel/random/uuid)" || return 1
  CLOCK_SUSPECT=0
  CLOCK_QUALITY=rtc
  [[ "${CLOCK_SYNCED:-0}" == 1 ]] && CLOCK_QUALITY=synced
  local epoch built
  epoch="$(date +%s)"
  built="$(date -d "${BUILD_DATE:-2024-01-01}" +%s)" || return 1
  if (( epoch < built )); then
    CLOCK_SUSPECT=1
    CLOCK_QUALITY=invalid
    RUN_STAMP="undated_${CLIENT_RUN_ID}"
  else
    RUN_STAMP="$(date '+%Y%m%d_%H%M%S')"
  fi
}

run_state() { python3 -I "${KLB_ROOT}/lib/run_state.py" "$1" "$RUN_DIR" "${@:2}" 2>>"$MAIN_LOG"; }

run_begin() {
  run_state init "$CLIENT_RUN_ID" "${KLBURN_EDITION:-full}" "$1" "$CLOCK_QUALITY" "${PLATFORM_BUILD_ID:-}" "$$" || return 1
  python3 -I "$KLB_ROOT/lib/run_state.py" watch "$RUN_DIR" 2>>"$MAIN_LOG" &
  STATE_PID=$!
  if [[ "${KLBURN_EDITION:-full}" == mem ]]; then start_live_upload; fi
}

start_live_upload() {
  if [[ -n "${PLATFORM_LEASE_IFACE:-}" && -z "${LIVE_UPLOAD_PID:-}" && -f "$PLATFORM_UPLOAD_CONF" ]]; then
    python3 -I "$KLB_ROOT/lib/platform_upload.py" --live --config "$PLATFORM_UPLOAD_CONF" \
      --run-dir "$RUN_DIR" --version "${KLBURN_VERSION:-}" >>"$MAIN_LOG" 2>&1 &
    LIVE_UPLOAD_PID=$!
  fi
}

run_stop_workers() {
  local pid pids=("${LIVE_UPLOAD_PID:-}" "${BMC_SAMPLER_PID:-}")
  if [[ "${1:-}" != telemetry ]]; then
    pids+=("${STATE_PID:-}")
    STATE_PID=""
  fi
  for pid in "${pids[@]}"; do
    [[ -n "$pid" ]] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  LIVE_UPLOAD_PID=""; BMC_SAMPLER_PID=""
  if [[ -n "${PLATFORM_LEASE_IFACE:-}" ]]; then
    net_release "$PLATFORM_LEASE_IFACE"
    PLATFORM_LEASE_IFACE=""
  fi
}

report_saved_line() {
  local formats=HTML
  [[ -s "$1" ]] || return 0
  [[ ! -s "${1%.html}.pdf" ]] || formats="HTML / PDF"
  if [[ "${KLBURN_LANG:-en}" == zh && "${KLB_DISK_CJK:-0}" == 1 ]]; then
    printf '  检测报告（%s）已保存\n' "$formats"
  else
    printf '  Test report (%s) saved\n' "$formats"
  fi
}

# ---------------------------------------------------------------- 掐掉别的写入源
# fbterm 子进程及菜单 exec 重跑都沿用底层 VT 静音前的级别。
console_quiet_on() {
  [[ -z "${KLB_FB_PRINTK:-}" ]] || return 0
  [[ -r /proc/sys/kernel/printk ]] || return 0
  KLB_FB_PRINTK="$(awk '{print $1}' /proc/sys/kernel/printk 2>/dev/null)"
  [[ "$KLB_FB_PRINTK" =~ ^[0-9]+$ ]] || { unset KLB_FB_PRINTK; return 0; }
  export KLB_FB_PRINTK
  dmesg -n 1 >/dev/null 2>&1 || true
}
console_quiet_off() {
  [[ -n "${KLB_FB_PRINTK:-}" ]] || return 0
  dmesg -n "$KLB_FB_PRINTK" >/dev/null 2>&1 || true
  unset KLB_FB_PRINTK
}

# FbTerm 1.7 sets TERM=linux; mark only the child it starts on its own PTY.
# DejaVu supplies Latin and box drawing, Noto supplies double-cell Chinese.
fbterm_configure() {
  local size="${KLB_FB_SIZE:-}" px=15 width=9 height=18 x
  if [[ -z "$size" && -r /sys/class/graphics/fb0/virtual_size ]]; then
    size="$(</sys/class/graphics/fb0/virtual_size)"
  fi
  if [[ "$size" =~ ^([0-9]{1,6})[,x]([0-9]{1,6})$ ]] && (( 10#${BASH_REMATCH[2]} > 0 )); then
    x=$((10#${BASH_REMATCH[1]}))
    if (( x > 2048 )); then px=28; width=17; height=34
    elif (( x > 1600 )); then px=22; width=13; height=26
    elif (( x > 1024 )); then px=18; width=11; height=22
    fi
  fi
  KLB_FBTERM_CMD=(fbterm '--font-names=DejaVu Sans Mono,Noto Sans Mono CJK SC'
    "--font-size=$px" "--font-width=$width" "--font-height=$height" --color-background=0
    -- /usr/bin/env TERM=fbterm KLBURN_FBTERM=1)
}

run_console() {
  local entry="$1" terminal marker requested="${KLBURN_LANG:-en}" active=""
  if [[ -n "${KLB_FB_MARKER:-}" ]]; then
    : > "$KLB_FB_MARKER" || exit 1
    export KLBURN_LANG=zh KLB_DISK_CJK=1 LC_ALL=C.UTF-8
    return
  fi
  export KLBURN_LANG=en KLB_DISK_CJK=0
  [[ -r /sys/class/tty/console/active ]] && active="$(</sys/class/tty/console/active)"
  case " $active " in *" ttyS"*|*" ttyAMA"*|*" hvc"*|*" ttyUSB"*) return 0 ;; esac
  [[ "$requested" == zh && "${TERM:-}" == linux && -c /dev/fb0 && -t 0 && -t 1 ]] || return 0
  terminal="$(tty)"
  [[ "$terminal" =~ ^/dev/tty[0-9]+$ ]] && command -v fbterm >/dev/null || return 0
  marker="$(mktemp -d /tmp/klburn-vt.XXXXXX)" || return 0
  console_quiet_on
  printf '\033[2J\033[3J\033[H'
  # FbTerm hides the kernel cursor by writing to stdin. A fresh O_RDWR open
  # also keeps its O_NONBLOCK changes off the parent console.
  local rc=0
  fbterm_configure
  KLB_FB_MARKER="$marker/started" KLBURN_FBTERM_VT="$terminal" LC_ALL=C.UTF-8 \
    "${KLB_FBTERM_CMD[@]}" /bin/bash "$entry" <> /proc/self/fd/0 || rc=$?
  if [[ -e "$marker/started" ]]; then
    rm "$marker/started"; rmdir "$marker"; exit "$rc"
  fi
  rmdir "$marker"
}
