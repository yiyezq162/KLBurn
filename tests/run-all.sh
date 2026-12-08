#!/usr/bin/env bash
#
# 完整回归需要本地有权使用的真机回放样本；在 x86_64 Ubuntu 24.04 执行：
#
#     ./tests/run-all.sh
#
# test-disk-exclusion.sh 要 root（要造 loop + dm 设备），非 root 时自动跳过；
# 它守的是整个项目最危险的一条路径（U 盘反查排除），出盘前请单独跑一次：
#
#     sudo ./tests/test-disk-exclusion.sh
#
set -uo pipefail

scope=full
case "${1:-}" in
  "") [[ $# == 0 ]] || exit 2 ;;
  --public) [[ $# == 1 ]] || exit 2; scope=public ;;
  *) printf '用法：%s [--public]\n' "$0" >&2; exit 2 ;;
esac

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
printf '测试范围：%s\n' "$scope"
if [[ "$scope" == public ]]; then
  printf 'NOT_RUN：私有真机传感器/电源回放；两项覆盖守卫及样本断言不计入 PASS。\n'
fi

SUITES=(
  lint
  test-log-parsing
  test-hw-checks
  test-screen-render
  test-ui-h2plus
  test-disk-console
  test-report-render
  test-internal-report
  test-mem-edition
  test-capture
  test-concurrent-burn
  test-batch-tools
  test-branding
  test-vendor-notices
  test-package-notices
  test-e2e-log-wait
  test-customize
  test-platform-upload
  test-phase1
  test-tool-packaging
  test-public-metadata
  test-ci-scopes
)

total_pass=0; total_fail=0; failed_suites=()

for s in "${SUITES[@]}"; do
  printf '\n\033[1;36m===== %s =====\033[0m\n' "$s"
  if [[ -f "tests/$s.py" ]]; then
    out="$(python3 "tests/$s.py" 2>&1)"
    rc=$?
  else
    args=()
    [[ "$scope" == public && "$s" == test-hw-checks ]] && args=(--public)
    out="$(./tests/"$s".sh "${args[@]}" 2>&1)"
    rc=$?
  fi
  if (( rc != 0 )); then
    # 失败时保留具体断言，不能只留下套件总数而丢失故障依据。
    printf '%s\n' "$out"
  else
    printf '%s\n' "$out" | tail -3
  fi
  # 每个脚本最后一行都是"通过 N 项，失败 M 项"
  line="$(printf '%s\n' "$out" | grep -E '^通过 [0-9]+ 项' | tail -1)"
  p="$(printf '%s' "$line" | grep -oE '通过 [0-9]+' | grep -oE '[0-9]+' || true)"
  f="$(printf '%s' "$line" | grep -oE '失败 [0-9]+' | grep -oE '[0-9]+' || true)"
  total_pass=$(( total_pass + ${p:-0} ))
  total_fail=$(( total_fail + ${f:-0} ))
  (( rc != 0 )) && failed_suites+=("$s")
done

if (( EUID == 0 )); then
  printf '\n\033[1;36m===== test-disk-exclusion =====\033[0m\n'
  ./tests/test-disk-exclusion.sh 2>&1 | tail -3 || failed_suites+=("test-disk-exclusion")
else
  printf '\n\033[0;33m跳过 test-disk-exclusion.sh（需要 root）\033[0m\n'
fi

printf '\n========================================\n'
printf '合计通过 %d 项，失败 %d 项\n' "$total_pass" "$total_fail"
if (( ${#failed_suites[@]} )); then
  printf '\033[1;31m失败的测试：%s\033[0m\n' "${failed_suites[*]}"
  exit 1
fi
if [[ "$scope" == public ]]; then
  printf '\033[1;32m公开源码范围通过；私有回放 NOT_RUN，不是完整发行验收\033[0m\n'
else
  printf '\033[1;32m全部通过\033[0m\n'
fi
