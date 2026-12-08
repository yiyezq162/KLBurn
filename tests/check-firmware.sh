#!/usr/bin/env bash
#
# 固件对账：盘里的关键驱动要的固件，一个都不能少。
#
#     ./tests/check-firmware.sh
#     ./tests/check-firmware.sh --rootfs /home/li/klburn-build/rootfs
#
# 为什么单独立一条、而且**不在 run-all.sh 里**：它要对着一个**已经构建出来的
# rootfs** 查，没构建过就无从查起。定位和 e2e-qemu.sh 一样 —— 构建完之后跑。
#
# 它守的是什么：
#
#   Ubuntu 的 live-server 镜像把 linux-firmware 的文件**剪掉了**（dpkg 说装了
#   500 多 MB，磁盘上只剩 118MB / 140 个文件，连 .list 都删了）。剪掉之后，
#   bnx2x（Broadcom 10G，Dell R6x0 / HP Gen8-9 上到处都是）这类**必须加载固件
#   才能起来**的驱动直接起不来 —— 一台有 4 个网口的机器，`ip link` 里一个物理口
#   都看不到，collect_nic 只能判 WARN「无物理口」。
#   **报告上写着这台机器没网卡，而它明明有四个。**
#
#   这种缺失没有任何报错会指出来：驱动加载失败只在 dmesg 里留一行
#   "Direct firmware load for bnx2x/... failed"，采集正常、报告正常、结论正常，
#   只是硬件凭空少了一块。所以要有人对着账本一项一项点。
#
# 做法：对盘里每个关键驱动跑 `modinfo -F firmware`（问驱动自己要什么，
# 不是查资料猜），再逐个去 <rootfs>/lib/firmware 下找。
# 驱动本身不需要固件（in-tree 自带、或者固件烧在卡上，如 mlx5）就自动 0 项通过，
# 不用维护"哪些不需要"的名单 —— 那种名单会随内核升级悄悄过期。
#
set -uo pipefail

for tool in readelf modinfo python3; do
  command -v "$tool" >/dev/null 2>&1 || { printf '缺少验收工具 %s，不能开始对账\n' "$tool" >&2; exit 2; }
done

# 在 rootfs 内解析绝对符号链接；宿主机的 test -e 会错误地跟到宿主 /etc。
rootfs_exists() {
  python3 - "$ROOTFS" "$1" <<'PY'
import os,sys
root=os.path.abspath(sys.argv[1]);pending=sys.argv[2].split('/');parts=[];links=0
while pending:
    part=pending.pop(0)
    if part in ('','.') :continue
    if part=='..':
        if parts:parts.pop()
        continue
    candidate=os.path.join(root,*parts,part)
    if os.path.islink(candidate):
        links+=1
        if links>40:sys.exit(1)
        target=os.readlink(candidate)
        if target.startswith('/'):parts=[]
        pending=target.split('/')+pending
    else:parts.append(part)
sys.exit(0 if os.path.exists(os.path.join(root,*parts)) else 1)
PY
}

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

ROOTFS="${KLBURN_ROOTFS:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rootfs) ROOTFS="$2"; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
  shift
done
if [[ -z "$ROOTFS" ]]; then
  ROOTFS="${KLBURN_WORK:-$HOME/klburn-build}/rootfs"
fi

PASS=0; FAIL=0
ok()  { printf '  \033[32mOK\033[0m   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }

# 断言函数名打错不能静悄悄地过去（§11-13"断言悄悄停止计数"的同款病）
command_not_found_handle() {
  # ⚠️ 不能在这里改 FAIL：handler 跑在 fork 出来的子进程里，加了也加不到父进程头上，
  #    屏幕红一条、汇总还是"失败 0 项"。直接把整个套件干掉，让退出码非零。
  printf "  \033[31mFAIL\033[0m 调用了不存在的命令 %s —— 多半是断言函数名打错了，\n" "$1"
  printf "       这条断言根本没跑。中止本套件。\n"
  kill -TERM $$
  return 127
}

if [[ ! -d "$ROOTFS" ]]; then
  printf '  \033[0;33m跳过：没有已构建的 rootfs（%s）\033[0m\n' "$ROOTFS"
  printf '  先构建一次：sudo KLBURN_WORK=... ./build/build-iso.sh\n'
  printf '通过 %d 项，失败 %d 项\n' 0 0
  exit 0
fi
command -v modinfo >/dev/null 2>&1 || { echo "缺少 modinfo（apt install kmod）" >&2; exit 2; }

FWDIR="$ROOTFS/lib/firmware"

# ================================================================
# 关键驱动清单
# ================================================================
# 只列**服务器上真会插的东西**：网卡、FC HBA、阵列卡 / HBA、板载与独立显示。
# NVIDIA 不在这里 —— 它走 vendor/ 里的闭源驱动，GSP 固件是驱动自己铺的
# （chroot-setup.sh 里另有一条断言盯着那份）。
#
# 不需要固件的驱动留在表里是**故意的**：这样"某天内核升级后它开始需要固件了"
# 会当场跑红，而不是等到现场发现少了一块网卡。
DRIVERS=(
  # ---- 以太网 ----
  bnx2x      # Broadcom NetXtreme II 10G —— 缺固件驱动根本起不来
  tg3        # Broadcom NetXtreme 1G（板载最常见）
  bnxt_en    # Broadcom NetXtreme-E 25/100G
  ice        # Intel E810 25/100G —— 缺 DDP 包会降级进 safe mode
  i40e       # Intel X710/XL710
  ixgbe      # Intel 82599 / X520 / X550
  igb igc e1000e
  qede       # Marvell/QLogic FastLinQ 以太网
  qed        # ↑ 的公共层，固件在这一层
  be2net     # Emulex/Broadcom OneConnect
  cxgb4      # Chelsio T4/T5/T6
  nfp        # Netronome Agilio
  mlx5_core  # Mellanox CX-4 及以后（固件烧在卡上 flash 里）
  mlx4_core  # Mellanox CX-3
  # ---- FC HBA ----
  qla2xxx    # QLogic
  lpfc       # Emulex
  bfa        # Brocade
  # ---- 阵列卡 / HBA ----
  megaraid_sas mpt3sas mpi3mr smartpqi aacraid hpsa
)

# ⚠️ **显示驱动不能放进上面那张表。**
#
# 上面那套"MODULE_FIRMWARE 声明了什么，盘里就得有什么"对网卡/HBA 成立
# （实测 852 项里网卡一个不缺），对显卡**不成立**：amdgpu 声明了 584 个固件，
# 而 Ubuntu 的 linux-firmware 本来就只发其中 574 个 —— 少的那 10 个
# （ip_discovery.bin / *_cap.bin / *_mes.bin）要么是从显存里读的、要么上游没发。
# ast 的 ast_dp501_fw.bin 同理，Debian/Ubuntu 从来不发。
#
# 拿声明当账本去对，只会得到 3 条永远红着的假警报，然后逼着人把守卫关掉。
#
# 我们真正要守的不是"声明的都在"，而是**"我们的剪裁没有把本来有的剪掉"**
# （1.5.0 就是这么把 amdgpu 整个目录剪没的：模块还在、固件没了，
#  装了 AMD 独显的机器屏幕点不亮，而且全程零报错）。
# 所以显示驱动改成查**目录在不在、文件数够不够**。
FW_DIRS_MUST_EXIST=(
  "amdgpu|400"    # AMD 独显（Ubuntu 发 570+ 个文件，卡在 400 留足上游增删的余量）
  "radeon|100"    # 老 AMD 卡
)

# ================================================================
# 1. 内核目录：有且只有一个
# ================================================================
mapfile -t KDIRS < <(find "$ROOTFS/lib/modules" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
if (( ${#KDIRS[@]} == 1 )); then
  ok "rootfs 里有且只有一个内核（$(basename "${KDIRS[0]}")）"
else
  bad "rootfs/lib/modules 下有 ${#KDIRS[@]} 个内核目录，应该只有 1 个：$(printf '%s ' "${KDIRS[@]##*/}")"
fi
(( ${#KDIRS[@]} )) || { printf '通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"; exit 1; }
KDIR="${KDIRS[0]}"
KVER="$(basename "$KDIR")"

echo
echo "=== rootfs: $ROOTFS"
echo "=== 内核:   $KVER"
echo "=== 固件:   $(find "$FWDIR" -type f 2>/dev/null | wc -l) 个文件, $(du -sh "$FWDIR" 2>/dev/null | cut -f1)"
echo

# 固件在不在。linux-firmware 可能按 .zst / .xz 压缩发布，内核两种都能直接读，
# 所以三个名字任意一个在就算数。用 -e 不用 -L：符号链接指向的目标也必须真存在
# （intel/ice/ddp/ice.pkg 就是个符号链接，断了和没有是一回事）。
fw_present() {
  local f="$1"
  [[ -e "$FWDIR/$f" || -e "$FWDIR/$f.zst" || -e "$FWDIR/$f.xz" ]]
}

# ================================================================
# 2. 逐个驱动对账
# ================================================================
total_need=0; total_miss=0; miss_drivers=()
for drv in "${DRIVERS[@]}"; do
  ko="$(find "$KDIR" -name "$drv.ko" -o -name "$drv.ko.*" 2>/dev/null | head -1)"
  if [[ -z "$ko" ]]; then
    bad "$drv：内核里根本没有这个模块（层选错了？）"
    continue
  fi

  mapfile -t need < <(modinfo -F firmware "$ko" 2>/dev/null | sed '/^$/d' | sort -u)
  total_need=$(( total_need + ${#need[@]} ))

  miss=()
  for f in "${need[@]}"; do
    fw_present "$f" || miss+=("$f")
  done
  total_miss=$(( total_miss + ${#miss[@]} ))

  if (( ${#miss[@]} == 0 )); then
    ok "$drv：需要 ${#need[@]} 个固件，缺 0 个"
  else
    miss_drivers+=("$drv")
    bad "$drv：需要 ${#need[@]} 个固件，缺 ${#miss[@]} 个 -> ${miss[*]}"
  fi
done

echo
# ================================================================
# 3. 总账
# ================================================================
# 分驱动的断言已经能定位到人，这条是"总数"的结构性快照：
# 剪裁固件时手一抖多删一个目录，这里一定跑红。
if (( total_miss == 0 )); then
  ok "总账：${#DRIVERS[@]} 个关键驱动共需要 $total_need 个固件，缺 0 个"
else
  bad "总账：共需要 $total_need 个固件，缺 $total_miss 个（涉及 ${miss_drivers[*]}）"
fi

# 显示驱动：查目录在不在、文件数够不够（理由见上面 FW_DIRS_MUST_EXIST 那段）
for entry in "${FW_DIRS_MUST_EXIST[@]}"; do
  d="${entry%%|*}"; want="${entry#*|}"
  n="$(find "$FWDIR/$d" -type f -o -type l 2>/dev/null | grep -c . || true)"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  if (( n >= want )); then
    ok "$d 固件目录在（$n 个文件，下限 $want）"
  else
    bad "$d 固件目录只有 $n 个文件（下限 $want）—— 是不是又被 FIRMWARE_PRUNE 剪了？
       模块还在、固件没了的表现是：装了这类显卡的机器屏幕点不亮，而且全程零报错。"
  fi
done

# 板载显示芯片：ast（AST2400/2500/2600）和 mgag200 是服务器上最常见的两个，
# 现在**都不需要固件**。列在这里是为了万一哪天内核改成要固件了能当场发现 ——
# 那时候这两条会从"0 项"变成"缺 N 项"。
for drv in ast mgag200; do
  ko="$(find "$KDIR" -name "$drv.ko" -o -name "$drv.ko.*" 2>/dev/null | head -1)"
  if [[ -z "$ko" ]]; then
    bad "$drv：内核里没有这个模块（板载显示会点不亮）"
    continue
  fi
  # ast 声明了 ast_dp501_fw.bin，但那是 DP501 转接芯片专用、Ubuntu 从来不发，
  # 绝大多数服务器用不到。所以只确认模块在，不对账它声明的固件。
  ok "$drv：板载显示模块在（不对账其声明的固件，Ubuntu 不发那几个）"
done

# ---- 平台驱动：CPU 温度 / 内存 ECC / BMC ----
#
# 这几个不需要任何固件，但**缺一个就有一整块报告字段变成空白**，而且是
# 静默的：没有报错，只是报告上"峰值温度"或"ECC 计数"那一格没有数。
#
# 1.8.0 加这一组的由头是现场问"海光 C86 要不要额外加芯片组驱动"。
# 拿三台海光的真机数据核对下来：**不需要**，k10temp / amd64_edac /
# edac_mce_amd 都在内核里、都正常绑上了（7380 读到 8 个温度域，
# 逐 DIMM 的 ECC 计数也出得来）。lspci 里那些"没有驱动"的
# Data Fabric / PCIe Dummy Host Bridge，在任何 AMD/海光平台上都没有驱动，
# 不是缺驱动。
#
# 结论既然是"已经齐了"，就得有东西钉住它 —— 否则哪天换内核或改了
# LAYER_EXCLUDE_PATTERNS 把 installer.generic 层剪掉，这些模块一起没了，
# 表现只是"海光机器的报告里没有温度"，没人会往驱动上想。
#
# 海光 C86 各代（7380 / C86-3G OPN3350 实测都是 family 24 model 2）
# 走的是和 AMD 完全同一套：k10temp + amd64_edac。没有单独的"海光芯片组驱动"。
PLATFORM_MODULES=(
  "k10temp|AMD/海光 CPU 温度（缺了海光机器报告里没有峰值温度）"
  "amd64_edac|AMD/海光 内存 ECC 计数（缺了 verify_ecc 只能判 SKIP）"
  "edac_mce_amd|AMD/海光 MCE 解码"
  "coretemp|Intel CPU 温度"
  "ipmi_si|BMC 接口（缺了整块 IPMI 采集和 SEL 判定都没了）"
  "ipmi_devintf|BMC 字符设备"
)
for entry in "${PLATFORM_MODULES[@]}"; do
  m="${entry%%|*}"; why="${entry#*|}"
  if find "$KDIR" \( -name "$m.ko" -o -name "$m.ko.*" \) 2>/dev/null | grep -q .; then
    ok "平台驱动 $m 在（$why）"
  else
    bad "平台驱动 $m 不在内核里 —— $why"
  fi
done
# Intel 的 EDAC 按平台分了好几个模块，有一个就行（不同代 CPU 用不同的那个）
if find "$KDIR" \( -name "i10nm_edac.ko*" -o -name "skx_edac.ko*" -o -name "sb_edac.ko*" \) \
     2>/dev/null | grep -q .; then
  ok "Intel EDAC 驱动至少有一个在（i10nm / skx / sb）"
else
  bad "Intel EDAC 驱动一个都不在 —— Intel 机器的内存 ECC 计数会全空"
fi

# 需要固件的驱动数不能是 0 —— 那说明 modinfo 没真跑起来（比如 .ko.zst 读不了），
# 于是每个驱动都"需要 0 个、缺 0 个"，一路全绿。这正是本项目最恨的那种绿。
if (( total_need > 0 )); then
  ok "modinfo 真读出了固件依赖（$total_need 项），不是全空跑绿"
else
  bad "所有驱动都读出 0 个固件依赖 —— modinfo 多半没能读 .ko.zst，这轮等于没检查"
fi

# CPU 微码：不属于任何驱动的 MODULE_FIRMWARE，但缺了会让本该被微码修掉的
# 勘误在压测时冒出来，然后被记成"硬件不稳定"。
for d in intel-ucode amd-ucode; do
  if [[ -d "$FWDIR/$d" ]] && [[ -n "$(ls -A "$FWDIR/$d" 2>/dev/null)" ]]; then
    ok "CPU 微码 $d 在（$(find "$FWDIR/$d" -type f | wc -l) 个文件）"
  else
    bad "CPU 微码 $d 缺失"
  fi
done

# ================================================================
# 4. PCI / USB ID 库不能太旧
# ================================================================
# 库旧了不会有任何报错，只是新卡在 lspci 里显示成 "Device 2335" ——
# 而网卡型号（nic_pci_model）和阵列卡型号（collect_raid）都是按总线地址从
# lspci 反查的，库一旧整条链就断了，报告上"这台机器装了什么卡"直接失真。
#
# 卡"两年"这条线：pci.ids 每周都在更新，落后两年意味着中间整整两代新硬件
# 都认不出来。noble 自带的那份就停在 2024-03-31，构建时不覆盖的话必然跑红。
#
# 比的是**本机今天的日期**，不是 ISO 里记的构建日期 —— 后者是这次构建自己写的，
# 拿它当基准等于自己给自己打分。
ids_age_days() {          # ids_age_days <文件> -> 距今天多少天；读不出来给空
  local f="$1" d
  d="$(awk -F'Date:[[:space:]]*' '/^#[[:space:]]*Date:/{print $2; exit}' "$f" 2>/dev/null)"
  [[ -n "$d" ]] || return 0
  local epoch; epoch="$(date -d "$d" +%s 2>/dev/null)" || return 0
  printf '%s' $(( ( $(date +%s) - epoch ) / 86400 ))
}
for ids in pci.ids usb.ids; do
  f="$ROOTFS/usr/share/misc/$ids"
  if [[ ! -f "$f" ]]; then
    bad "$ids 在盘里根本不存在（lspci 会连厂商名都报不出来）"
    continue
  fi
  age="$(ids_age_days "$f")"
  if [[ -z "$age" ]]; then
    # usb.ids 的头里不一定有 Date: 行，取不到就只确认它非空，不硬判
    if [[ -s "$f" ]]; then
      ok "$ids 在盘里（头部没有日期行，只确认非空）"
    else
      bad "$ids 是空文件"
    fi
  elif (( age <= 730 )); then
    ok "$ids 的日期距今 $age 天（不到两年）"
  else
    bad "$ids 的日期距今 $age 天（超过两年）—— 新卡会显示成 Device xxxx，
       报告里的网卡/阵列卡型号会失真。构建时是不是没能下载新版？"
  fi
done

# ================================================================
# 三、盘里那几个 vendor 程序的依赖库，一个都不能少
# ================================================================
#
# 和固件那一节是**同一类失效**：缺一个 .so 不会有任何报错指出来。
# 程序在盘里、权限也对，一跑就是 `error while loading shared libraries`，
# 而那行报错落进日志里，判定只看到"这一项没测出结果" ——
# 现场表现是"这一项莫名其妙 SKIP"，没有人查得出为什么。
#
# 1.9.5 这条变成硬需求：`klburn_flops`（CPU 浮点算力）动态链 libopenblas，
# 而 libopenblas 是**靠 build/config.sh 的 PKGS_STRESS 装进盘的**。
# 有人把那一行删掉的话，这一项就永远 SKIP，而且非 Intel 机器再也测不出算力。
#
# 判据：程序自己目录里带了那个 .so 也算数（运行时 bench_run() 会把它加进
# LD_LIBRARY_PATH，opendcdiag 带的 libzstd/libz 就是这么走的）。
echo
echo "=== vendor 程序的依赖库（缺一个 = 那一项在现场永远 SKIP）==="

BENCHROOT="$ROOTFS/opt/klburn/tools/bench"
if [[ ! -d "$BENCHROOT" ]]; then
  printf '  \033[0;33m--\033[0m   盘里没有 tools/bench/（vendor/bench 是空的），跳过\n'
else
  # rootfs 里能找到某个 soname 吗
  lib_in_rootfs() {
    local soname="$1" d
    for d in "$ROOTFS"/lib/x86_64-linux-gnu "$ROOTFS"/usr/lib/x86_64-linux-gnu \
             "$ROOTFS"/lib "$ROOTFS"/usr/lib; do
      rootfs_exists "${d#"$ROOTFS"}/$soname" && return 0
    done
    return 1
  }
  n_exe=0
  while IFS= read -r exe; do
    [[ -n "$exe" ]] || continue
    readelf -d "$exe" >/dev/null 2>&1 || continue
    readelf -d "$exe" 2>/dev/null | grep -q NEEDED || continue
    n_exe=$(( n_exe + 1 ))
    rel="${exe#"$ROOTFS"}"
    missing_libs=""
    while IFS= read -r so; do
      [[ -n "$so" ]] || continue
      # 程序自己目录里带的那份优先（xlinpack 的 libiomp5、opendcdiag 的 libzstd）
      libdir="${exe%/*}"
      rootfs_exists "${libdir#"$ROOTFS"}/$so" && continue
      lib_in_rootfs "$so" || missing_libs="$missing_libs $so"
    done < <(readelf -d "$exe" 2>/dev/null | sed -nE 's/.*NEEDED.*\[(.+)\]/\1/p')
    if [[ -z "$missing_libs" ]]; then
      ok "$rel 的依赖库都在盘里"
    else
      bad "$rel 缺依赖库:$missing_libs
       这一项在现场会跑不出结果、判成 SKIP，而且没有任何报错指出原因。
       多半是 build/config.sh 的 PKGS_* 里少了对应的包。"
    fi
  done < <(find "$BENCHROOT" -type f -perm -u+x 2>/dev/null | sort)
  (( n_exe > 0 )) || printf '  \033[0;33m--\033[0m   tools/bench/ 下没有动态链接的可执行文件\n'
fi

echo
# Match through the target's own fontconfig configuration and cache. A TTC
# contains multiple faces, including proportional families in the same file.
if [[ -x "$ROOTFS/usr/bin/fbterm" ]]; then
  ok "fbterm 可执行"
else
  bad "显示终端 fbterm 缺失"
fi
if python3 - "$ROOTFS" <<'PY'
from pathlib import Path
import os, subprocess, sys
from fontTools.ttLib import TTFont

root = Path(sys.argv[1]).resolve()
family = "Noto Sans Mono CJK SC"
env = dict(os.environ, FONTCONFIG_SYSROOT=str(root), FONTCONFIG_FILE="/etc/fonts/fonts.conf",
           FONTCONFIG_PATH=str(root / "etc/fonts"))
latin = subprocess.check_output(["fc-match", "-f", "%{family[0]}", "DejaVu Sans Mono"],
                               text=True, env=env)
if latin != "DejaVu Sans Mono":
    sys.exit("缺少 fbterm 主字体 DejaVu Sans Mono，实际匹配 " + latin)
face, path, index = subprocess.check_output(
    ["fc-match", "-f", "%{family[0]}\\n%{file}\\n%{index}", family],
    text=True, env=env).splitlines()
if face != family:
    sys.exit("实际匹配字体族为 " + face)
file = Path(path)
if not file.is_relative_to(root):
    file = root / path.lstrip("/")
if not file.resolve().is_relative_to(root):
    sys.exit("字体文件在目标 rootfs 之外")
with TTFont(file, fontNumber=int(index), lazy=True) as font:
    cmap = font.getBestCmap()
    advances = font["hmtx"]
    def width(ch):
        return advances[cmap[ord(ch)]][0]
    if not (0 < width("i") == width("W") == width("0") and
            all(width(ch) == 2 * width("0") for ch in "中测温")):
        sys.exit("中文与 ASCII 字形的实际前进宽度不满足 2:1")
PY
then
  ok "DejaVu Sans Mono 主字体匹配，Noto Sans Mono CJK SC 实际字形宽度为 2:1"
else
  bad "目标字体匹配或字形宽度对账失败"
fi

if grep -qx 'KLBURN_EDITION="mem"' "$ROOTFS/opt/klburn/klburn.conf"; then
  echo "=== 内存盘精简对账 ==="
  if grep -qx 'INCLUDE_NVIDIA="0"' "$ROOTFS/opt/klburn/klburn.conf"; then
    ok "mem 配置不包含 NVIDIA"
  else
    bad "mem 配置误启用 NVIDIA"
  fi
  mapfile -t EXTRA_TOOLS < <(find "$ROOTFS/opt/klburn/tools" -type f 2>/dev/null)
  (( ${#EXTRA_TOOLS[@]} == 0 )) && ok "mem 无 GPU/阵列卡/性能基准 vendor 程序" \
    || bad "mem 留下了整机 vendor 程序: ${EXTRA_TOOLS[*]}"
  for entry in nvidia-smi nvme smartctl ipmitool fio sysbench mstflint fwupdmgr; do
    if [[ -e "$ROOTFS/usr/bin/$entry" || -e "$ROOTFS/usr/sbin/$entry" ]]; then
      bad "mem 留下了整机专属命令 $entry"
    else
      ok "mem 不含 $entry"
    fi
  done
  mapfile -t GPU_FILES < <(find "$ROOTFS/usr/lib" "$ROOTFS/opt" \
    \( -name 'nvidia.ko*' -o -name 'nvidia-modeset.ko*' -o -name 'nvidia-uvm.ko*' \
       -o -name 'nvidia-drm.ko*' -o -name 'nvidia-peermem.ko*' \
       -o -name 'libcuda.so*' -o -name 'libcublas*' -o -name 'libcudart*' \) 2>/dev/null)
  (( ${#GPU_FILES[@]} == 0 )) && ok "mem 无 NVIDIA/CUDA 模块与计算库" \
    || bad "mem 留下 NVIDIA/CUDA 文件: ${GPU_FILES[*]}"
else
  rootfs_exists /opt/klburn/disk-confirm-console.sh && ok "硬盘确认组件已安装" || bad "硬盘确认组件缺失"
fi
printf '通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
exit $(( FAIL > 0 ? 1 : 0 ))
