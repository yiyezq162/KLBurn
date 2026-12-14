#!/usr/bin/env bash
# KLBurn 2.1.0 console i18n helper (zh / en on H2+ Unicode ANSI-16 + clean ASCII fallback).
# Pure data & string lookup; never touches hardware or emits ANSI escape sequences.

# ASCII fallback mode:
#   - UI_ASCII=1 or KLB_TUI_ASCII=1 -> forced clean ASCII fallback (pure 0x20-0x7E, English)
#   - UI_ASCII=0 or KLB_TUI_ASCII=0 -> forced H2+ Unicode ANSI-16 cockpit (supports zh or en)
#   - unset                         -> Unicode when KLB_DISK_CJK=1 (fbterm/UTF-8), ASCII when KLB_DISK_CJK=0
ui_is_ascii() {
  if [[ "${UI_ASCII:-}" == "1" || "${KLB_TUI_ASCII:-}" == "1" ]]; then
    return 0
  fi
  if [[ "${UI_ASCII:-}" == "0" || "${KLB_TUI_ASCII:-}" == "0" ]]; then
    return 1
  fi
  [[ "${KLB_DISK_CJK:-0}" != "1" ]]
}

ui_is_unicode() {
  ! ui_is_ascii
}

ui_is_cjk() {
  [[ "${KLBURN_LANG:-en}" == "zh" ]] && ui_is_unicode
}

ui_lang() {
  if ui_is_cjk; then printf 'zh'; else printf 'en'; fi
}

ui_scope_label() {
  local s="${1:-full}"
  if ui_is_cjk; then
    case "$s" in
      full) printf '全量老化测试' ;;
      cpu)  printf 'CPU 专项测试' ;;
      mem)  printf '内存专项测试' ;;
      gpu)  printf '显卡专项测试' ;;
      disk) printf '硬盘专项测试' ;;
      info) printf '仅导出硬件信息' ;;
      *)    printf '%s' "$s" ;;
    esac
  else
    case "$s" in
      full) printf 'FULL BURN-IN' ;;
      cpu)  printf 'CPU ONLY' ;;
      mem)  printf 'MEMORY ONLY' ;;
      gpu)  printf 'GPU ONLY' ;;
      disk) printf 'DISK ONLY' ;;
      info) printf 'INVENTORY ONLY' ;;
      *)    printf '%s' "$s" ;;
    esac
  fi
}

ui_profile_label() {
  local p="${1:-}"
  local up
  up="$(printf '%s' "$p" | tr '[:lower:]' '[:upper:]')"
  if ui_is_cjk; then
    case "$up" in
      QUICK)     printf '快速档' ;;
      STANDARD)  printf '标准档' ;;
      EXTENDED)  printf '加长档' ;;
      LONG)      printf '长测档' ;;
      SOAK)      printf '深度档' ;;
      ENDURANCE) printf '耐久档' ;;
      INVENTORY) printf '采集档' ;;
      BURN|BURN-IN) printf '老化压测' ;;
      *)         printf '%s' "$p" ;;
    esac
  else
    case "$up" in
      QUICK|STANDARD|EXTENDED|LONG|SOAK|ENDURANCE|INVENTORY) printf '%s' "$up" ;;
      *) printf '%s' "$p" ;;
    esac
  fi
}

ui_t() {
  local key="$1"
  if ui_is_cjk; then
    case "$key" in
      brand_tagline)        printf '服务器出厂老化测试' ;;
      sync_dot)             printf '●' ;;
      sync_online)          printf '● 联网中·同步启用' ;;
      sync_offline)         printf '○ 离线模式' ;;
      hdr_select_scope)     printf '选择测试范围' ;;
      hdr_select_duration)  printf '选择压测时长' ;;
      hdr_config_review)    printf '装机配置核对' ;;
      hdr_burn_in)          printf '老化压测' ;;
      hdr_disk_stress)      printf '硬盘压测' ;;
      hdr_test_complete)    printf '测试完成' ;;
      hdr_inv_complete)     printf '采集完成' ;;
      sec_select_scope)     printf '选择测试范围' ;;
      sec_select_duration)  printf '选择压测时长' ;;
      scope_0_title)        printf '维护终端' ;;
      scope_0_desc)         printf '进入 root 命令行，输入 exit 返回本菜单' ;;
      scope_1_title)        printf '全量老化测试' ;;
      scope_1_desc)         printf '完整采集、核对与并发老化测试（默认）' ;;
      scope_2_title)        printf 'CPU 专项' ;;
      scope_2_desc)         printf '处理器满载压力测试与计算正确性校验' ;;
      scope_3_title)        printf '内存专项' ;;
      scope_3_desc)         printf '内存读写校验与 ECC 复查' ;;
      scope_4_title)        printf '显卡专项' ;;
      scope_4_desc)         printf '显卡满载测试与状态复查' ;;
      scope_5_title)        printf '硬盘专项' ;;
      scope_5_desc)         printf '硬盘读写测试（写入前仍须双道确认）' ;;
      scope_6_title)        printf '仅导出信息' ;;
      scope_6_desc)         printf '只读硬件清单与配置核对' ;;
      scope_note_1)         printf '[6] 仅读取硬件信息，跳过网卡自检、网络探测及压力测试。' ;;
      scope_note_2)         printf '范围之外的部件不会测试也不参与判定，报告与目录名会标明范围。' ;;
      scope_prompt)         printf '↑↓ 选择，回车确认，数字 0–6 直选；超时选全量' ;;
      dur_1_title)          printf '快速' ;;
      dur_1_desc)           printf '10 分钟（快速冒烟）' ;;
      dur_2_title)          printf '标准' ;;
      dur_2_desc)           printf '30 分钟（默认）' ;;
      dur_3_title)          printf '加长' ;;
      dur_3_desc)           printf '1 小时' ;;
      dur_4_title)          printf '长测' ;;
      dur_4_desc)           printf '2 小时（完整老化）' ;;
      dur_5_title)          printf '深度' ;;
      dur_5_desc)           printf '4 小时' ;;
      dur_6_title)          printf '耐久' ;;
      dur_6_desc)           printf '8 小时（通宵老化）' ;;
      dur_note_cpu)         printf 'CPU 压测将跑满上述全部时长。' ;;
      dur_note_mem)         printf '内存压测将跑满上述全部时长。' ;;
      dur_note_gpu)         printf '显卡压测将跑满上述全部时长。' ;;
      dur_note_disk)        printf '硬盘压测将跑满上述全部时长（写入前须确认）。' ;;
      dur_note_full_1)      printf 'CPU / 内存 / GPU 并发跑满上述时长。' ;;
      dur_note_full_2)      printf '全量模式不执行破坏性写盘；需要测盘请选择硬盘专项。' ;;
      dur_prompt)           printf '↑↓ 选择，回车确认，数字 1–6 直选；超时选标准' ;;
      shell_hint_1)         printf '维护终端（root）。输入 "exit" 返回菜单。' ;;
      shell_hint_2)         printf '手动命令可能覆写硬盘；内存系统改动重启后失效。' ;;
      info_banner_1)        printf '仅硬件信息采集 — 本轮未进行任何老化压力测试。' ;;
      info_banner_2)        printf '这不是合格结论；需验证硬件可靠性请重选测试范围。' ;;
      done_invalid)         printf '本轮无效，请重新测试。' ;;
      done_keys_full)       printf '[r] 重启  [p] 关机  [s] 维护  [t] 重测  [c] 清除 BMC 事件日志' ;;
      done_keys_mem)        printf '[t] 重测  [r] 重启  [p] 关机  [s] 维护' ;;
      done_choice)          printf '选择' ;;
      cfg_prompt)           printf '请核对上方配置，按任意键继续' ;;
      cfg_scope_prefix)     printf '范围：' ;;
      gpu_lost_msg)         printf '显卡无响应 — 设备已从总线掉线（详见检测报告）' ;;
      gpu_gsp_fail_msg)     printf '显卡固件/适配器异常 — 详见检测报告' ;;
      disk_warming_msg)     printf '硬盘采集中（首轮尚无速率读数）...' ;;
      elapsed_label)        printf '已用' ;;
      remaining_label)      printf '剩余' ;;
      *)                    printf '%s' "$key" ;;
    esac
  else
    case "$key" in
      brand_tagline)        printf 'Server Factory Burn-in Test' ;;
      sync_dot)             if ui_is_unicode; then printf '●'; else printf '*'; fi ;;
      sync_online)          if ui_is_unicode; then printf '● ONLINE'; else printf '* ONLINE'; fi ;;
      sync_offline)         if ui_is_unicode; then printf '○ OFFLINE'; else printf 'o OFFLINE'; fi ;;
      hdr_select_scope)     printf 'SELECT SCOPE' ;;
      hdr_select_duration)  printf 'SELECT DURATION' ;;
      hdr_config_review)    printf 'CONFIGURATION REVIEW' ;;
      hdr_burn_in)          printf 'BURN-IN' ;;
      hdr_disk_stress)      printf 'DISK STRESS' ;;
      hdr_test_complete)    printf 'TEST COMPLETE' ;;
      hdr_inv_complete)     printf 'INVENTORY COMPLETE' ;;
      sec_select_scope)     printf 'SELECT TEST SCOPE' ;;
      sec_select_duration)  printf 'SELECT TEST DURATION' ;;
      scope_0_title)        printf 'SHELL' ;;
      scope_0_desc)         printf 'root command line; exit returns to this menu' ;;
      scope_1_title)        printf 'FULL BURN-IN' ;;
      scope_1_desc)         printf 'CPU, memory and GPU stress; passive disk checks (default)' ;;
      scope_2_title)        printf 'CPU ONLY' ;;
      scope_2_desc)         printf 'CPU stress + computation validation' ;;
      scope_3_title)        printf 'MEMORY ONLY' ;;
      scope_3_desc)         printf 'memory stress + ECC re-check' ;;
      scope_4_title)        printf 'GPU ONLY' ;;
      scope_4_desc)         printf 'GPU stress + vendor diagnostics' ;;
      scope_5_title)        printf 'DISK ONLY' ;;
      scope_5_desc)         printf 'disk stress (still asks before writing)' ;;
      scope_6_title)        printf 'INVENTORY ONLY' ;;
      scope_6_desc)         printf 'read-only hardware inventory; no active tests' ;;
      scope_note_1)         printf '[6] skips NIC self-tests, network probes and all stress tests.' ;;
      scope_note_2)         printf 'Parts outside the chosen scope are NOT tested or judged.' ;;
      scope_prompt)         printf 'Up/Down + ENTER or 0-6. Auto-select FULL BURN-IN' ;;
      dur_1_title)          printf 'QUICK' ;;
      dur_1_desc)           printf '10 minutes   (smoke test)' ;;
      dur_2_title)          printf 'STANDARD' ;;
      dur_2_desc)           printf '30 minutes   (default)' ;;
      dur_3_title)          printf 'EXTENDED' ;;
      dur_3_desc)           printf ' 1 hour' ;;
      dur_4_title)          printf 'LONG' ;;
      dur_4_desc)           printf ' 2 hours     (full burn-in)' ;;
      dur_5_title)          printf 'SOAK' ;;
      dur_5_desc)           printf ' 4 hours' ;;
      dur_6_title)          printf 'ENDURANCE' ;;
      dur_6_desc)           printf ' 8 hours     (overnight)' ;;
      dur_note_cpu)         printf 'CPU stress runs for the full time above.' ;;
      dur_note_mem)         printf 'Memory stress runs for the full time above.' ;;
      dur_note_gpu)         printf 'GPU stress runs for the full time above.' ;;
      dur_note_disk)        printf 'Disk stress runs for the full time. Writes need confirmation.' ;;
      dur_note_full_1)      printf 'CPU / memory / GPU run concurrently for the full time above.' ;;
      dur_note_full_2)      printf 'Full burn-in skips disk writes. Choose DISK ONLY to test disks.' ;;
      dur_prompt)           printf 'Up/Down + ENTER or 1-6. Auto-start STANDARD' ;;
      shell_hint_1)         printf 'Root shell. Type "exit" to return to the menu.' ;;
      shell_hint_2)         printf 'Manual commands can overwrite disks. Live-system changes are temporary.' ;;
      info_banner_1)        printf 'Inventory only - NOTHING was stress-tested on this run.' ;;
      info_banner_2)        printf 'This is NOT a pass. Re-run with a test scope to judge the hardware.' ;;
      done_invalid)         printf 'Invalid run. Repeat the test.' ;;
      done_keys_full)       printf '[r] Reboot  [p] Power off  [s] Shell  [t] Retest  [c] Clear BMC event log' ;;
      done_keys_mem)        printf '[t] Retest  [r] Reboot  [p] Power off  [s] Shell' ;;
      done_choice)          printf 'Choice' ;;
      cfg_prompt)           printf 'Review the configuration above.  Press any key to continue.' ;;
      cfg_scope_prefix)     printf 'SCOPE: ' ;;
      gpu_lost_msg)         printf '*** NO RESPONSE - card lost from the bus (see report) ***' ;;
      gpu_gsp_fail_msg)     printf '*** GPU FIRMWARE/ADAPTER FAULT (see report) ***' ;;
      disk_warming_msg)     printf 'warming up (first sample gives no rate yet) ...' ;;
      elapsed_label)        printf 'ELAPSED' ;;
      remaining_label)      printf 'REMAINING' ;;
      *)                    printf '%s' "$key" ;;
    esac
  fi
}

# 匹配调用方的英文原文。只在显示边界翻译，不修改采集数据或日志锚点。
ui_log_t() {
  local s="$*" m
  if ! ui_is_cjk; then printf '%s' "$s"; return; fi
  case "$s" in
    "ipmitool not available - cannot talk to the BMC.") m="缺少 ipmitool，无法连接 BMC。" ;;
    "No BMC detected on this machine (no IPMI interface).") m="未检测到 BMC，当前机器没有可用的 IPMI 接口。" ;;
    "No input - SEL left untouched.") m="等待输入超时，未清除 SEL。" ;;
    "Not confirmed - SEL left untouched.") m="未确认，未清除 SEL。" ;;
    "Clearing ...") m="正在清除 SEL …" ;;
    "SEL clear command failed (BMC refused or timed out).") m="SEL 清除命令失败，BMC 拒绝请求或响应超时。" ;;
    "STEP 1 "*) m="定位报告存储分区" ;;
    "STEP 2 "*|"NETWORK TIME SYNC"*) m="尝试联网校时，离线可继续" ;;
    "PHASE 1/5"*) m="采集硬件清单" ;;
    "PHASE 2/5"*) m="性能基准与部件验证" ;;
    "PHASE 3/5"*) m="老化压测  ${s##*  }" ;;
    "PHASE 4/5"*SKIPPED*) m="跳过硬盘压测" ;;
    "PHASE 4/5"*) m="独立硬盘压测  ${s##*  }" ;;
    "PHASE 5/5"*) m="压测后复查" ;;
    "PHASE 1/3"*) m="采集内存清单" ;;
    "PHASE 2/3"*) m="内存压测  ${s##*  }" ;;
    "PHASE 3/3"*) m="压测后复查内存" ;;
    "GENERATING REPORT") m="正在生成报告" ;;
    "Cannot create run identity") m="无法创建本轮测试标识" ;;
    "Cannot initialize run manifest") m="无法初始化测试清单" ;;
    "A run folder "*) m="已有同名测试目录，请检查硬件时钟" ;;
    "Using "*"instead -"*) m="已改用新目录，原记录保留" ;;
    Serial*" : "*) m="序列号  ${s#*: }" ;;
    Machine*" : "*) m="本轮标识  ${s#*: }" ;;
    Scope*" : "*) m="测试范围  $(ui_scope_label "${KLB_SCOPE:-full}")" ;;
    Report*" : "*) m="报告路径  ${s#*: }" ;;
    Folder*" : "*) m="报告目录  ${MACHINE_TAG:-}" ;;
    Burn-in*" : "*) m="固定压测时长  $(fmt_dur "${MEM_BURN_SECONDS:-150}")" ;;
    "Report will NOT survive"*) m="未找到 U 盘数据分区，断电前请复制报告" ;;
    "RTC predates"*) m="硬件时钟早于本盘制作时间，测试时间未知" ;;
    "No exFAT "*) m="U 盘未找到 exFAT 分区" ;;
    "Found exFAT "*) m="找到 exFAT 分区，但均无法读写挂载" ;;
    "Data partition: "*) m="数据分区  ${s#*: }"; m="${m/ free/ 可用}" ;;
    "Disks: "*) m="${s#*: }"; m="硬盘  ${m/ testable, / 块可测试，}"; m="${m/ excluded/ 块已排除}" ;;
    "Disk confirmation: "*) m="硬盘确认界面已就绪" ;;
    "Disk confirmation not completed"*) m="未完成硬盘确认，已跳过破坏性测试" ;;
    "No input for "*) m="等待输入超时，已跳过硬盘压测" ;;
    "Skipped by operator"*) m="现场按回车跳过硬盘压测" ;;
    "Input was "*) m="输入不符合要求，已跳过硬盘压测" ;;
    "Final confirmation timed out"*) m="最终确认超时，已跳过硬盘压测" ;;
    "Disk stress test confirmed"*) m="已确认覆盖数据并测试硬盘" ;;
    "Skipped at final"*) m="最终确认时按回车跳过硬盘压测" ;;
    "GPU-only scope "*) m="无可用独立显卡，本轮未执行" ;;
    "Disk-only scope without "*) m="未确认写盘，本轮未执行" ;;
    "Disk-only scope with "*) m="无可测硬盘，本轮未执行" ;;
    "Nothing collected "*) m="未采集到配置，跳过装机核对" ;;
    "Configuration review: "*) m="请核对装机配置，按任意键继续" ;;
    "Configuration review done") m="装机配置核对结束" ;;
    "Time budget: no "*) m="本轮不进行老化压测" ;;
    "Time budget: "*) m="${s#*: }"; m="${m/MEMORY/内存}"; m="${m/DISK/硬盘}"
      m="${m/ concurrently/ 并发}"; m="压测时长  ${m/ for / }" ;;
    "Checking for network access"*) m="正在检查校时网络" ;;
    "System clock synced "*) m="已联网校时  ${s#*: }" ;;
    "System clock taken "*) m="已按 BMC 时间校时  ${s#*: }" ;;
    "No usable time "*) m="无可用校时源，保留 BIOS 时钟" ;;
    "Collecting system "*) m="采集系统、主板、处理器与内存信息" ;;
    "Reading memory "*) m="读取内存与平台信息" ;;
    "Cross-checking installed "*) m="核对装机容量与系统可见内存" ;;
    "Cross-checking configuration "*) m="检查配置一致性" ;;
    "Enumerating PCI "*) m="枚举 PCI 设备，异常设备可能需要较长时间" ;;
    "Checking PCIe "*) m="核对 PCIe 链路宽度与速率" ;;
    "Checking power "*) m="检查电源模块" ;;
    "Checking BMC sensors "*) m="按主板限值检查 BMC 传感器" ;;
    "Checking BMC system "*) m="检查 BMC 系统事件日志" ;;
    "Refreshing BMC "*) m="刷新压测前 BMC 事件基线" ;;
    "Collecting IPMI "*) m="采集 IPMI 传感器与事件日志" ;;
    "Collecting RAID "*) m="采集阵列卡信息" ;;
    "No RAID/HBA "*) m="未发现阵列卡，BMC 也未返回相关读数" ;;
    "  -> If a card "*) m="如已安装，请检查阵列卡与转接板是否插紧" ;;
    "  physical disk "*) m="阵列卡下物理盘  ${s#*: }" ;;
    "Collecting SMART "*)
      m="采集压测前 SMART 数据"; [[ "$s" != *post-test* ]] || m="采集压测后 SMART 数据" ;;
    "Starting on-disk "*) m="启动硬盘短自检" ;;
    "Reading on-disk "*) m="读取硬盘自检结果" ;;
    "Comparing pre/post "*) m="比对压测前后 SMART 数据" ;;
    "Collecting extended "*) m="采集扩展诊断信息" ;;
    "Running firmware "*) m="检查 BIOS、UEFI 与 ACPI 固件" ;;
    "Scanning boot-time "*) m="检查启动日志中的硬件错误" ;;
    "Scanning kernel "*) m="复查内核日志中的硬件错误" ;;
    "Bringing up "*) m="启用物理网口并检查链路" ;;
    "LLDP neighbour "*) m="已开启 LLDP 邻居发现（仅接收）" ;;
    "Collecting NIC "*) m="采集网卡信息" ;;
    "Running on-NIC "*) m="开始网口自检" ;;
    "  NIC self-test "*) m="网口自检  ${s#*self-test }" ;;
    "NIC self-test on "*) m="${s#*on }"; m="网口 ${m%% *} 自检超时，已跳过" ;;
    "Checking NIC "*) m="检查网口协商速率" ;;
    "Testing NIC "*) m="检查网口连通性与网关响应" ;;
    "  "*": "*) m="${s/NO_LINK/未连接}"; m="${m/NO_CLIENT/缺少客户端}"; m="${m/NO_DHCP/未获取地址}"
      m="${m/NO_GATEWAY/无网关}"; m="${m/PING_FAIL/网关无响应}"; m="${m/: OK/: 连通}"
      m="${m/  ip=/  地址 }"; m="${m/  gw=/  网关 }" ;;
    "Detecting NVIDIA "*) m="检测 NVIDIA 显卡" ;;
    "Found "*" NVIDIA GPU"*) m="${s#Found }"; m="在 PCI 总线上发现 ${m%% *} 张 NVIDIA 显卡" ;;
    "[GPU] temperature "*) m="${s#*: }"; m="显卡温度限制  ${m/warn/告警}"; m="${m/fail/失败}" ;;
    "[GPU] Driver "*) m="${s#*support }"; m="${m%% card*}"; m="驱动不支持 ${m/ of /\/} 张显卡，不据此判定硬件故障" ;;
    "[GPU] No usable "*) m="无可用显卡，跳过显卡压测" ;;
    "[GPU] gpu_burn "*) m="显卡压测，每 5 秒采样  ${s##*, }" ;;
    "[SPD] read "*) m="${s#*read }"; m="已读取 ${m%% *} 条内存的 SPD" ;;
    "[BENCH] Disk "*) m="测试硬盘顺序读写带宽（128 KiB）" ;;
    "[BENCH] CPU "*) m="测试处理器浮点吞吐量" ;;
    "[BENCH] Memory "*) m="测试内存读取带宽" ;;
    "[BENCH] GPU host"*) m="测试主机与显卡间传输带宽" ;;
    "[BENCH] GPU peer"*) m="测试显卡间传输带宽" ;;
    "[VALIDATE] CPU "*) m="验证处理器计算正确性" ;;
    "[VALIDATE] GPU "*) m="运行显卡厂商诊断" ;;
    "[CPU] stress-ng "*) m="全核压测  ${s##*, }" ;;
    "[MEM] total "*) m="${s#*total }"; m="内存总量 ${m/, available /，可用 }"; m="${m/, reserved /，预留 }"; m="${m% for*}" ;;
    "[MEM] -> "*) m="${s#*testing }"; m="内存压测  ${m/ of total/}" ;;
    "[MEM] stressapptest "*) m="内存分配失败，切换至备用压测工具" ;;
    "  [MEM] "*) m="${s#*] }"; m="内存压测  ${m/ used / 已用 }" ;;
    "Targets: "*) m="目标硬盘  ${s#*: }" ;;
    "Sequential write "*) m="${s/Sequential write/顺序写入}"; m="${m/random 4K read\/write/随机 4K 读写}" ;;
    "Disk stress test skipped."*) m="已跳过硬盘压测" ;;
    "capture timed out "*) m="${s#*: }"; m="${m% (*} 采集超时，继续测试" ;;
    "Report generator failed "*) m="报告生成失败，原始数据仍保留在本轮目录中" ;;
    "Memory list "*) m="内存清单（CSV）  ${s#*: }" ;;
    "CSV export failed"*) m="CSV 导出失败，HTML 报告不受影响" ;;
    "Report PDF written") m="已保存 PDF 报告" ;;
    *"PDF conversion failed "*) m="PDF 转换失败，HTML 报告不受影响" ;;
    "Checksums: "*) m="已保存文件校验清单" ;;
    "Checksum manifest "*) m="校验清单生成失败，报告不受影响" ;;
    "No test results "*) m="未记录测试结果，本轮无效" ;;
    "The machine was "*) m="本轮无法评估，请重新测试" ;;
    *) m="$s" ;;
  esac
  printf '%s' "$m"
}
