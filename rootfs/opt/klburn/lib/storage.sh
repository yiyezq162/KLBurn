#!/usr/bin/env bash
# KLBurn 存储模块
#   1) 找到 U 盘上的 exFAT 数据分区并挂载（报告落这里）
#   2) 枚举可测试的裸盘，把 U 盘自己和任何已挂载的盘排除掉
#
# 这个文件里的排除逻辑是整个项目最要命的部分：一旦漏排，客户的数据盘会被 fio 写穿。

DATA_MOUNT="/mnt/klburn-data"
DATA_LABEL="KLBURN"

# ---------------------------------------------------------------- 工具
# 从一个内核设备名一路往上找到"整盘"。
#
# 为什么要循环而不是查一层：Ventoy 不是把 ISO 直接写进分区，而是用 dm-mapper
# 把 ISO 文件映射成虚拟光驱 /dev/mapper/ventoy。它的父设备是**分区** sda1，
# 再上一层才是整盘 sda。只查一层会得到 "sda1"，跟整盘名对不上，
# 结果就是 U 盘没被排除 —— fio 会去写启动盘自己。
to_whole_disk() {
  local cur="${1:-}" up
  [[ -n "$cur" ]] || return 0
  while :; do
    up="$(lsblk -no PKNAME "/dev/$cur" 2>/dev/null | head -1)"
    [[ -n "$up" && "$up" != "$cur" ]] || break
    cur="$up"
  done
  printf '%s\n' "$cur"
}

parent_disk() {
  to_whole_disk "$(lsblk -no PKNAME "$1" 2>/dev/null | head -1)"
}

# 同样是"上溯到整盘"，但完全走 sysfs，不依赖 lsblk，也不依赖 /dev 下的名字。
#   dm 设备 -> <sysfs>/slaves/ 里是它的下层设备
#   分区    -> 上一级目录就是整盘
#
# 参数可以是 "MAJ:MIN"、/dev 路径、或内核设备名。
#
# ⚠️ 为什么一定要支持 MAJ:MIN：
# Ventoy 把 ISO 用 dm-mapper 映射成虚拟光驱，/proc/mounts 里记的来源是
# "/dev/mapper/ventoy"，但 Ventoy 禁掉了 udev 规则，**这个路径在运行的系统里
# 根本不存在**（/dev/mapper 下只有 control）。拿路径去 readlink 什么也查不到，
# 于是 U 盘漏排、被当成可测试的空盘列出来。
# 而 /sys/dev/block/<maj>:<min> 对任何活着的设备都必然存在，与命名无关。
resolve_disk_sysfs() {
  local arg="${1:-}" depth="${2:-0}" dir="" s hmaj hmin
  [[ -n "$arg" ]] || return 0
  (( depth > 8 )) && return 0          # 防环

  if [[ "$arg" =~ ^[0-9]+:[0-9]+$ ]]; then
    dir="$(readlink -f "/sys/dev/block/$arg" 2>/dev/null)"
  elif [[ -b "$arg" ]]; then
    # 有真实设备节点：仍然按设备号查，避开各种符号链接和命名差异。
    # 必须加 -L：stat 默认是 lstat 不跟随符号链接，而 [[ -b ]] 跟随，
    # 两者不一致会导致 /dev/mapper/xxx 这类符号链接被读成设备号 0:0。
    read -r hmaj hmin < <(stat -L -c '%t %T' "$arg" 2>/dev/null)
    if [[ -n "${hmaj:-}" && -n "${hmin:-}" && "$hmaj$hmin" != "00" ]]; then
      dir="$(readlink -f "/sys/dev/block/$((16#$hmaj)):$((16#$hmin))" 2>/dev/null)"
    fi
  else
    dir="$(readlink -f "/sys/class/block/$(basename "$arg")" 2>/dev/null)"
  fi
  [[ -n "$dir" && -d "$dir" ]] || return 0

  # dm / md 这类堆叠设备，往下层走
  if [[ -d "$dir/slaves" ]]; then
    for s in "$dir"/slaves/*; do
      [[ -e "$s" ]] || continue
      resolve_disk_sysfs "$(basename "$s")" $(( depth + 1 ))
      return 0
    done
  fi
  # 分区：父目录即整盘
  if [[ -f "$dir/partition" ]]; then
    basename "$(dirname "$dir")"
    return 0
  fi
  basename "$dir"
}

# 返回承载 live 介质（U 盘）的整盘名字，可能多个，每行一个
live_media_disks() {
  {
    # casper 把 ISO 挂在 /cdrom。两条独立路径都算一遍，取并集。
    # 注意用 MAJ:MIN 而不是 SOURCE —— Ventoy 下 SOURCE 是个并不存在的路径。
    local mp src mm pk
    for mp in /cdrom /run/live/medium /isodevice /media/cdrom; do
      [[ -d "$mp" ]] || continue
      src="$(findmnt -n -o SOURCE --target "$mp" 2>/dev/null | head -1)"
      mm="$(findmnt -n -o MAJ:MIN --target "$mp" 2>/dev/null | head -1)"
      if [[ -n "$src" ]]; then
        pk="$(parent_disk "$src")"
        [[ -n "$pk" ]] && printf '%s\n' "$pk"
      fi
      [[ -n "$mm" ]] && resolve_disk_sysfs "$mm"
    done

    # 任何 iso9660 设备所在的盘（同样要一路上溯到整盘，
    # Ventoy 场景下这里拿到的是 dm 设备的父分区）
    local p
    while read -r p; do
      [[ -n "$p" ]] && to_whole_disk "$p"
    done < <(lsblk -rno NAME,FSTYPE,PKNAME 2>/dev/null \
             | awk '$2=="iso9660" && $3!="" {print $3}')

    # 报告数据分区所在的盘（Ventoy 场景下这就是 U 盘本身）
    if [[ -n "${DATA_DEV:-}" ]]; then
      parent_disk "$DATA_DEV"
      resolve_disk_sysfs "$DATA_DEV"
    fi

    # 总兜底：凡是当前有文件系统挂在上面的盘，一律不碰。
    #
    # 这条是 Ventoy 逼出来的。Ventoy 用 dm-mapper 把 ISO 和 exFAT 分区包了一层，
    # 而它的 dm 设备 udev 不处理、lsblk 完全看不见，导致上面所有基于 lsblk 的
    # 线索（iso9660 分区、rm 可移动标志、分区挂载状态）**全部落空**，
    # U 盘会被当成可测试的空盘列出来。
    # 走 sysfs 的 slaves 链不受 udev 影响，是唯一还认得出来的路径。
    # 同样按设备号取，不看 SOURCE 路径
    local mm2
    while read -r mm2; do
      [[ "$mm2" =~ ^[0-9]+:[0-9]+$ ]] || continue
      resolve_disk_sysfs "$mm2"
    done < <(findmnt -rno MAJ:MIN 2>/dev/null | sort -u)

    # 兜底：所有可移动盘
    local d
    for d in /sys/block/*; do
      [[ -f "$d/removable" ]] || continue
      if [[ "$(cat "$d/removable" 2>/dev/null)" == "1" ]]; then
        basename "$d"
      fi
    done
  } | sort -u | grep -v '^$'
}

# ---------------------------------------------------------------- dm 设备枚举
# 列出所有 device-mapper 设备的 /dev 路径，缺设备节点就补建。
#
# ⚠️ 这是 0.6.0 现场翻车的根因。
#
# Ventoy 用 dm-mapper 把 ISO 和 exFAT 分区各包一层，**能挂上的是 dm 映射**
# （历史数据里 data_partition 一直是 /dev/dm-1 或 /dev/dm-2），底下那个真实分区
# sdb1 被 device-mapper 以 FMODE_EXCL 独占持有，直接挂只会得到
#     /dev/sdb1: Can't open blockdev
#
# 而候选列表原先全靠 blkid 枚举 —— blkid 只扫 /dev 下**真实存在**的节点，
# 可 Ventoy 禁掉了 udev 规则，/dev/mapper 下只有 control，有时连 /dev/dm-N
# 都不会被创建。于是唯一能挂的那个候选凭空消失，只剩挂不上的 sdb1，
# 报告落 /tmp，关机就没了。
#
# /sys/block/dm-* 不受 udev 影响：任何活着的 dm 设备都必然在那里。
#
# 拆成两层：
#   dm_device_list  纯函数，只读 sysfs，输出 "dm-N 主:次"，不碰 /dev、不需要 root
#                   -> 能脱机做回归测试
#   dm_device_nodes 在它基础上补建缺失的设备节点，输出可用的 /dev 路径
# 参数 sysroot/devroot 只为测试用，现场永远走默认的 /sys 和 /dev。

# dm_device_list [sysfs根] -> 每行 "dm-N 主:次"
dm_device_list() {
  local sysroot="${1:-/sys}"
  local d name devno maj min
  for d in "$sysroot"/block/dm-*; do
    [[ -d "$d" ]] || continue
    name="$(basename "$d")"
    [[ -r "$d/dev" ]] || continue
    devno="$(<"$d/dev")"
    IFS=: read -r maj min <<<"$devno"
    [[ "$maj" =~ ^[0-9]+$ && "$min" =~ ^[0-9]+$ ]] || continue
    printf '%s %s:%s\n' "$name" "$maj" "$min"
  done
}

# dm_device_nodes [sysfs根] [dev根] -> 每行一个可用的 /dev 路径
dm_device_nodes() {
  local sysroot="${1:-/sys}" devroot="${2:-/dev}"
  local name devno maj min
  while read -r name devno; do
    [[ -n "$name" ]] || continue
    if [[ ! -b "$devroot/$name" ]]; then
      IFS=: read -r maj min <<<"$devno"
      # 节点不存在就自己造一个。设备号是从 sysfs 读出来的，不会造错。
      # 造不出来（没权限）就跳过——反正也用不了。
      mknod "$devroot/$name" b "$maj" "$min" 2>/dev/null || {
        dbg "cannot create $devroot/$name ($devno), skipping"
        continue
      }
      dbg "created missing device node $devroot/$name ($devno)"
    fi
    printf '%s\n' "$devroot/$name"
  done < <(dm_device_list "$sysroot")
}

# ---------------------------------------------------------------- 数据分区
# 成功: DATA_OK=1, RESULT_ROOT 指向 U 盘目录
# 失败: DATA_OK=0, RESULT_ROOT=/tmp/klburn-reports
mount_data_partition() {
  DATA_OK=0
  DATA_DEV=""
  RESULT_ROOT="/tmp/klburn-out"

  modprobe exfat      >/dev/null 2>&1 || true
  modprobe vfat       >/dev/null 2>&1 || true
  udevadm settle --timeout=10 >/dev/null 2>&1 || true

  local -a cands=()
  local dev d media

  # 候选一律用 blkid 枚举：Ventoy 的 dm 设备 lsblk 完全看不见，blkid 看得见。
  #
  # 不要试图"挑一个最合适的"再挂 —— 挑不准。
  # Ventoy 下 exFAT 分区会同时以真实分区(sdb1)和 dm 映射(dm-1)两种身份出现，
  # 而真实分区被 device-mapper 以 FMODE_EXCL 独占持有，直接挂会报
  # "Can't open blockdev"，只有挂 dm 映射才行。Rufus 场景下则相反。
  # 所以：把所有候选收集起来，逐个真去挂，谁能挂上且可写就用谁。

  # 来源 0：所有 dm 设备里文件系统是 exfat 的（Ventoy 唯一挂得上的那一个）。
  #
  # 必须排在最前面：Ventoy 下 sdb1 被 dm 独占，永远挂不上，先试它只是白等；
  # Rufus 场景下压根没有 dm 设备，这一轮直接是空的，不影响。
  #
  # 用 blkid -p（低层探测）而不是普通 blkid：普通模式走 /etc/blkid.tab 缓存，
  # 而这些 dm 设备刚被 mknod 出来、缓存里根本没有它们。
  while read -r dev; do
    [[ -n "$dev" ]] || continue
    if [[ "$(blkid -p -s TYPE -o value "$dev" 2>/dev/null)" == "exfat" ]]; then
      cands+=("$dev")
      dbg "dm candidate: $dev (exfat)"
    fi
  done < <(dm_device_nodes)

  # 来源 1：卷标就叫 KLBURN
  while read -r dev; do
    [[ -n "$dev" ]] && cands+=("$dev")
  done < <(blkid -t "LABEL=$DATA_LABEL" -o device 2>/dev/null)

  # 来源 2：live 介质那块盘上的 exFAT
  #   Rufus  -> U 盘的第二分区
  #   Ventoy -> 放 ISO 的那个大 exFAT 分区
  media=" $(live_media_disks | tr '\n' ' ') "
  while read -r dev; do
    [[ -n "$dev" ]] || continue
    d="$(resolve_disk_sysfs "$dev")"
    [[ -n "$d" && "$media" == *" $d "* ]] && cands+=("$dev")
  done < <(blkid -t TYPE=exfat -o device 2>/dev/null)

  # 来源 3：任何可移动盘上的 exFAT
  while read -r dev; do
    [[ -n "$dev" ]] || continue
    d="$(resolve_disk_sysfs "$dev")"
    [[ -n "$d" ]] || continue
    [[ "$(cat "/sys/block/$d/removable" 2>/dev/null)" == "1" ]] && cands+=("$dev")
  done < <(blkid -t TYPE=exfat -o device 2>/dev/null)

  if (( ${#cands[@]} == 0 )); then
    warn "No exFAT partition found on the USB stick."
    return 1
  fi

  local tried=" "
  for dev in "${cands[@]}"; do
    [[ "$tried" == *" $dev "* ]] && continue      # 去重
    tried+="$dev "
    if _try_mount_data "$dev"; then
      return 0
    fi
  done

  warn "Found exFAT partition(s) [${tried# }] but none could be mounted read-write."
  # 一次都挂不上的时候，把现场原样记下来。0.6.0 那次现场只留下一张照片，
  # 光看 "Can't open blockdev" 猜不出到底有哪些块设备、dm 层长什么样。
  _dump_storage_diag
  return 1
}

# 把和"报告落哪"有关的现场信息全部倒进日志。只在挂载失败时调用。
_dump_storage_diag() {
  dbg "--- storage diagnostics begin ---"
  local line
  while read -r line; do dbg "  lsblk: $line"; done \
    < <(lsblk -o NAME,MAJ:MIN,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINT 2>/dev/null)
  while read -r line; do dbg "  blkid: $line"; done < <(blkid 2>/dev/null)
  while read -r line; do dbg "  /sys/block: $line"; done \
    < <(for d in /sys/block/*; do
          [[ -r "$d/dev" ]] && printf '%s %s\n' "$(basename "$d")" "$(cat "$d/dev")"
        done 2>/dev/null)
  while read -r line; do dbg "  dm slaves: $line"; done \
    < <(for d in /sys/block/dm-*; do
          [[ -d "$d" ]] || continue
          printf '%s -> %s\n' "$(basename "$d")" "$(ls "$d/slaves" 2>/dev/null | tr '\n' ' ')"
        done 2>/dev/null)
  while read -r line; do dbg "  /dev/mapper: $line"; done < <(ls -la /dev/mapper 2>/dev/null)
  while read -r line; do dbg "  dm probe: $line"; done \
    < <(for d in $(dm_device_nodes); do
          printf '%s type=%s\n' "$d" "$(blkid -p -s TYPE -o value "$d" 2>/dev/null || echo '?')"
        done 2>/dev/null)
  dbg "--- storage diagnostics end ---"
}

# 试挂一个候选，成功且可写才算数
_try_mount_data() {
  local dev="$1"
  mkdir -p "$DATA_MOUNT"
  umount "$DATA_MOUNT" 2>/dev/null

  if ! mount -t exfat -o rw,uid=0,gid=0,umask=000 "$dev" "$DATA_MOUNT" 2>/dev/null; then
    if ! mount "$dev" "$DATA_MOUNT" 2>/dev/null; then
      dbg "mount $dev failed"
      return 1
    fi
  fi

  # 真写一下确认可写（只读挂载 / 满盘 都要在这里暴露）
  if ! touch "$DATA_MOUNT/.klburn-write-test" 2>/dev/null; then
    dbg "$dev mounted read-only or full"
    umount "$DATA_MOUNT" 2>/dev/null || true
    return 1
  fi
  rm -f "$DATA_MOUNT/.klburn-write-test"

  DATA_DEV="$dev"
  DATA_OK=1
  RESULT_ROOT="$DATA_MOUNT/out"
  mkdir -p "$RESULT_ROOT"
  ok "Data partition: $dev -> $DATA_MOUNT ($(df -h "$DATA_MOUNT" | awk 'NR==2{print $4}') free)"
  return 0
}

unmount_data_partition() {
  [[ "${DATA_OK:-0}" == "1" ]] || return 0
  sync
  umount "$DATA_MOUNT" 2>/dev/null || umount -l "$DATA_MOUNT" 2>/dev/null || true
}

# ---------------------------------------------------------------- 候选盘枚举
# 结果放进全局数组 DISK_CAND[] (path)、DISK_INFO[] (给人看的一行)
# 被排除的放 DISK_EXCLUDED[]（报告里也要说明为什么排除）
scan_disks() {
  DISK_CAND=(); DISK_INFO=(); DISK_EXCLUDED=()
  # DISK_SMART: 要采 SMART 的盘 = 可压测的 + 因已挂载而不压测的真实盘。
  # U 盘和虚拟设备不进这个列表。
  DISK_SMART=()

  lsblk -J -b -O > "$RAW_DIR/lsblk.json" 2>/dev/null || echo '{"blockdevices":[]}' > "$RAW_DIR/lsblk.json"

  local media_list
  media_list="$(live_media_disks | tr '\n' ' ')"
  dbg "live media disks: $media_list"

  local name path size model serial rota tran rm pttype mounted
  while IFS=$'\t' read -r name path size model serial rota tran rm pttype mounted; do
    [[ -n "$name" ]] || continue

    # 排除原因用英文：这些是要打在控制台上的，中文会显示成方块
    local why=""
    case "$name" in
      # 理由要分开写。这块屏幕是操作员决定"要不要擦这些盘"时唯一的依据，
      # 一条理由明显对不上（比如软驱被说成"software RAID device"），
      # 他就会开始怀疑整张排除表 —— 而这张表恰恰是防止写穿启动盘的最后一道人工关。
      # QEMU 端到端跑出来的截图里就是这么写的，一眼看出不对。
      loop*)        why="loopback device" ;;
      ram*|zram*)   why="RAM disk" ;;
      sr*)          why="optical drive" ;;
      fd*)          why="floppy drive" ;;
      dm-*)         why="device-mapper device" ;;
      md*)          why="software RAID device" ;;
    esac
    [[ -z "$why" && " $media_list " == *" $name "* ]] && why="the KLBurn USB stick itself"
    [[ -z "$why" && "$rm" == "1" ]]                   && why="removable device (USB)"
    [[ -z "$why" && "$mounted" != "0" ]]              && why="has a mounted partition"
    [[ -z "$why" && ( -z "$size" || "$size" == "0" || "$size" == "-" ) ]] && why="zero capacity"

    local human_size
    human_size="$(numfmt --to=iec --suffix=B "${size:-0}" 2>/dev/null || echo "$size")"

    if [[ -n "$why" ]]; then
      DISK_EXCLUDED+=("$path|$human_size|$model|$why")
      dbg "exclude $path: $why"
      # 已挂载的是真实盘，不压测但报告里要有它的 SMART
      [[ "$why" == "has a mounted partition" ]] && DISK_SMART+=("$path")
    else
      DISK_CAND+=("$path")
      DISK_INFO+=("$path|$human_size|$model|$serial|$rota|$tran|$pttype")
      DISK_SMART+=("$path")
    fi
  done < <(jq -r -f "$KLB_LIB/disks.jq" "$RAW_DIR/lsblk.json" 2>/dev/null)

  info "Disks: ${#DISK_CAND[@]} testable, ${#DISK_EXCLUDED[@]} excluded"
}

# ---------------------------------------------------------------- 破坏性写确认
# 返回 0 = 用户确认，可以写；返回 1 = 跳过硬盘压测
# fbterm 只包住确认界面，结束后回到原来的 Linux 控制台。
# 不使用终端进程的退出码作为授权：只有子进程完成两道确认后写出的凭据才有效。
disk_confirm_console() {
  local timeout="$1" session rc=1 terminal_rc=0
  DISK_SKIP_REASON="中文确认界面未完成，跳过破坏性硬盘测试"
  session="$(mktemp -d /tmp/klburn-confirm.XXXXXX)" || return 1
  if ! (umask 077; declare -p DISK_CAND DISK_INFO DISK_EXCLUDED MAIN_LOG > "$session/state"); then
    rmdir "$session" 2>/dev/null || true
    return 1
  fi
  # 独立 HOME 不读取现场用户的 fbterm 配置/输入法，不改变全局 locale 或字体。
  # 总超时是两道原有倒计时外加启动余量，异常退出不能留下无人值守的终端。
  fbterm_configure
  KLBURN_FBTERM_VT="$(tty)" HOME="$session" LC_ALL=C.UTF-8 timeout --foreground --kill-after=5s "$(( timeout + 75 ))" \
    "${KLB_FBTERM_CMD[@]}" /bin/bash /opt/klburn/disk-confirm-console.sh "$session" "$timeout" \
    <> /proc/self/fd/0 || terminal_rc=$?
  # 重新打开 stdin 创建独立的 open file description；dup/子 shell 仍会共享状态。
  # FbTerm 对 dup(stdin) 设置 O_NONBLOCK 且不恢复，不能让它污染主流程收尾菜单。
  # FbTerm 1.7 的 Screen 析构会发送 ESC[9;10]，重新启用十分钟熄屏。
  # 无论确认成功、拒绝还是终端异常，都恢复主流程原有的不熄屏策略。
  setterm -blank 0 -powersave off 2>/dev/null || true
  setterm -cursor on 2>/dev/null || true
  if (( terminal_rc == 0 )) && [[ -f "$session/result" ]] && [[ "$(< "$session/result")" == confirmed ]]; then
    rc=0
  else
    DISK_SKIP_REASON="中文确认界面未完成，跳过破坏性硬盘测试"
    [[ ! -f "$session/reason" ]] || DISK_SKIP_REASON="$(< "$session/reason")"
    warn "Disk confirmation not completed; destructive disk testing is SKIPPED."
  fi
  rm -f -- "$session/state" "$session/started" "$session/result" "$session/reason" "$session/.fbtermrc"
  rmdir -- "$session" 2>/dev/null || true
  return "$rc"
}

# 每条记录只占一行，盘名、序列号优先于型号。先按显示列宽排版，再由外层着色。
_disk_table() {
  python3 - "$1" "$2" "${#DISK_INFO[@]}" 3< <(printf '%s\n' "${DISK_INFO[@]}" "${DISK_EXCLUDED[@]}") <<'PY'
import os, sys, unicodedata
width, zh, count = map(int, sys.argv[1:])
width -= 3  # left rail and indentation

def fit(value, limit):
    text = ""
    for ch in value:
        if not ch.isprintable() or (not zh and not ch.isascii()):
            continue
        size = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        if size > limit:
            break
        limit -= size
        text += ch
    return text + " " * limit

lines = [s.rstrip("\n").split("|") for s in os.fdopen(3)]
device = min(max(14, max(len(row[0]) for row in lines)), 20)
serial = min(20, width - device - 30)
model = min(26, width - device - serial - 25)
sizes = [device, 7, model, serial, width - device - serial - model - 11]

def row(style, values):
    print(style + " ".join(fit(v, n) for v, n in zip(values, sizes)).rstrip())

row("H", ("设备", "容量", "型号", "序列号", "分区表") if zh else
         ("DEVICE", "SIZE", "MODEL", "SERIAL", "PARTITION"))
for path, size, name, sn, _, _, pt in lines[:count]:
    blank = pt in ("none", "-")
    if blank:
        flag = "无分区表" if zh else "none"
    else:
        flag = (pt + " 已有数据") if zh else (pt + " HAS DATA")
    row("B" if blank else "D", (path, size, name, sn, flag))

reasons = {
    "loopback device": "回环设备", "RAM disk": "内存盘", "optical drive": "光驱",
    "floppy drive": "软驱", "device-mapper device": "映射设备", "software RAID device": "软件阵列",
    "the KLBurn USB stick itself": "KLBurn 启动盘", "removable device (USB)": "可移动设备",
    "has a mounted partition": "存在已挂载分区", "zero capacity": "容量为零",
}
for path, size, _, why in lines[count:]:
    reason = reasons.get(why, why) if zh else why
    label = "已排除" if zh else "EXCLUDED"
    print("E" + fit(f"{label}  {path}  {size}  {reason}", width).rstrip())
PY
}

# 两关共用已排版的清单。预留提示行、回车换行与确认结果行，超高时再给摘要留一行。
_disk_frame() {
  local head_breaks="${disk_head//[!$'\n']/}" foot_breaks="${disk_foot//[!$'\n']/}"
  local limit=$(( ${ROWS:-25} - ${#head_breaks} - ${#foot_breaks} - 5 ))
  local total="${#disk_rows[@]}" hidden=0
  (( limit > 0 )) || return 1
  viewer=""
  if (( total > limit )); then
    limit=$((limit - 1))
    hidden=$((total - limit))
    viewer=_disk_view
  fi
  if (( UI_PINNED )) || [[ -t 1 ]]; then screen_home; screen_end; fi
  printf '%s\n' "$disk_head"
  if (( limit )); then printf '%s\n' "${disk_rows[@]:0:limit}"; fi
  if (( hidden )); then
    if (( zh )); then
      printf '  ... 另有 %d 块盘，按 [v] 分页查看全部列表\n' "$hidden"
    else
      printf '  ... %d more disks. Press [v] to view all pages.\n' "$hidden"
    fi
  fi
  if (( UI_PINNED )); then
    local used=$((${#head_breaks} + ${#foot_breaks} + 2 + (total < limit ? total : limit) + (hidden > 0)))
    while (( used < ${ROWS:-25} - 1 )); do printf '%s\n' "${PC[eol]}"; used=$((used+1)); done
  fi
  printf '%s\n' "$disk_foot"
}

_disk_view() {
  local deadline="$1" remaining key pos page_size=$(( ${ROWS:-25} - 5 ))
  local total="${#disk_rows[@]}"
  for ((pos=0; pos<total; pos+=page_size)); do
    remaining=$((deadline - $(date +%s)))
    (( remaining > 0 )) || return 1
    if (( UI_PINNED )) || [[ -t 1 ]]; then screen_home; screen_end; else printf '\n'; fi
    printf '%s%s%s  [%d/%d]\n' "$c_rail_bad" "$page_title" "$C_RST" \
      "$((pos / page_size + 1))" "$(((total + page_size - 1) / page_size))"
    printf '%s\n' "$table_head" "${disk_rows[@]:pos:page_size}"
    if (( UI_PINNED )); then
      local used=$((2 + (total - pos < page_size ? total - pos : page_size)))
      while (( used < ${ROWS:-25} - 1 )); do printf '%s\n' "${PC[eol]}"; used=$((used+1)); done
      if (( zh )); then _ui_bottom "$w" "  回车或 [v] 翻页，末页返回确认  [q] 返回  [${remaining}s]"
      else _ui_bottom "$w" "  ENTER/[v] next or finish  [q] return  [${remaining}s]"; fi
    elif (( zh )); then
      printf '  回车或 [v] 翻页，末页返回确认  [q] 返回  [%ds] ' "$remaining"
    else
      printf '  ENTER/[v] next or finish  [q] return  [%ds] ' "$remaining"
    fi
    IFS= read -r -s -t "$remaining" -n 1 key || return 1
    case "$key" in
      q|Q) break ;;
      ''|v|V) ;;
      *) return 1 ;;
    esac
  done
  (( UI_PINNED )) || printf '\n'
  _disk_frame
}

_disk_trim_answer() {
  local s="$1"
  s="${s#"${s%%[! ]*}"}"
  printf '%s' "${s%"${s##*[! ]}"}"
}

confirm_disk_write() {
  ui_stage_end
  local timeout="${1:-120}"

  if (( ${#DISK_CAND[@]} == 0 )); then
    return 1
  fi

  if [[ "${KLB_DISK_CJK:-0}" != 1 && "${TERM:-}" == linux && -t 0 && -t 1 && -c /dev/fb0 ]] \
      && [[ "${KLBURN_LANG:-zh}" == zh ]] \
      && command -v fbterm >/dev/null 2>&1 \
      && [[ -r /usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc ]]; then
    disk_confirm_console "$timeout"
    return $?
  fi

  local w rail='|' BRAND_COMPACT=1 zh=0 legacy=0 UI_PINNED=0
  local c_rail_bad="$C_RED$C_BLD" c_bri="${PC[bright]:-$C_BLD}"
  local disk_head disk_foot table_head page_title viewer prompt final_prompt rec color
  local -a disk_rows=() table=()
  w="$(panel_width)"
  if (( COLS >= 60 && COLS < w )); then w="$COLS"; fi
  if ui_is_unicode; then rail='▎'; UI_PINNED=1; fi
  ui_is_cjk && zh=1
  # 未指定语言的旧独立入口保留双语安全警告。
  if [[ -z "${KLBURN_LANG:-}" ]] && ui_is_unicode; then legacy=1; fi
  mapfile -t table < <(_disk_table "$w" "$zh")
  (( ${#DISK_CAND[@]} == ${#DISK_INFO[@]} &&
     ${#table[@]} == 1 + ${#DISK_INFO[@]} + ${#DISK_EXCLUDED[@]} )) || return 1
  table_head="$C_CYN$rail  ${table[0]:1}$C_RST"
  for rec in "${table[@]:1}"; do
    case "${rec:0:1}" in
      E) color="$C_GRN" ;;
      D) color="$C_YEL" ;;
      B) color="$C_CYN" ;;
    esac
    disk_rows+=("$color$rail  ${rec:1}$C_RST")
  done
  page_title="WARNING: DESTRUCTIVE DISK TEST"
  (( zh )) && page_title="警告：破坏性硬盘写入确认"
  disk_head="$(
    brand_bar "$w" "DISK STRESS CONFIRM"
    if (( zh || legacy )); then
      printf '%s%s  警告：破坏性硬盘写入确认%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  测试将直接向下列目标硬盘写入数据，覆盖原有内容！%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  写入测速阶段就会覆盖数据，无需等到硬盘压力测试。%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  测试导致数据丢失，一切损失由测试者负责。%s\n' "$c_rail_bad" "$rail" "$C_RST"
    fi
    if (( zh )); then
      printf '%s%s  默认跳过。请先备份数据，核对目标硬盘。%s\n' "$C_YEL" "$rail" "$C_RST"
      printf '%s%s 待写入目标硬盘清单（%d 块，另排除 %d 块）%s\n' "$C_CYN" "$rail" "${#DISK_CAND[@]}" "${#DISK_EXCLUDED[@]}" "$C_RST"
    else
      printf '%s%s  WARNING: DESTRUCTIVE DISK TEST%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  Direct writes overwrite the listed target disks.%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  Benchmark writes start BEFORE the disk stress test.%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  The test causes data loss. You bear all resulting losses.%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  Default is to SKIP. Back up important data first.%s\n' "$C_YEL" "$rail" "$C_RST"
      printf '%s%s TARGET DISKS TO BE OVERWRITTEN (%d, %d excluded)%s\n' "$C_CYN" "$rail" "${#DISK_CAND[@]}" "${#DISK_EXCLUDED[@]}" "$C_RST"
    fi
    printf '%s\n' "$table_head"
    box_rule "$w"
  )"

  # ---------------- 第 1 关：打 y 或 yes 再回车 ----------------
  #
  # ⚠️ **两关认的写法从 1.10.1 起完全一样**（用户 2026-08-13 指定）：
  #    `y` 或 `yes`，不分大小写，前后空格无所谓，**都要按回车**。
  #
  #    1.9.9 那版第一关故意只认完整的 `yes`，理由是"放宽成单个字母就等于把
  #    手滑碰到 y 变成一次真擦盘"。那个理由在当时成立，是因为**第二关那时候
  #    是单键读**（按下 y 的一瞬间就开始擦）。1.9.9 自己已经把第二关改成整行读了
  #    —— 现在光碰一下 y 什么都不会发生，还得按回车；而且后面还有一整关。
  #    真正拦住手滑的是"要回车"和"有两关"，不是"第一关必须多打两个字母"。
  #    留着两关不一样，换来的是现场每次都要想一下这一屏该打哪个 ——
  #    而这正是 1.9.8 那次现场反馈的原话。
  #
  #    ⚠️ 放宽的**只有认哪些字符串**。两关都要回车、两关都在、默认全是跳过，
  #      这三条一个都没动，test-hw-checks 和 mutate 里各有断言钉着。
  if (( zh )); then
    prompt="  输入 y 或 yes 继续 >"
    final_prompt="  输入 y 或 yes 确认覆盖 >"
    disk_foot="$(box_rule "$w"
      printf '  %s输入 y 或 yes 并按回车，进入最终确认。%s\n' "$c_bri" "$C_RST"
      printf '  直接回车、其他输入或 %d 秒超时均跳过。\n' "$timeout")"
  else
    prompt="  Type y or yes to continue >"
    final_prompt="  Type y or yes to ERASE >"
    disk_foot="$(box_rule "$w"
      printf '  %sType  y  or  yes  and press ENTER to continue.%s\n' "$c_bri" "$C_RST"
      printf '  ENTER alone, other input or %ds timeout: SKIP.\n' "$timeout")"
  fi
  _disk_frame || return 1
  local answer=""
  if ! read_line_countdown answer "$timeout" "$prompt" "$viewer"; then
    warn "No input for ${timeout}s - skipping disk stress test."
    DISK_SKIP_REASON="等待 ${timeout}s 无人确认，按默认跳过（硬盘信息已采集）"
    return 1
  fi

  # 只忽略首尾 ASCII 空格。制表符和中间的空格都不授权。
  local norm; norm="$(_disk_trim_answer "$answer")"
  if [[ "${norm,,}" != "y" && "${norm,,}" != "yes" ]]; then
    if [[ -z "$norm" ]]; then
      info "Skipped by operator (ENTER)."
      DISK_SKIP_REASON="现场选择跳过（直接回车），硬盘信息已采集"
    else
      warn "Input was '${answer}', not y/yes - skipping disk stress test."
      DISK_SKIP_REASON="现场输入的是 '${answer}' 而非 y/yes，按默认跳过（硬盘信息已采集）"
    fi
    return 1
  fi

  # ---------------- 第 2 关：最终警告面板 ----------------
  #
  # ⚠️ 必须**整屏重画**：两屏内容加起来超过 44 行，若接着第 1 关往下打，
  #    终端会滚动，把 H2+ 顶栏顶出屏幕，提示行也被挤到最底一行
  #    （fbterm 像素闸 2026-12 抓到的 shot-disk-confirm-final 就是这么回来的）。
  #    清屏 + 重画顶栏，两种输入模式（TTY 走 ESC、串口走换行）都安全。
  disk_head="$(
    brand_bar "$w" "DISK STRESS CONFIRM"
    box_rule "$w"
    if (( zh || legacy )); then
      printf '%s%s 最终警告（将覆盖 %d 块目标盘）%s\n' "$c_rail_bad" "$rail" "${#DISK_CAND[@]}" "$C_RST"
      printf '%s%s  目标硬盘上的原有数据将被覆盖，此操作无法撤销！%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  请确认重要数据已备份，再继续测试。%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  测试导致数据丢失，一切损失由测试者负责。%s\n' "$c_rail_bad" "$rail" "$C_RST"
    fi
    if (( ! zh )); then
      printf '%s%s FINAL WARNING: %d TARGET DISKS%s\n' "$c_rail_bad" "$rail" "${#DISK_CAND[@]}" "$C_RST"
      printf '%s%s  Overwriting target disks CANNOT be undone!%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  Back up all important data before proceeding.%s\n' "$c_rail_bad" "$rail" "$C_RST"
      printf '%s%s  The test causes data loss. You bear all resulting losses.%s\n' "$c_rail_bad" "$rail" "$C_RST"
    fi
    printf '%s\n' "$table_head"
    box_rule "$w"
  )"
  # ⚠️ 两关的操作方式必须**一模一样**：都是打字 + 回车。
  #
  # 1.9.8 之前第一关是"打 yes 再回车"，第二关却是**单键**（`[y]` / `[n]`，
  # 按下去立刻执行）。现场的反馈是"第一遍 yes 没毛病，第二遍不知道该打 y
  # 还是 yes"—— 同一件事在相邻两屏上换了两种交互，这本身就是个坑。
  # 而且第二关按下 y 的那一瞬间就开始擦盘，**连反悔的余地都没有**；
  # 第一关反而更稳妥。所以统一成第一关那种：
  #   * 打 y 或者 yes（不分大小写、前后空格无所谓）再回车 -> 擦
  #   * 别的什么都不擦：打错（yas / ye / n）、直接回车、超时
  # `[n]` 那一项也去掉了 —— "不擦"是默认动作，不需要专门给它一个按键，
  # 列出来反而让人以为"必须选一个"。
  local answer2="" final_timeout=60
  disk_foot="$(box_rule "$w"
    if (( zh )); then
      printf '  %s输入 y 或 yes 并按回车，授权覆盖数据并继续测试。%s\n' "$c_bri" "$C_RST"
      printf '  直接回车、其他输入或 %d 秒超时均跳过。\n' "$final_timeout"
    else
      printf '  Type y or yes and press ENTER to authorize overwriting.\n'
      printf '  ENTER alone, other input or %ds timeout: SKIP.\n' "$final_timeout"
    fi)"
  _disk_frame || return 1
  if (( ! UI_PINNED )); then final_prompt="${C_RED}${C_BLD}${final_prompt}${C_RST}"; fi
  if ! read_line_countdown answer2 "$final_timeout" \
       "$final_prompt" "$viewer"; then
    warn "Final confirmation timed out - skipping disk stress test."
    DISK_SKIP_REASON="最终确认面板等待 ${final_timeout}s 无响应，自动跳过（硬盘信息已采集）"
    return 1
  fi

  local norm2; norm2="$(_disk_trim_answer "$answer2")"
  if [[ "${norm2,,}" == "y" || "${norm2,,}" == "yes" ]]; then
    ok "Disk stress test confirmed by operator."
    return 0
  fi

  if [[ -z "$norm2" ]]; then
    info "Skipped at final confirmation (ENTER)."
    DISK_SKIP_REASON="现场在最终确认面板直接回车跳过（硬盘信息已采集）"
  else
    warn "Input was '${answer2}', not y/yes - skipping disk stress test."
    DISK_SKIP_REASON="现场在最终确认面板输入的是 '${answer2}' 而非 y/yes，按默认跳过（硬盘信息已采集）"
  fi
  return 1
}
