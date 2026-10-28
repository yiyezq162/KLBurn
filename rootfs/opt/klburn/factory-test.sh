#!/usr/bin/env bash
#
# KLBurn 出厂老化测试主流程
# 由 klburn.service 在 tty1 上自动拉起。
#
# 故意不用 set -e：单项测试失败必须继续往下跑并落进报告，
# 不能因为一条命令返回非零就整个中断，那样现场什么报告都拿不到。
#
set -uo pipefail

export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/opt/klburn/tools"
export LC_ALL=C

KLB_ROOT="/opt/klburn"

# shellcheck source=lib/core.sh
source "$KLB_ROOT/lib/core.sh"
[[ -f "$KLB_ROOT/klburn.conf" ]] && source "$KLB_ROOT/klburn.conf"
source "$KLB_ROOT/lib/ui.sh"
source "$KLB_ROOT/lib/storage.sh"
source "$KLB_ROOT/lib/collect.sh"
source "$KLB_ROOT/lib/network.sh"
source "$KLB_ROOT/lib/gpu.sh"
source "$KLB_ROOT/lib/conformance.sh"
source "$KLB_ROOT/lib/bench.sh"
source "$KLB_ROOT/lib/validate.sh"
source "$KLB_ROOT/lib/stress.sh"
source "$KLB_ROOT/lib/verify.sh"

# ---------------------------------------------------------------- 初始化
# 长测两小时，别让屏幕休眠导致现场看不到进度
setterm -blank 0 -powersave off 2>/dev/null || true
setterm -cursor on 2>/dev/null || true

DISK_SKIP_REASON=""
IPMI_OK=0
DISK_CAND=(); DISK_INFO=(); DISK_EXCLUDED=(); DISK_SMART=()
BURN_PIDS=()

cleanup() {
  monitor_stop 2>/dev/null || true
  gpu_monitor_stop 2>/dev/null || true
  turbostat_stop 2>/dev/null || true
  pcie_link_monitor_stop 2>/dev/null || true
  # 异常退出时也要把内核消息放回控制台，否则收尾菜单那个 shell 是"聋"的
  console_quiet_off 2>/dev/null || true
  # CPU/内存/GPU 压测现在是并发子 shell（见下面的 BURN_PIDS），
  # 异常退出时把它们也收一遍，避免留下孤儿压测进程。
  #
  # 必须先 pkill -P 再 kill：真正干活的进程（stress-ng、stressapptest、gpu_burn）
  # 和采样器都是这些子 shell 的**子进程**，也就是本进程的孙进程。
  # 只 kill 子 shell 的话，孙进程会被 init 收养后继续跑 —— 采样器会一直每 5 秒
  # 往那个已经收尾了的 sys_metrics.csv 里追加，把一份已完成的报告数据搞脏。
  local p
  for p in "${BURN_PIDS[@]:-}"; do
    [[ -n "$p" ]] || continue
    pkill -P "$p" 2>/dev/null || true
    kill "$p"     2>/dev/null || true
  done
}
trap cleanup EXIT

banner
info "KLBurn v${KLBURN_VERSION:-?} (git ${GIT_COMMIT:-unknown})  built ${BUILD_DATE:-?}  base ${BASE_OS:-?}"
info "Kernel: $(uname -r)"

# ---------------------------------------------------------------- 报告落盘位置
section "STEP 1  LOCATE REPORT STORAGE"
if mount_data_partition; then
  :
else
  printf '\n'
  printf '%s' "$C_YEL$C_BLD"
  cat <<'EOF'
  ##############################################################
  #  WARNING: NO USB DATA PARTITION FOUND                      #
  #                                                            #
  #  The report will be written to /tmp only, and WILL BE LOST #
  #  when this machine powers off.                             #
  #                                                            #
  #  Expected: a second partition on the KLBurn USB stick,     #
  #            formatted exFAT, volume label  KLBURN           #
  #                                                            #
  #  To check from another console (Alt+F2, root, no password):#
  #      lsblk -o NAME,SIZE,FSTYPE,LABEL                       #
  #      blkid                                                 #
  #                                                            #
  #  You can still run the test - copy /tmp/klburn-out         #
  #  off the machine before powering down.                     #
  ##############################################################
EOF
  printf '%s\n' "$C_RST"
  sleep 8
fi

# ---------------------------------------------------------------- 联网校时
# 必须在算 RUN_STAMP 之前做：长期存放的机器常见纽扣电池没电，BIOS RTC 回退到
# 乱七八糟的日期，等目录名、meta.json 时间戳都写死了才发现就晚了。
# 连不上网（现场大多数情况本来就是离线的）就放弃，继续用现有 RTC 时间。
section "NETWORK TIME SYNC (best-effort)"
CLOCK_SYNCED=1
try_sync_clock_via_network || CLOCK_SYNCED=0

# ---------------------------------------------------------------- 选测试范围
# 全量 / 只测 CPU / 只测内存 / 只测显卡 / 只测硬盘 / 仅导出报告。
#
# ⚠️ **必须排在建立运行目录之前**：范围要进目录名和报告文件名
# （见 core.sh 的 get_machine_tag），而目录一旦建好就没法回头改了。
# 时长菜单排在它后面 —— 先决定"测什么"，再决定"测多久"。
select_scope

# ---------------------------------------------------------------- 建立本次运行目录
SERIAL="$(get_serial)"
RUN_STAMP="$(date '+%Y%m%d_%H%M%S')"
# 文件名格式：日期_时间_CPU_内存_范围，例如
#   20260730_110512_2x-Intel-Xeon-Gold-6430_512GB_Full
#   20260730_110512_2x-Intel-Xeon-Gold-6430_512GB_CPU
MACHINE_TAG="$(get_machine_tag "$RUN_STAMP" "$KLB_SCOPE")"
# 报告和原始数据全部放进同一个以 MACHINE_TAG 命名的文件夹里，
# out\ 根目录下不再直接堆 .html 文件——U 盘反复插不同机器测下来，
# 历史记录一多，散落的文件会很难找。

# 目录重名要避开，不能直接覆盖。
#
# 现场实证：那台机器纽扣电池没电，RTC 每次开机都回退到**完全相同**的时间点，
# 连测两次得到的 MACHINE_TAG 一模一样（20251126_021640_...），
# 第二次直接把第一次的报告和原始数据整个盖掉了 —— 对比两次结果时才发现少了一份。
# 时间戳不可靠的机器上这不是小概率事件，是必然。
RUN_DIR="$RESULT_ROOT/$MACHINE_TAG"
if [[ -e "$RUN_DIR" ]]; then
  dup=2
  while [[ -e "${RUN_DIR}_$(printf '%02d' "$dup")" ]] && (( dup < 100 )); do
    dup=$(( dup + 1 ))
  done
  MACHINE_TAG="${MACHINE_TAG}_$(printf '%02d' "$dup")"
  RUN_DIR="$RESULT_ROOT/$MACHINE_TAG"
  warn "A run folder with the same name already exists (RTC time may be stuck)."
  warn "Using $MACHINE_TAG instead - the previous run is NOT overwritten."
fi
RAW_DIR="$RUN_DIR/raw"
REPORT_HTML="$RUN_DIR/${MACHINE_TAG}.html"
mkdir -p "$RAW_DIR"
log_attach "$RUN_DIR/klburn.log"

# 校时那一步跑在 RUN_DIR 建立之前，日志只能先落 /tmp，现在搬进来存证。
# 以后再遇到"时间不对"，报告里直接就有 chronyd 的原话，不用靠猜。
if [[ -f /tmp/klburn-clocksync.log ]]; then
  mv /tmp/klburn-clocksync.log "$RAW_DIR/clock-sync.log" 2>/dev/null || true
fi

info "Serial      : $SERIAL"
info "Machine     : $MACHINE_TAG"
info "Scope       : $(scope_label "$KLB_SCOPE")"
info "Report      : $REPORT_HTML"
[[ -n "${PLATFORM_BUILD_ID:-}" ]] && \
  info "Platform    : private build ${PLATFORM_BUILD_ID:0:8} - this run's logs are uploaded at the end"
if [[ "${DATA_OK:-0}" != "1" ]]; then
  warn "Report will NOT survive power-off (no USB data partition)."
fi

# 时钟没网络对时，写进报告让人知道时间可能不准。
#
# 只判"年份早于 2024"抓不到实际遇到的情况：现场机器 RTC 停在 2025-11，
# 而这张介质是 2026-07 构建的，报告抬头就写了个八个月前的日期，一眼就看出不对。
# 测试时间比介质的构建时间还早，一定是 RTC 不准 —— 这条判据比写死年份可靠。
CLOCK_SUSPECT=0
if [[ "$(date +%Y)" -lt 2024 ]]; then
  CLOCK_SUSPECT=1
  warn "System clock looks wrong ($(date)). Report timestamps may be off."
else
  build_epoch="$(date -d "${BUILD_DATE:-}" +%s 2>/dev/null || true)"
  if [[ "$build_epoch" =~ ^[0-9]+$ ]] && (( $(date +%s) < build_epoch )); then
    CLOCK_SUSPECT=1
    warn "System clock ($(date '+%F %T')) is EARLIER than this media's build date (${BUILD_DATE})."
    warn "Fix the date/time in BIOS - report timestamps will be wrong."
  fi
fi

# ---------------------------------------------------------------- 枚举硬盘
# ⚠️ **排在选时长之前**（1.10.1）。它本身只读 lsblk、几百毫秒，挪上来是为了
#    下面那道硬盘专测的确认屏 —— 那一屏要把候选盘逐块列出来给人看。
scan_disks

# ---------------------------------------------------------------- 硬盘专测：先确认再问时长
#
# ⚠️⚠️ **选了「硬盘专测」，就在这里当场把擦盘确认问掉。**（1.10.1）
#
# 1.10.0 之前这道确认统一排在采集之后（配置核对屏后面），带 120 秒倒计时、
# 超时按"跳过"处理。全量档里那样是对的：硬盘压测在全量档里是**可选项**，
# 无人值守时跳过它、把别的照跑完，正是这张盘该有的行为。
#
# 但同一套逻辑套到**硬盘专测**上就荒唐了 —— 1.10.0 现场那一轮的报告里写着：
#     硬盘压力测试  SKIP  等待 120s 无人确认，按默认跳过（硬盘信息已采集）
# 操作员明明选的是「[5] DISK ONLY」，站在机器前面等了两分钟，最后得到一份
# **一项硬盘压测都没跑**的硬盘专测报告。这一轮的全部意义就是那一项。
#
# 所以硬盘专测这一路改成：
#   1. 选完范围**立刻**问，不用先等采集跑完（现场人就在跟前，这时候问最省事）
#   2. 两道确认都过 -> 接着问时长，正常往下走
#   3. 没确认（打错 / 直接回车 / 超时）-> **这一轮作废**，走 FAIL 收尾，
#      屏幕上说清楚为什么，然后由收尾菜单给关机 / 重测
#
# ⚠️ 第 3 条判 FAIL 的含义是「**这一轮作废**」，不是「这台机器坏了」——
#    和上面「选了显卡专测却没有显卡」走的是同一套语义，报告里一个字都不会
#    往硬件头上扣。倒计时仍然留着：这张盘的硬约束是"绝不能停在一个等按键的
#    屏上"（§11），只是超时的去向从"悄悄跳过继续跑"变成了"作废并说明"。
# 两处确认用同一个秒数，抽成常量不是为了好看：`confirm_disk_write 120` 这行
# 文本在两处一模一样，而 tests/mutate.sh 的锚点是**整行子串匹配** ——
# 一模一样的两行会让"往硬盘专测这一路塞一个绕过"的变异根本施加不上，
# 于是那条守卫看起来绿着、其实一次都没跑过（§11-13 那种空转）。
DISK_CONFIRM_SECS=120

DISK_CONFIRMED=0
DISK_SCOPE_DECLINED=0
if [[ "$KLB_SCOPE" == "disk" ]] && (( ${#DISK_CAND[@]} > 0 )); then
  if confirm_disk_write "$DISK_CONFIRM_SECS"; then
    DISK_CONFIRMED=1
  else
    DISK_SCOPE_DECLINED=1
  fi
fi

# ---------------------------------------------------------------- 选时长
# 「仅导出报告」那一档没有时长可选 —— 一个部件都不压，问"压多久"是句废话。
# 硬盘专测没确认擦盘的那一轮同理：什么都不会跑，没有时长可选。
if scope_has_stress && (( DISK_SCOPE_DECLINED == 0 )); then
  select_duration
else
  DURATION_PROFILE="INVENTORY"
  DURATION_SECONDS=0
fi

# ---------------------------------------------------------------- 采集
collect_all
# 配置一致性核对：读的全是 collect_all 已经落盘的文件，自己不跑耗时命令，
# 所以紧跟在它后面。放在配置核对面板**之前** —— 现场那一屏就能看到
# "内存混插了""序列号对不上"，不用等三十分钟压测跑完。
conformance_all

# ---------------------------------------------------------------- 范围里的部件不在这台机器上
#
# 选了「显卡专项测试」，插的却是一台没有独立显卡的机器 —— 现场手滑或者拿错
# 机器都会这样。**这一轮一项测试都跑不成，所以直接跳出，不要再往下走。**
#
# ⚠️⚠️ 这里判 FAIL，而 FAIL 的含义是**「这一轮作废」，不是「这台机器坏了」**。
#
# 两件事必须分清楚，否则就撞上一号红线（能力缺失 ≠ 硬件故障）：
#   - 没装显卡的机器**本身没有任何毛病**，报告里绝不能写"不建议出货"
#   - 但它也绝不能打绿色 PASS —— 1.9.6 之前就是这样：一台什么都没测的机器
#     拿到一份绿字报告，下面还写着"本轮只对显卡做了压力测试与专项诊断"，
#     而它根本没做。**把"没测"包装成"通过"，比不做这个功能还糟。**
#
# 所以走的是仓库里已有的那套「本轮无效」语义（和"一条判定都没有"同一类）：
# 大红 FAIL + 屏幕红字 + 报告里写明"选错范围或选错机器，本轮未执行"，
# 一个字都不往硬件头上扣。
# ⚠️ **只管显卡和硬盘这两档。** CPU 和内存不需要：没有这两样机器根本开不了机，
#    "选了 CPU 专测却没有 CPU"这件事不存在。
SCOPE_ABORT=0
if [[ "$KLB_SCOPE" == "gpu" ]] && (( GPU_USABLE == 0 )); then
  SCOPE_ABORT=1
  result_add "scope_target_missing" "本轮测试未执行" "$ST_FAIL" \
    "本轮选择的是显卡专项测试，但本机未检测到可用的独立显卡，测试**未执行**。\
这不是硬件故障 —— 请确认是不是选错了测试范围、或者测错了机器，重新测试后以新报告为准。" ""
  printf '\n'
  printf '%s' "$C_RED$C_BLD"
  cat <<'EOF'
  ##############################################################
  #  NO GPU FOUND - GPU-ONLY TEST CANNOT RUN                   #
  #                                                            #
  #  You picked  [4] GPU ONLY , but this machine has no        #
  #  usable discrete graphics card. Nothing can be tested.     #
  #                                                            #
  #  The run STOPS here and is marked FAIL.                    #
  #  This does NOT mean the hardware is faulty - it means      #
  #  the wrong scope (or the wrong machine) was picked.        #
  #                                                            #
  #  Re-run and pick  [1] FULL BURN-IN  for a normal test.     #
  ##############################################################
EOF
  printf '%s\n' "$C_RST"
  warn "GPU-only scope on a machine with no usable GPU - skipping all test phases."
  sleep 5

elif [[ "$KLB_SCOPE" == "disk" ]] && (( DISK_SCOPE_DECLINED == 1 )); then
  # 选了硬盘专测，但擦盘确认没过（打错 / 直接回车 / 超时）。
  # 这一轮**一项硬盘压测都不会跑**，而那是这一轮的全部意义 —— 直接跳出。
  SCOPE_ABORT=1
  result_add "scope_target_missing" "本轮测试未执行" "$ST_FAIL" \
    "本轮选择的是硬盘专项测试，但现场未确认「允许向硬盘写入数据」这一步，测试**未执行**。\
硬盘压力测试会向裸设备写入数据、覆盖盘上原有内容，因此必须现场逐字确认才会开始。\
这不是硬件故障 —— 需要测硬盘请重新测试并在确认屏输入 y 或 yes；\
只想留存硬盘信息与 SMART 状态、不做破坏性写入，请选择「仅导出报告」。" ""
  printf '\n'
  printf '%s' "$C_RED$C_BLD"
  cat <<'EOF'
  ##############################################################
  #  DISK WRITE NOT CONFIRMED - DISK-ONLY TEST CANNOT RUN      #
  #                                                            #
  #  You picked  [5] DISK ONLY , but the destructive-write     #
  #  confirmation was not given, so there is nothing to run.   #
  #                                                            #
  #  The run STOPS here and is marked FAIL.                    #
  #  This does NOT mean the hardware is faulty - it means      #
  #  the disk write was (deliberately or not) declined.        #
  #                                                            #
  #  To test disks : re-run, pick [5], then type y or yes.     #
  #  To only record disk info and SMART, with NO writing at    #
  #  all, re-run and pick  [6] INVENTORY ONLY .                #
  ##############################################################
EOF
  printf '%s\n' "$C_RST"
  warn "Disk-only scope without write confirmation - skipping all test phases."
  sleep 5

elif [[ "$KLB_SCOPE" == "disk" ]] && (( ${#DISK_CAND[@]} == 0 )); then
  SCOPE_ABORT=1
  # 两种情况都会走到这儿，文案要把两种都说到：真的没装硬盘，
  # 或者盘都在使用中（被挂载 / 是启动 U 盘自己）因而不参与破坏性测试。
  result_add "scope_target_missing" "本轮测试未执行" "$ST_FAIL" \
    "本轮选择的是硬盘专项测试，但本机未发现可测试的硬盘，测试**未执行**\
（本机未安装硬盘，或者盘都在使用中、不参与破坏性测试）。\
这不是硬件故障 —— 请确认是不是选错了测试范围、或者测错了机器，重新测试后以新报告为准。" ""
  printf '\n'
  printf '%s' "$C_RED$C_BLD"
  cat <<'EOF'
  ##############################################################
  #  NO TESTABLE DISK - DISK-ONLY TEST CANNOT RUN              #
  #                                                            #
  #  You picked  [5] DISK ONLY , but this machine has no       #
  #  testable disk: either none is installed, or every disk    #
  #  is in use (mounted, or the KLBurn USB stick itself).      #
  #                                                            #
  #  The run STOPS here and is marked FAIL.                    #
  #  This does NOT mean the hardware is faulty - it means      #
  #  the wrong scope (or the wrong machine) was picked.        #
  #                                                            #
  #  Re-run and pick  [1] FULL BURN-IN  for a normal test.     #
  ##############################################################
EOF
  printf '%s\n' "$C_RST"
  warn "Disk-only scope with no testable disk - skipping all test phases."
  sleep 5
fi

# ---------------------------------------------------------------- 配置核对
# 采集完、压测开始前，先让现场把"这台机器到底装了什么"过一遍。
#
# 以前这些只有出报告才看得到 —— 少一条内存、少一张网卡、少一块盘，
# 要等三十分钟压测跑完才发现，白等一轮。
#
# 60 秒倒计时、按任意键立即继续、超时自动继续。**绝不能卡住流程**：
# 现场最怕的就是插上去没反应，那会让人直接断电重来。
#
# 范围里的部件压根不在这台机器上时跳过这一屏：上面那块红字已经把话说完了，
# 再让人对着一个 60 秒的面板等下去，和"直接跳出"是相反的。
# 这台机器装了什么，报告的「一、硬件清单」里一个字都不少。
if (( SCOPE_ABORT == 0 )); then
  config_review 60
fi

# ---------------------------------------------------------------- 破坏性写确认
#
# ⚠️⚠️ **硬盘专测那一路，这道确认一个字都不许省。**
#
# `KLB_SCOPE=disk` 的意思是"这一轮要测硬盘"，**不是**"操作员已经同意擦盘"。
# 往裸设备写数据会毁掉盘上原有内容，而 confirm_disk_write 是唯一的闸门 ——
# 范围只决定这道闸门会不会被问到，绝不决定它开不开。
# 现场不确认就只测读带宽（bench_disk_bw 是 rw=read + direct=1，一个字节都不写）。
#
# 反过来，不测硬盘的那几个范围里**不问**：那一屏是个 120 秒的输入框，
# 问一个这轮根本不会执行的破坏性操作，只会让现场白等、白紧张一次。
#
# ⚠️ **硬盘专测那一路已经在选完范围时问过了**（见上面「硬盘专测：先确认再问
#    时长」那一段），这里不再问第二遍 —— 同一件事问两遍，现场只会以为
#    第一次没生效。全量档仍然在这里问：那一档硬盘压测是可选项，
#    等采集和配置核对都过完再问，是为了让人先看到这台机器上有哪些盘。
if scope_runs stress_disk && (( SCOPE_ABORT == 0 )) && [[ "$KLB_SCOPE" != "disk" ]]; then
  if (( ${#DISK_CAND[@]} > 0 )); then
    if confirm_disk_write 120; then
      DISK_CONFIRMED=1
    fi
  else
    DISK_SKIP_REASON="未发现可进行读写压力测试的本机硬盘（系统正在使用的磁盘不参与破坏性测试）"
  fi
elif [[ "$KLB_SCOPE" == "disk" ]] && (( ${#DISK_CAND[@]} == 0 )); then
  DISK_SKIP_REASON="未发现可进行读写压力测试的本机硬盘（系统正在使用的磁盘不参与破坏性测试）"
fi

# ---------------------------------------------------------------- 时间分配
# CPU / 内存 / GPU 并发跑，各自独立压满对应子系统，互不抢这段时间——
# 三者都直接拿满用户选的总时长，不再按比例切开揉碎。以前"10 分钟"里 CPU
# 只分到 5 分钟，名不副实；并发之后选多长就该测多长。
#
# 硬盘单独测：fio 裸盘读写要是跟 CPU/内存满载凑在一起，出来的带宽/IOPS
# 数字会被 CPU 争用扭曲，没有参考价值，所以不拿来并发。它单独占一段时间，
# 跑在并发阶段结束之后，不从 CPU/内存/GPU 那份时间里扣。
#
# 单项专测时上面那段"并发"只剩一项，选多长就是那一项测多长。
# 硬盘专测是唯一一个换算法的：它拿**全部**时长，不是全量档里那 30%
# —— 那 30% 是"顺带也压一下盘"的量，专门来测盘的时候按它跑就是名不副实。
gpu_will_run=0
if scope_runs stress_gpu && (( GPU_USABLE > 0 )) && [[ -x "$KLB_TOOLS/gpu_burn" ]]; then
  gpu_will_run=1
fi

CPU_SECS=0; MEM_SECS=0; GPU_SECS=0; DSK_SECS=0
scope_runs stress_cpu && CPU_SECS=$DURATION_SECONDS
scope_runs stress_mem && MEM_SECS=$DURATION_SECONDS
(( gpu_will_run )) && GPU_SECS=$DURATION_SECONDS
if (( DISK_CONFIRMED == 1 )); then
  if [[ "$KLB_SCOPE" == "disk" ]]; then
    DSK_SECS=$DURATION_SECONDS
  else
    DSK_SECS=$(( DURATION_SECONDS * 30 / 100 ))
  fi
fi

TEST_START_TS="$(date '+%Y-%m-%d %H:%M:%S')"
TEST_START_EPOCH="$(date +%s)"

# 时间预算在这里就定下来并打出来。
#
# ⚠️ **这一行必须排在性能基准之前。**它是"这一轮打算怎么跑"的声明，
# 不是某个阶段的结果 —— 现场操作员一进来就该看到，而不是等基准跑完几分钟
# 才知道压测要多久。1.9.0 一度把它放在 bench 之后，于是
# tests/e2e-qemu.sh 用它当锚点判档位时永远等超时（那边等 420 秒，
# 而基准阶段本身就可能跑更久）。
#
# 标签按**这一轮真的会压的东西**拼，别写死 "CPU + MEMORY"：只测显卡的那一轮
# 屏幕上挂着 "BURN-IN CPU + MEMORY"，现场看到的就是一句假话。
# 全都不压时（硬盘专测 / 仅导出报告）它是空串，下面整个并发阶段跳过。
burn_label=""
burn_n=0
scope_runs stress_cpu && { burn_label="CPU";                              burn_n=$(( burn_n + 1 )); }
scope_runs stress_mem && { burn_label="${burn_label:+$burn_label + }MEMORY"; burn_n=$(( burn_n + 1 )); }
(( gpu_will_run ))    && { burn_label="${burn_label:+$burn_label + }GPU";    burn_n=$(( burn_n + 1 )); }

# "concurrently" 这个词只在真的有两项以上并发时才写。
#
# ⚠️ 它同时是 tests/e2e-qemu.sh 的**判档锚点**（那边 grep 的是完整定长串
#    "concurrently for 0h10m00s"，因为查的是 2.5GB 磁盘镜像、-oE 会截断）。
#    单项专测里没有"并发"这回事，所以那一支不带这个词；e2e 的完整档跑的是
#    全量范围，锚点不受影响。改这一行之前先看 e2e 那段注释。
burn_conc=""
(( burn_n > 1 )) && burn_conc=" concurrently"

if [[ -n "$burn_label" ]]; then
  info "Time budget: ${burn_label}${burn_conc} for $(fmt_dur "$DURATION_SECONDS")$(
    (( DISK_CONFIRMED == 1 )) && printf '; DISK separately for %s' "$(fmt_dur "$DSK_SECS")")"
elif (( DISK_CONFIRMED == 1 )); then
  info "Time budget: DISK for $(fmt_dur "$DSK_SECS")"
else
  info "Time budget: no burn-in this run (scope: $(scope_label "$KLB_SCOPE"))"
fi

# ---------------------------------------------------------------- 性能基准
# **必须排在老化压测之前。**基准量的是"这台机器跑得有多快"，要在机器空闲时测；
# 和满载压测同时跑出来的带宽/算力数字没有任何参考价值（见 lib/bench.sh 顶部）。
#
# 盘里没放对应的基准程序时，每一项都干净地判 SKIP，整段几秒钟就过去了 ——
# 所以不需要额外的开关，也不影响不做性能核对的那些机器。
BENCH_SECS=0
if (( SCOPE_ABORT == 0 )); then
  # PCIe 链路全程复读从这儿开始起 —— 它要盖住**所有会给设备加载的阶段**
  # （基准、专项验证、压测），空闲降速的卡才有机会被读到回满的那一刻。
  # 详见 lib/collect.sh 里 pcie_link_monitor_start 上面那段。
  pcie_link_monitor_start

  section "PHASE 2/5  BASELINE & DEVICE VALIDATION (idle machine)"
  BENCH_START_EPOCH="$(date +%s)"
  bench_all "$DISK_CONFIRMED"
  # 部件专项验证（可选件：opendcdiag / dcgmi）。和基准同一个阶段——都要机器空闲。
  # 一个都没放进 vendor/ 时整段几秒钟就过去了。
  validate_all
  BENCH_SECS=$(( $(date +%s) - BENCH_START_EPOCH ))
fi

# ---------------------------------------------------------------- 压测
# 「仅导出报告」那一档整段跳过：没有任何东西要压，也就没有仪表盘、没有
# turbostat 采样、没有测后复查。
if scope_has_stress && (( SCOPE_ABORT == 0 )); then
  # BMC 事件差分的基准贴着正式压测开始刷新，避免把前面的性能基准事件算进来。
  refresh_sel_baseline || true
  stress_init

  # 仪表盘是"每 2 秒清屏 + 整屏重画"，前提是只有它一个人在往控制台上写。
  # 压测子进程的输出早就全部重定向进日志文件了，剩下的写入源就是内核 ——
  # PCIe AER / EDAC / nvme reset 这类消息会在压测期间随时插进来把面板顶花。
  # 只压 console 的 loglevel，ring buffer 一个字都不少（dmesg 采集和 OOM
  # 判定读的都是 ring buffer）。压测全部结束后原样恢复。
  console_quiet_on

  # 逐核频率/温度/功耗的采样。只留档不判定，起不来就当没有（见 stress.sh）。
  turbostat_start

  # ---- CPU / 内存 / GPU（在范围里的那几项并发跑）----
  # burn_label 为空 = 这一轮这三样一个都不压（硬盘专测），整段跳过。
  if [[ -n "$burn_label" ]]; then
    section "PHASE 3/5  BURN-IN: ${burn_label}${burn_conc:+ CONCURRENTLY}  ($(fmt_dur "$DURATION_SECONDS"))"

    BURN_PIDS=()
    scope_runs stress_cpu && { ( stress_cpu "$CPU_SECS" ) & BURN_PIDS+=("$!"); }
    scope_runs stress_mem && { ( stress_mem "$MEM_SECS" ) & BURN_PIDS+=("$!"); }
    if (( gpu_will_run )); then
      # ⚠️ 登记必须在**父进程**里做。gpu_stress 是丢进子 shell 跑的，
      #    在它里面改 PCIE_LOADED_BDFS 一出子 shell 就没了，而
      #    check_pcie_link 是父进程在压测结束后调的。
      pcie_mark_gpus_loaded
      ( gpu_stress "$GPU_SECS" ) & BURN_PIDS+=("$!")
    fi

    # 传的是"这一轮在压什么"（CPU + MEMORY + GPU），不是阶段名 ——
    # 阶段名由 dash_burn 自己加，右上角放的是档位。
    progress_bar_concurrent "$DURATION_SECONDS" "$burn_label" "${BURN_PIDS[@]}"
    wait "${BURN_PIDS[@]}" 2>/dev/null || true
  fi

  # ---- 硬盘（单独跑，不和上面并发）----
  if scope_runs stress_disk; then
    if (( DISK_CONFIRMED == 1 )); then
      stress_disk "$DSK_SECS"
    else
      stress_disk_skipped "${DISK_SKIP_REASON:-未确认}"
    fi
  fi

  # ---- GPU 缺工具的情况 ----
  # 驱动认得到卡、但这张盘里没带 gpu_burn 时，上面的并发批次里根本没有 GPU
  # （gpu_will_run=0），必须在这里显式补一次调用，让 gpu_stress 把那条 SKIP 记下来。
  # 否则报告里 "GPU 压力测试" 这一项会整个消失 —— 既不是 PASS 也不是 SKIP，
  # 看报告的人根本不知道 GPU 到底测没测。
  if scope_runs stress_gpu && (( gpu_will_run == 0 && GPU_USABLE > 0 )); then
    gpu_stress 0
  fi

  # ---- 范围里的部件根本不在这台机器上 ----
  # 选了"只测显卡"却插在一台没有独立显卡的机器上（现场完全可能）。
  # 这时候上面每一支都不成立，报告里关于显卡的压测**一行都没有** ——
  # 看报告的人只会以为我们漏测了。
  #
  # ⚠️ 这是 SKIP，不是 FAIL：**这台机器没装显卡是事实，不是故障**。
  #    而且这条讲的是被测机器的事实（不是"我们没带工具"），所以**不传
  #    origin=self** —— 客户有权知道他点名要测的东西这台机器上没有。
  if scope_runs stress_gpu && (( GPU_USABLE == 0 )); then
    result_add "stress_gpu" "GPU 压力测试" "$ST_SKIP" \
      "本机未检测到可用的独立显卡，\
显卡相关项目均未进行。此项不影响整机结论。" ""
  fi

  turbostat_stop
  # 仪表盘到此为止，把内核消息放回控制台 —— 后面复查/出报告阶段本来就是
  # 正常滚动输出，而且这时候真出了内核错误，现场应该第一时间看见。
  console_quiet_off
fi

TEST_END_TS="$(date '+%Y-%m-%d %H:%M:%S')"
TEST_ELAPSED=$(( $(date +%s) - TEST_START_EPOCH ))

# ---------------------------------------------------------------- PCIe 链路判定
# 采样到此为止，然后才判 —— 判据是"全程最好的一次读数"，所以必须等所有
# 会给设备加载的阶段都跑完。SCOPE_ABORT 那一轮什么都没跑，采样器也没起过，
# check_pcie_link 会走"只有空闲读数、不作结论"那一支。
#
# ⚠️ **采样器照停、判定按范围来**（1.10.1，见 core.sh 的 scope_runs pcie_link）：
#    内存 / CPU / 硬盘专测那几轮没有任何东西会把扩展卡跑起来，读到的只能是
#    空闲状态下的链路速率。1.10.0 现场那台 6530 就是这么在内存专项和硬盘专项
#    里各刷了一条「RTX 4090 速率 2.5GT/s」，而同一天同一台机器的全量档是 PASS。
if (( SCOPE_ABORT == 0 )); then
  pcie_link_monitor_stop
  scope_runs pcie_link && check_pcie_link
fi

# ---------------------------------------------------------------- 复查
# 「测后复查」的前提是有"测"这回事。仅导出报告那一档没有测后，也就没有复查；
# 范围里的部件压根不在这台机器上（SCOPE_ABORT）时同理 —— 什么都没压过，
# 也就没有"压测把什么逼出来了"可查。
if scope_has_stress && (( SCOPE_ABORT == 0 )); then
  verify_all
fi

# ---------------------------------------------------------------- 元数据
# disk_tested 必须是"真的被 fio 写过的盘"，不是"候选盘"。
# 以前这里无条件写 DISK_CAND，结果现场明明跳过了硬盘压测，报告 1.4 表格里
# "本次压测"那一列还是显示"是"，和下面 stress_disk 的 SKIP 自相矛盾。
DISK_TESTED_LIST=""
if (( DISK_CONFIRMED == 1 )); then
  DISK_TESTED_LIST="$(printf '%s ' "${DISK_CAND[@]:-}" | sed 's/ $//')"
fi

cat > "$RUN_DIR/meta.json" <<EOF
{
  "klburn_version": "${KLBURN_VERSION:-}",
  "git_commit":     "${GIT_COMMIT:-unknown}",
  "platform_build_id": "${PLATFORM_BUILD_ID:-}",
  "company_name":   "${COMPANY_NAME:-}",
  "report_title":   "${REPORT_TITLE:-服务器出厂老化测试报告}",
  "product_name":   "${PRODUCT_NAME:-KLBurn}",
  "base_os":        "${BASE_OS:-}",
  "build_date":     "${BUILD_DATE:-}",
  "include_nvidia": "${INCLUDE_NVIDIA:-0}",
  "nvidia_version": "${NVIDIA_VERSION:-}",
  "gpu_present":    ${GPU_PRESENT:-0},
  "gpu_usable":     ${GPU_USABLE:-0},
  "gpu_mismatch":   ${GPU_MISMATCH:-0},
  "storcli_present": $( [[ -x "$KLB_TOOLS/storcli64" ]] && echo 1 || echo 0 ),
  "gpu_burn_present": $( [[ -x "$KLB_TOOLS/gpu_burn" ]] && echo 1 || echo 0 ),
  "serial":         "${SERIAL}",
  "run_stamp":      "${RUN_STAMP}",
  "machine_tag":    "${MACHINE_TAG}",
  "scope":          "${KLB_SCOPE}",
  "profile":        "${DURATION_PROFILE}",
  "planned_secs":   ${DURATION_SECONDS},
  "elapsed_secs":   ${TEST_ELAPSED},
  "start_time":     "${TEST_START_TS}",
  "end_time":       "${TEST_END_TS}",
  "kernel":         "$(uname -r)",
  "budget": {
    "cpu_secs": ${CPU_SECS}, "mem_secs": ${MEM_SECS},
    "disk_secs": ${DSK_SECS}, "gpu_secs": ${GPU_SECS},
    "bench_secs": ${BENCH_SECS:-0}
  },
  "disk_tested":    "${DISK_TESTED_LIST}",
  "disk_confirmed": ${DISK_CONFIRMED},
  "thresholds": {
    "cpu_temp_warn":  ${CPU_TEMP_WARN},  "cpu_temp_fail":  ${CPU_TEMP_FAIL},
    "gpu_temp_warn":  ${GPU_TEMP_WARN},  "gpu_temp_fail":  ${GPU_TEMP_FAIL},
    "gpu_temp_from_card": ${GPU_TEMP_FROM_CARD:-0},
    "disk_temp_warn": ${DISK_TEMP_WARN}, "disk_temp_fail": ${DISK_TEMP_FAIL}
  },
  "bench_params": {
    "flops_method":  "${BENCH_FLOPS_METHOD:-none}",
    "linpack_runs":  "${BENCH_LINPACK_RUNS:-4}",
    "linpack_n":     "${BENCH_LINPACK_N:-}",
    "disk_qd_sata":  "${BENCH_DISK_QD_SATA:-32}",
    "disk_qd_nvme":  "${BENCH_DISK_QD_NVME:-128}",
    "disk_secs":     "${BENCH_DISK_SECS:-20}"
  },
  "data_partition": "${DATA_DEV:-none}",
  "clock_synced":   ${CLOCK_SYNCED},
  "clock_suspect":  ${CLOCK_SUSPECT},
  "clock_source":   "${CLOCK_SOURCE:-rtc}"
}
EOF

# ---------------------------------------------------------------- 出报告
section "GENERATING REPORT"
# 报告 HTML 和原始数据现在都在同一个 MACHINE_TAG 文件夹里（out/ 根目录不再
# 直接堆散的 .html 文件），所以不需要再额外拷一份到子目录——它本来就在里面。
if python3 "$KLB_ROOT/report/generate_report.py" \
     --run-dir "$RUN_DIR" --out "$REPORT_HTML" 2>&1 | tee -a "$MAIN_LOG"; then
  ok "Report written: $REPORT_HTML"
else
  fail "Report generator failed - raw logs are still in $RUN_DIR/raw/"
fi

# 内部工程报告：落在 raw/ 里，**不交付**。
# 它比上面那份详细得多（硬盘通电时间、逐颗 CPU 温差、我们这轮采集的缺口、
# 源码 commit……），是我们自己复盘和日后追溯用的。
#
# 放 raw/ 里是防手滑：客户要的是那个和目录同名的 .html，raw/ 整个目录不外发。
#
# 它失败了绝不能影响上面已经生成好的客户报告，所以单独一条、只警告不中断。
INTERNAL_HTML="$RAW_DIR/INTERNAL_${MACHINE_TAG}.html"
if python3 "$KLB_ROOT/report/generate_internal.py" \
     --run-dir "$RUN_DIR" --out "$INTERNAL_HTML" 2>&1 | tee -a "$MAIN_LOG"; then
  ok "Internal engineering report: $INTERNAL_HTML"
else
  warn "Internal engineering report failed (customer report is unaffected)."
fi

# ---------------------------------------------------------------- 报告转 PDF
# 客户拿 PDF 转发/归档比 HTML 方便。两份各出一份，和各自的 .html 同目录。
#
# **纯附加，失败绝不能影响已经生成好的 HTML**：HTML 才是判定结论的载体，
# PDF 只是同一份内容换个封装。所以每一条都单独 warn、不中断、不改 OVERALL。
render_pdf() {
  local src="$1" dst="$2" what="$3"
  [[ -f "$src" ]] || return 1
  if ! have weasyprint; then
    dbg "weasyprint not present - skipping PDF for $what"
    return 1
  fi
  # 一份 120 页的报告实测 9 秒；给到 300 秒是留给慢 CPU 的余量。
  # 转换只读本地文件，不联网（报告本身没有任何外链资源）。
  if timeout 300 weasyprint "$src" "$dst" >/dev/null 2>&1 && [[ -s "$dst" ]]; then
    ok "$what PDF: $dst"
    return 0
  fi
  warn "$what PDF conversion failed - the HTML report is unaffected."
  rm -f "$dst" 2>/dev/null || true
  return 1
}
render_pdf "$REPORT_HTML"   "${REPORT_HTML%.html}.pdf"   "Report"   || true
render_pdf "$INTERNAL_HTML" "${INTERNAL_HTML%.html}.pdf" "Internal" || true

# ---------------------------------------------------------------- 校验清单
#
# 一份要随机器交付、日后可能被拿出来争的验收报告，现在连一个校验和都没有 ——
# 而我们给 ISO 都算了。用途很具体：**半年后客户拿着一份报告来问，
# 我们能证明自己归档的那一份和他手上那一份是同一份**（或者证明不是）。
#
# ⚠️ **只落文件、不进客户报告。**客户手上没有 raw/，拿一个哈希也校验不了任何
#    东西，印在报告上只会招来"你们是不是怕被改"的提问。它是给我们自己用的。
#
# 报告本身也在清单里 —— 所以清单必须在两份 HTML 和 PDF 都出完之后才生成。
# 用相对路径记，整个目录搬走之后照样能 `sha256sum -c` 校验。
#
# ⚠️⚠️ **`klburn.log` 必须排除在外，否则这份清单永远校验不过。**
#
# 它是**这一刻还在写的日志**：下面那句 `ok "Checksums: ..."` 自己就会追加一行，
# 之后还有整机结论、逐项结果、卸载 U 盘……全都往里写。算完哈希文件还在长，
# `sha256sum -c` 必然报 `./klburn.log: FAILED`。
#
# 1.9.6 之前五个范围跑下来**每一轮都是这一条失败**，而清单的用途恰恰是
# "半年后证明归档的那份和客户手上那份是同一份" —— 一个恒定的 FAILED，
# 让人分不清是这个已知假阳性还是真被人改过，等于把这份清单作废了。
#
# 排除它是对的：日志本来就不是交付物，也不进客户手里，没有"两份要比对"这回事。
# 清单头上写一行注释说清楚（`sha256sum -c` 会跳过 `#` 开头的行，实测确认）。
write_checksums() {
  local sums="$RUN_DIR/SHA256SUMS"
  have sha256sum || { dbg "no sha256sum on this media"; return 1; }
  {
    printf '# KLBurn %s  %s\n' "${KLBURN_VERSION:-?}" "$(ts)"
    printf '# klburn.log 不在清单里：生成这份清单的时候它还在被写入。\n'
    printf '# 校验方法：在本目录下跑  sha256sum -c SHA256SUMS\n'
    ( cd "$RUN_DIR" && find . -type f ! -name 'SHA256SUMS' ! -name 'klburn.log' \
        -print0 | sort -z | xargs -0 sha256sum )
  } > "$sums" 2>/dev/null || return 1
  ok "Checksums: $sums ($(( $(count_lines "$sums") - 3 )) files)"
}
write_checksums || warn "Checksum manifest failed (reports are unaffected)."

sync

# 平台私有构建：报告和清单都落到 U 盘之后，把本轮目录传回平台一份。
# 公开版的盘里没有上传配置，这一行什么都不做（见 lib/network.sh）。
platform_upload_run "$RUN_DIR" || true

# ---------------------------------------------------------------- 总结
# 整机结论只看有没有 FAIL。
#
# 这里必须走 jq 解析，不能拿 grep 匹配 JSON 文本：一号不变量就是"不要用关键字
# 匹配做判定"，而这是全程最不该出错的一次判定 —— 判错方向就是把坏机器放出厂。
# 文本匹配依赖 jq -cn 的输出恰好没有空格（`"status":"FAIL"`），格式一变就永远
# 匹配不上，而且不会有任何报错，表现是每台机器都显示绿色 PASS。
# 报告生成器那边本来就是解析 JSON 判的，这里跟它走同一条路，两边不会打架。
OVERALL="PASS"
if jq -e -s 'any(.[]; .status == "FAIL")' "$RUN_DIR/results.jsonl" >/dev/null 2>&1; then
  OVERALL="FAIL"
fi

# 一条判定都没有 != 全都通过。
#
# results.jsonl 为空 / 读不出来 / 解析不了（采集阶段就崩了、U 盘写满了、
# 进程被收掉），上面那句 jq 会返回非零，OVERALL 就停在 PASS —— 一台什么都
# 没测过的机器打出绿色大字，现场没有任何理由怀疑它。判不出来就得说判不出来。
#
# 报告生成器那边是同一条规矩，两边不会打架。
if ! jq -e -s 'length > 0' "$RUN_DIR/results.jsonl" >/dev/null 2>&1; then
  OVERALL="FAIL"
  NO_RESULTS=1
  warn "No test results were recorded - this run is INVALID."
  warn "The machine was NOT evaluated. Re-test; do not ship on this report."
fi

if scope_has_stress; then
  brand_bar "$(panel_width)" "TEST COMPLETE"
else
  brand_bar "$(panel_width)" "INVENTORY COMPLETE"
fi
# 第二个参数是本轮范围：**「仅导出报告」那一档绝不许打绿色 PASS 大字**，
# 由 verdict_banner 就地换成中性的 INFO（见 lib/ui.sh 那段注释）。
verdict_banner "$OVERALL" "$KLB_SCOPE"

# 大字之后再说一次原因：这个 FAIL 说的是"这轮测试作废"，不是"这台机器坏了"。
# 只在上面 warn 一次的话，出报告那几行一滚就看不见了，现场会照着 FAIL 去查硬件。
if (( ${NO_RESULTS:-0} == 1 )); then
  printf '  %sThis FAIL means the RUN is invalid, not that the hardware is bad.%s\n' \
    "$C_YEL$C_BLD" "$C_RST"
  printf '  %sNothing was evaluated. Check %s/klburn.log, then run the test again ([t]).%s\n' \
    "$C_YEL" "$RUN_DIR" "$C_RST"
fi

hr
printf '  Serial      : %s\n' "$SERIAL"
# 范围排在档位前面：这一屏经常被拍照发群里，"测了什么"比"测了多久"要紧得多。
printf '  Scope       : %s\n' "$(scope_label "$KLB_SCOPE")"
printf '  Profile     : %s (%s)\n' "$DURATION_PROFILE" "$(fmt_dur "$TEST_ELAPSED")"
printf '  Report      : %s\n' "$REPORT_HTML"
[[ -s "${REPORT_HTML%.html}.pdf" ]] && printf '  Report (PDF): %s\n' "${REPORT_HTML%.html}.pdf"
printf '  Raw data    : %s/\n' "$RUN_DIR"
# 屏幕上明确区分这两份，免得现场把内部那份一起发出去
printf '  %sInternal    : raw/INTERNAL_%s.html  (engineering copy - do NOT send out)%s\n' \
  "$C_YEL" "$MACHINE_TAG" "$C_RST"
if [[ "${DATA_OK:-0}" == "1" ]]; then
  printf '  Storage     : %sUSB stick, folder  out\\  - safe to power off%s\n' "$C_GRN" "$C_RST"
else
  printf '  Storage     : %s/tmp ONLY - COPY IT OUT BEFORE POWER OFF%s\n' "$C_RED$C_BLD" "$C_RST"
fi
platform_upload_line
hr
printf '\n'
# 二十几行状态，黑白一片时要逐行读才找得到那条 FAIL。上色之后一眼就跳出来。
# 颜色码交给 jq 拼进去（--arg 传进去的是 core.sh 那几个变量，
# 不是 tty 的时候它们是空串，输出自动退回纯文本）。
printf '  Per-item results:\n'
jq -r --arg p "$C_GRN" --arg f "$C_RED$C_BLD" --arg w "$C_YEL" --arg s "$C_GRY" --arg r "$C_RST" \
   '"    " + (if   .status == "PASS" then $p + "[PASS]" + $r
              elif .status == "FAIL" then $f + "[FAIL]" + $r
              elif .status == "SKIP" then $s + "[SKIP]" + $r
              else                        $w + "[WARN]" + $r end) + " " + .id' \
   "$RUN_DIR/results.jsonl" 2>/dev/null || true
printf '\n'

unmount_data_partition

# ---------------------------------------------------------------- 收尾菜单
hr
printf '  %s[r]%s reboot    %s[p]%s power off    %s[s]%s shell (debug)    %s[t]%s run test again\n' \
  "$C_BLD" "$C_RST" "$C_BLD" "$C_RST" "$C_BLD" "$C_RST" "$C_BLD" "$C_RST"
# 清 BMC 事件日志。放在报告已经落盘之后，而且只手动触发 ——
# SEL 是 verify_sel 的判定依据，自动清等于先把证据销毁。
printf '  %s[c]%s clear BMC event log (SEL only - settings untouched)\n' "$C_BLD" "$C_RST"
hr
while :; do
  printf '  Choice > '
  read -r -n 1 key
  printf '\n'
  case "$key" in
    r|R) systemctl reboot; exit 0 ;;
    p|P) systemctl poweroff; exit 0 ;;
    s|S) maintenance_shell ;;
    t|T) exec "$0" ;;
    c|C) bmc_clear_sel || true ;;
    *)   printf '  Unknown option.\n' ;;
  esac
done
