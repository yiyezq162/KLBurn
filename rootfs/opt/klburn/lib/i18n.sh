#!/usr/bin/env bash
# KLBurn 2.0.0 console i18n helper (zh / en on H2+ Unicode ANSI-16 + clean ASCII fallback).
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
      scope_prompt)         printf '按 0-6 选择，回车确认；超时自动选全量' ;;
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
      dur_prompt)           printf '按 1-6 选择，回车立即开始；超时自动选标准' ;;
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
      scope_note_2)         printf 'Parts outside the chosen scope are NOT tested and NOT judged - the report says so.' ;;
      scope_prompt)         printf 'Press 0-6 to choose, ENTER to accept.  Auto-select FULL BURN-IN' ;;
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
      dur_note_disk)        printf 'Disk stress runs for the full time above (write test needs confirmation).' ;;
      dur_note_full_1)      printf 'CPU / memory / GPU run concurrently for the full time above.' ;;
      dur_note_full_2)      printf 'Full burn-in does not run destructive disk writes; choose DISK ONLY to test disks.' ;;
      dur_prompt)           printf 'Press 1-6 to choose, ENTER to start now.  Auto-start STANDARD' ;;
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
