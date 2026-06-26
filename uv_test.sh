#!/system/bin/sh

# ============================================================
# 天玑 8100/9000 + cpuhvfs 2.0.1 安全降压摸底脚本 v3.0
#
# 设计原则：
#   1. 只有“测试运行中且设备 boot_id 已变化”才视为疑似崩溃。
#   2. 所有降压值都必须经过搜索、留安全余量、复验和联合验证。
#   3. 任何工具、绑核、温度、频率或驱动写入异常都不会算作通过。
#   4. INT/TERM/HUP 会停止负载、恢复 0 偏移并保存可重试状态。
# ============================================================

umask 077

STATE_DIR="${UV_STATE_DIR:-/data/adb/uv_test}"
STATE_FILE="$STATE_DIR/state"
LOCK_DIR="$STATE_DIR/run.lock"
LOG_FILE="${UV_LOG_FILE:-$STATE_DIR/uv_test.log}"
LEGACY_STATE_FILE="/data/local/tmp/uv_test.state"
OFFSET_PROC="${UV_OFFSET_PROC:-/proc/eem/eem_offset}"
CONF_FILE="${UV_CONF_FILE:-/data/eem_offset.conf}"
CPU_SYS_ROOT="${UV_CPU_SYS_ROOT:-/sys/devices/system/cpu}"
THERMAL_SYS_ROOT="${UV_THERMAL_SYS_ROOT:-/sys/class/thermal}"
INTEGRITY_PATTERN="uv_test_integrity_pattern_v3"
INTEGRITY_SHA256="1a2c9694070ad7310347f527526b70f0aa850312df2abff5160e4c41b8968778"

# 可通过同名环境变量调整；下面是偏保守的默认值。
STRESS_TIME="${STRESS_TIME:-30}"
CONFIRM_STRESS_TIME="${CONFIRM_STRESS_TIME:-30}"
JOINT_STRESS_TIME="${JOINT_STRESS_TIME:-300}"
MAX_TEMP="${MAX_TEMP:-85}"
START_TEMP="${START_TEMP:-65}"
COOLDOWN_TIMEOUT="${COOLDOWN_TIMEOUT:-600}"
MIN_FREQ_PERCENT="${MIN_FREQ_PERCENT:-85}"
SAFETY_MARGIN="${SAFETY_MARGIN:-2}"
MIN_NEG_OFFSET="${MIN_NEG_OFFSET:--30}"
MAX_JOINT_RETRIES="${MAX_JOINT_RETRIES:-3}"
UV_BIG_CPU7_ONLY="${UV_BIG_CPU7_ONLY:-0}"
UV_FULL_OPP_SCAN="${UV_FULL_OPP_SCAN:-0}"
UV_OPP_SAMPLE_COUNT="${UV_OPP_SAMPLE_COUNT:-7}"

STATE_VERSION=3
CURRENT_BOOT_ID=""
STRESS_PIDS=""
LOCK_HELD=0
RESTORE_ON_EXIT=0
FREQ_LOCK_PID=0
FREQ_LOCK_ACTIVE=0
FREQ_LOCK_FILE=""
FREQ_POLICY_SAVED=0
ORIG_GOV_0=""
ORIG_MIN_0=0
ORIG_MAX_0=0
ORIG_GOV_1=""
ORIG_MIN_1=0
ORIG_MAX_1=0
ORIG_GOV_2=""
ORIG_MIN_2=0
ORIG_MAX_2=0
REQUIRE_FREQ_COVERAGE=0
SELECTED_STRESS_MASK=""
SELECTED_STRESS_DISPLAY=""
CURRENT_ACTION="startup"

log() {
  echo "$1"
  if [ -n "$LOG_FILE" ]; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE" 2>/dev/null
  fi
}

get_ppid_of() {
  _ppid_pid=$1
  _ppid_value=""
  [ -r "/proc/$_ppid_pid/status" ] || return 1
  while read -r _ppid_key _ppid_rest; do
    if [ "$_ppid_key" = "PPid:" ]; then
      _ppid_value=$_ppid_rest
      break
    fi
  done < "/proc/$_ppid_pid/status"
  [ -n "$_ppid_value" ] || return 1
  echo "$_ppid_value"
}

get_cmdline_of() {
  _cmd_pid=$1
  if [ -r "/proc/$_cmd_pid/cmdline" ]; then
    _cmd_value=$(tr '\000' ' ' < "/proc/$_cmd_pid/cmdline" 2>/dev/null)
    [ -n "$_cmd_value" ] && {
      echo "$_cmd_value"
      return 0
    }
  fi
  echo "N/A"
}

log_signal_context() {
  _signal_name=$1
  _self_ppid=$(get_ppid_of "$$" 2>/dev/null || echo "N/A")
  _parent_cmd="N/A"
  if is_unsigned_integer "$_self_ppid"; then
    _parent_cmd=$(get_cmdline_of "$_self_ppid")
  fi
  log "[!] 收到终止信号: signal=$_signal_name, action=$CURRENT_ACTION, pid=$$, ppid=$_self_ppid"
  log "[!] 父进程: $_parent_cmd"
  log "[!] 当前状态: STAGE=${STAGE:-?}, PHASE=${PHASE:-?}, RUN_STATUS=${RUN_STATUS:-?}, CUR_CORE=${CUR_CORE:-?}, CUR_VAL=${CUR_VAL:-?}"
  log "[!] 运行中 PID: FREQ_LOCK_PID=$FREQ_LOCK_PID, FREQ_LOCK_ACTIVE=$FREQ_LOCK_ACTIVE, STRESS_PIDS=$STRESS_PIDS"
  if is_unsigned_integer "$FREQ_LOCK_PID" && [ "$FREQ_LOCK_PID" -gt 0 ]; then
    log "[!] 锁频守护进程: $(get_cmdline_of "$FREQ_LOCK_PID")"
  fi
}

is_integer() {
  _int_value=${1#-}
  case "$_int_value" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_unsigned_integer() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

clamp_to_zero() {
  if [ "$1" -gt 0 ]; then
    echo 0
  else
    echo "$1"
  fi
}

get_core_name() {
  case "$1" in
    0) echo "Little (小核 CPU 0-3)" ;;
    1) echo "Middle (中核 CPU 4-6)" ;;
    2) echo "Big (大核 CPU 7)" ;;
    3) echo "CCI/全核内存流量" ;;
    *) echo "未知" ;;
  esac
}

get_core_cpus() {
  case "$1" in
    0) echo "0 1 2 3" ;;
    1) echo "4 5 6" ;;
    2) echo "7" ;;
    3) echo "0 1 2 3 4 5 6 7" ;;
    *) echo "" ;;
  esac
}

get_core_cpu_display() {
  case "$1" in
    0) echo "0-3" ;;
    1) echo "4-6" ;;
    2) echo "7" ;;
    3) echo "0-7" ;;
    *) echo "" ;;
  esac
}

get_core_mask() {
  case "$1" in
    0) echo "f" ;;
    1) echo "70" ;;
    2) echo "80" ;;
    3) echo "ff" ;;
    *) echo "" ;;
  esac
}

taskset_mask_available() {
  _taskset_mask=$1
  _taskset_shell=$(command -v sh)
  [ -n "$_taskset_shell" ] || return 1
  taskset "$_taskset_mask" "$_taskset_shell" -c 'exit 0' >/dev/null 2>&1
}

select_stress_mask() {
  _select_core=$1
  SELECTED_STRESS_MASK=$(get_core_mask "$_select_core")
  SELECTED_STRESS_DISPLAY=$(get_core_cpu_display "$_select_core")

  if [ "$_select_core" -eq 2 ]; then
    if [ "$UV_BIG_CPU7_ONLY" = "1" ]; then
      if taskset_mask_available 80; then
        SELECTED_STRESS_MASK=80
        SELECTED_STRESS_DISPLAY="7"
        return 0
      fi
      log "[-] 已要求只绑 CPU7，但当前系统拒绝 taskset 80。"
      return 1
    fi

    if taskset_mask_available 80; then
      SELECTED_STRESS_MASK=80
      SELECTED_STRESS_DISPLAY="7"
      return 0
    fi
    if taskset_mask_available f0; then
      SELECTED_STRESS_MASK=f0
      SELECTED_STRESS_DISPLAY="4-7（CPU7 频率覆盖单独检查）"
      log "[!] 当前系统拒绝 CPU7-only 亲和性；本轮大核压力负载临时降级为 mask=f0，仍只用 CPU7 判断大核频率覆盖。"
      return 0
    fi
  fi

  if taskset_mask_available "$SELECTED_STRESS_MASK"; then
    return 0
  fi
  log "[-] taskset 掩码 $SELECTED_STRESS_MASK 验证失败；请确认 CPU 在线状态和 toybox 兼容性。"
  return 1
}

get_core_cpu() {
  case "$1" in
    0) echo "0" ;;
    1) echo "4" ;;
    2) echo "7" ;;
    3) echo "" ;;
    *) echo "" ;;
  esac
}

get_core_freq_list() {
  [ "$1" -eq 3 ] 2>/dev/null && {
    echo ""
    return 0
  }
  _freq_cpu=$(get_core_cpu "$1")
  [ -n "$_freq_cpu" ] || {
    echo ""
    return 0
  }
  _freq_path="$CPU_SYS_ROOT/cpu$_freq_cpu/cpufreq/scaling_available_frequencies"
  if [ -r "$_freq_path" ]; then
    cat "$_freq_path" 2>/dev/null
  else
    echo ""
  fi
}

freq_in_list() {
  _find_freq=$1
  shift
  for _existing_freq in "$@"; do
    [ "$_existing_freq" = "$_find_freq" ] && return 0
  done
  return 1
}

get_word_at_index() {
  _word_index=$1
  shift
  _word_pos=1
  for _word_value in "$@"; do
    if [ "$_word_pos" -eq "$_word_index" ]; then
      echo "$_word_value"
      return 0
    fi
    _word_pos=$((_word_pos + 1))
  done
  return 1
}

get_sampled_freq_list() {
  _sample_core=$1
  shift

  if [ "$UV_FULL_OPP_SCAN" = "1" ]; then
    echo "$*"
    return 0
  fi

  _sample_total=$#
  if [ "$_sample_total" -le "$UV_OPP_SAMPLE_COUNT" ]; then
    echo "$*"
    return 0
  fi

  _sample_indexes="1 2"
  if [ "$UV_OPP_SAMPLE_COUNT" -ge 5 ]; then
    _idx_80=$(((_sample_total * 20 + 99) / 100 + 1))
    _idx_65=$(((_sample_total * 35 + 99) / 100 + 1))
    _idx_50=$(((_sample_total * 50 + 99) / 100 + 1))
    _sample_indexes="$_sample_indexes $_idx_80 $_idx_65 $_idx_50"
  fi
  if [ "$UV_OPP_SAMPLE_COUNT" -ge 7 ]; then
    _sample_indexes="$_sample_indexes $((_sample_total - 1))"
  fi
  _sample_indexes="$_sample_indexes $_sample_total"

  _sample_result=""
  _sample_added=""
  for _sample_idx in $_sample_indexes; do
    [ "$_sample_idx" -lt 1 ] && _sample_idx=1
    [ "$_sample_idx" -gt "$_sample_total" ] && _sample_idx=$_sample_total
    _sample_freq=$(get_word_at_index "$_sample_idx" "$@") || continue
    freq_in_list "$_sample_freq" $_sample_added && continue
    _sample_added="$_sample_added $_sample_freq"
    _sample_result="$_sample_result $_sample_freq"
  done

  echo "$_sample_result"
}

get_cluster_cpu() {
  case "$1" in
    0) echo "0" ;;
    1) echo "4" ;;
    2) echo "7" ;;
    *) echo "" ;;
  esac
}

get_lock_clusters() {
  case "$1" in
    0|1|2) echo "$1" ;;
    3) echo "0 1 2" ;;
    *) echo "" ;;
  esac
}

read_cpufreq_value() {
  _read_cluster=$1
  _read_file=$2
  _read_cpu=$(get_cluster_cpu "$_read_cluster")
  [ -n "$_read_cpu" ] || return 1
  _read_path="$CPU_SYS_ROOT/cpu$_read_cpu/cpufreq/$_read_file"
  [ -r "$_read_path" ] || return 1
  cat "$_read_path" 2>/dev/null
}

get_cluster_available_max() {
  _avail_cluster=$1
  _avail_cpu=$(get_cluster_cpu "$_avail_cluster")
  [ -n "$_avail_cpu" ] || return 1
  _avail_path="$CPU_SYS_ROOT/cpu$_avail_cpu/cpufreq/scaling_available_frequencies"
  _avail_max=0
  if [ -r "$_avail_path" ]; then
    for _avail_freq in $(cat "$_avail_path" 2>/dev/null); do
      is_unsigned_integer "$_avail_freq" || continue
      [ "$_avail_freq" -gt "$_avail_max" ] && _avail_max=$_avail_freq
    done
  fi
  if [ "$_avail_max" -gt 0 ]; then
    echo "$_avail_max"
    return 0
  fi
  _cpuinfo_max=$(read_cpufreq_value "$_avail_cluster" cpuinfo_max_freq 2>/dev/null)
  is_unsigned_integer "$_cpuinfo_max" || return 1
  echo "$_cpuinfo_max"
}

get_saved_orig_min() {
  case "$1" in
    0) echo "$ORIG_MIN_0" ;;
    1) echo "$ORIG_MIN_1" ;;
    2) echo "$ORIG_MIN_2" ;;
    *) echo "" ;;
  esac
}

get_saved_orig_max() {
  case "$1" in
    0) echo "$ORIG_MAX_0" ;;
    1) echo "$ORIG_MAX_1" ;;
    2) echo "$ORIG_MAX_2" ;;
    *) echo "" ;;
  esac
}

get_saved_orig_gov() {
  case "$1" in
    0) echo "$ORIG_GOV_0" ;;
    1) echo "$ORIG_GOV_1" ;;
    2) echo "$ORIG_GOV_2" ;;
    *) echo "" ;;
  esac
}

get_cluster_lock_target() {
  _target_cluster=$1
  _target_value=$2
  if [ "$_target_value" = "max" ]; then
    _target_max=$(get_cluster_available_max "$_target_cluster" 2>/dev/null)
    is_unsigned_integer "$_target_max" || _target_max=$(get_saved_orig_max "$_target_cluster")
    is_unsigned_integer "$_target_max" || return 1
    echo "$_target_max"
    return 0
  fi
  is_unsigned_integer "$_target_value" || return 1
  echo "$_target_value"
}

save_freq_policies() {
  [ "$FREQ_POLICY_SAVED" -eq 1 ] && return 0
  for _save_cluster in 0 1 2; do
    _save_min=$(read_cpufreq_value "$_save_cluster" scaling_min_freq 2>/dev/null) || return 1
    _save_max=$(read_cpufreq_value "$_save_cluster" scaling_max_freq 2>/dev/null) || return 1
    is_unsigned_integer "$_save_min" || return 1
    is_unsigned_integer "$_save_max" || return 1
    _save_gov=$(read_cpufreq_value "$_save_cluster" scaling_governor 2>/dev/null || true)
    case "$_save_cluster" in
      0)
        ORIG_MIN_0=$_save_min
        ORIG_MAX_0=$_save_max
        ORIG_GOV_0=$_save_gov
        ;;
      1)
        ORIG_MIN_1=$_save_min
        ORIG_MAX_1=$_save_max
        ORIG_GOV_1=$_save_gov
        ;;
      2)
        ORIG_MIN_2=$_save_min
        ORIG_MAX_2=$_save_max
        ORIG_GOV_2=$_save_gov
        ;;
    esac
  done
  FREQ_POLICY_SAVED=1
  return 0
}

write_cpufreq_file() {
  _write_path=$1
  _write_value=$2
  _write_desc=$3
  [ -e "$_write_path" ] || {
    log "[-] 频率控制节点不存在: $_write_desc ($_write_path)"
    return 1
  }
  chmod 644 "$_write_path" 2>/dev/null || true
  if ! echo "$_write_value" > "$_write_path" 2>/dev/null; then
    log "[-] 写入频率控制节点失败: $_write_desc=$_write_value"
    return 1
  fi
  return 0
}

set_cluster_freq_limits() {
  _set_cluster=$1
  _set_min=$2
  _set_max=$3
  _set_mode=${4:-strict}
  _set_cpu=$(get_cluster_cpu "$_set_cluster")
  [ -n "$_set_cpu" ] || return 1
  _set_sys="$CPU_SYS_ROOT/cpu$_set_cpu/cpufreq"
  [ -d "$_set_sys" ] || {
    log "[-] cpufreq 目录不存在: CPU $_set_cpu"
    return 1
  }
  _set_cur_min=$(cat "$_set_sys/scaling_min_freq" 2>/dev/null)
  is_unsigned_integer "$_set_cur_min" || _set_cur_min=0

  if [ "$_set_max" -lt "$_set_cur_min" ]; then
    write_cpufreq_file "$_set_sys/scaling_min_freq" "$_set_min" "cluster $_set_cluster min" || return 1
    write_cpufreq_file "$_set_sys/scaling_max_freq" "$_set_max" "cluster $_set_cluster max" || return 1
  else
    write_cpufreq_file "$_set_sys/scaling_max_freq" "$_set_max" "cluster $_set_cluster max" || return 1
    write_cpufreq_file "$_set_sys/scaling_min_freq" "$_set_min" "cluster $_set_cluster min" || return 1
  fi

  _verify_min=$(cat "$_set_sys/scaling_min_freq" 2>/dev/null)
  _verify_max=$(cat "$_set_sys/scaling_max_freq" 2>/dev/null)
  if [ "$_verify_min" != "$_set_min" ] || [ "$_verify_max" != "$_set_max" ]; then
    if [ "$_set_mode" = "restore" ]; then
      log "[!] 频率策略恢复被系统钳位: cluster=$_set_cluster, expect min/max=${_set_min}/${_set_max}, actual=${_verify_min}/${_verify_max}"
      return 0
    fi
    log "[!] 频率锁定被系统钳位: cluster=$_set_cluster, expect min/max=${_set_min}/${_set_max}, actual=${_verify_min}/${_verify_max}"
    return 2
  fi
  return 0
}

apply_freq_lock_once() {
  _apply_lock_core=$1
  _apply_lock_freq=$2
  _apply_result=0
  for _apply_cluster in $(get_lock_clusters "$_apply_lock_core"); do
    _apply_target=$(get_cluster_lock_target "$_apply_cluster" "$_apply_lock_freq") || {
      log "[-] 无法确定 cluster $_apply_cluster 的锁频目标。"
      return 1
    }
    set_cluster_freq_limits "$_apply_cluster" "$_apply_target" "$_apply_target"
    _set_result=$?
    case "$_set_result" in
      0) ;;
      2) _apply_result=2 ;;
      *) return 1 ;;
    esac
  done
  return "$_apply_result"
}

apply_cci_freq_combo_once() {
  _combo_little=$1
  _combo_middle=$2
  _combo_big=$3
  _combo_result=0

  for _combo_cluster in 0 1 2; do
    case "$_combo_cluster" in
      0) _combo_target=$_combo_little ;;
      1) _combo_target=$_combo_middle ;;
      2) _combo_target=$_combo_big ;;
    esac
    is_unsigned_integer "$_combo_target" || {
      log "[-] CCI 组合频率非法: cluster=$_combo_cluster, freq=$_combo_target"
      return 1
    }
    set_cluster_freq_limits "$_combo_cluster" "$_combo_target" "$_combo_target"
    _combo_set_result=$?
    case "$_combo_set_result" in
      0) ;;
      2) _combo_result=2 ;;
      *) return 1 ;;
    esac
  done
  return "$_combo_result"
}

stop_freq_lock() {
  if [ "$FREQ_LOCK_ACTIVE" -eq 1 ] && is_unsigned_integer "$FREQ_LOCK_PID" && [ "$FREQ_LOCK_PID" -gt 0 ]; then
    _old_action=$CURRENT_ACTION
    CURRENT_ACTION="stop_freq_lock pid=$FREQ_LOCK_PID"
    if [ "$FREQ_LOCK_PID" -eq "$$" ]; then
      log "[-] 锁频守护 PID 异常等于主脚本 PID，拒绝 kill self。"
      FREQ_LOCK_PID=0
      FREQ_LOCK_ACTIVE=0
      CURRENT_ACTION=$_old_action
      return 1
    fi
    log "[*] 请求锁频守护进程自然退出: pid=$FREQ_LOCK_PID, cmd=$(get_cmdline_of "$FREQ_LOCK_PID"), file=$FREQ_LOCK_FILE"
    [ -n "$FREQ_LOCK_FILE" ] && rm -f "$FREQ_LOCK_FILE" 2>/dev/null || true
    sleep 2
    if kill -0 "$FREQ_LOCK_PID" 2>/dev/null; then
      log "[!] 锁频守护进程未自然退出，使用 SIGKILL 清理: pid=$FREQ_LOCK_PID"
      kill -9 "$FREQ_LOCK_PID" 2>/dev/null || true
    fi
    wait "$FREQ_LOCK_PID" 2>/dev/null || true
    CURRENT_ACTION=$_old_action
  fi
  FREQ_LOCK_PID=0
  FREQ_LOCK_ACTIVE=0
  FREQ_LOCK_FILE=""
}

lock_core_freq() {
  _lock_core=$1
  _lock_freq=$2
  _lock_mode=${3:-strict}

  CURRENT_ACTION="lock_core_freq core=$_lock_core freq=$_lock_freq mode=$_lock_mode"
  stop_freq_lock
  save_freq_policies || {
    log "[-] 保存原始频率策略失败，拒绝锁频。"
    return 1
  }
  apply_freq_lock_once "$_lock_core" "$_lock_freq"
  _initial_lock_result=$?
  case "$_initial_lock_result" in
    0|2) _lock_return=$_initial_lock_result ;;
    *) return 1 ;;
  esac
  if [ "$_lock_return" -eq 2 ] && [ "$_lock_mode" != "allow_clamp" ]; then
    return 2
  fi

  FREQ_LOCK_FILE="$STATE_DIR/freq_lock.$$.$_lock_core.$_lock_freq"
  echo "$$" > "$FREQ_LOCK_FILE" 2>/dev/null || {
    log "[-] 无法创建锁频守护标记文件: $FREQ_LOCK_FILE"
    return 1
  }
  _lock_file=$FREQ_LOCK_FILE
  (
    trap - INT TERM HUP
    while [ -f "$_lock_file" ]; do
      for _loop_cluster in $(get_lock_clusters "$_lock_core"); do
        _loop_target=$(get_cluster_lock_target "$_loop_cluster" "$_lock_freq") || exit 0
        set_cluster_freq_limits "$_loop_cluster" "$_loop_target" "$_loop_target" >/dev/null 2>&1 || true
      done
      sleep 1
    done
  ) &
  FREQ_LOCK_PID=$!
  FREQ_LOCK_ACTIVE=1
  log "[*] 锁频守护进程已启动: pid=$FREQ_LOCK_PID, core=$_lock_core, freq=$_lock_freq, mode=$_lock_mode, file=$FREQ_LOCK_FILE"
  return "$_lock_return"
}

lock_cci_freq_combo() {
  _combo_little=$1
  _combo_middle=$2
  _combo_big=$3

  CURRENT_ACTION="lock_cci_freq_combo L=$_combo_little M=$_combo_middle B=$_combo_big"
  stop_freq_lock
  save_freq_policies || {
    log "[-] 保存原始频率策略失败，拒绝 CCI 组合锁频。"
    return 1
  }
  apply_cci_freq_combo_once "$_combo_little" "$_combo_middle" "$_combo_big"
  _combo_initial_result=$?
  case "$_combo_initial_result" in
    0|2) ;;
    *) return 1 ;;
  esac

  FREQ_LOCK_FILE="$STATE_DIR/freq_lock.$$.cci.$_combo_little.$_combo_middle.$_combo_big"
  echo "$$" > "$FREQ_LOCK_FILE" 2>/dev/null || {
    log "[-] 无法创建 CCI 锁频守护标记文件: $FREQ_LOCK_FILE"
    return 1
  }
  _combo_lock_file=$FREQ_LOCK_FILE
  (
    trap - INT TERM HUP
    while [ -f "$_combo_lock_file" ]; do
      apply_cci_freq_combo_once "$_combo_little" "$_combo_middle" "$_combo_big" >/dev/null 2>&1 || true
      sleep 1
    done
  ) &
  FREQ_LOCK_PID=$!
  FREQ_LOCK_ACTIVE=1
  log "[*] CCI 锁频守护进程已启动: pid=$FREQ_LOCK_PID, L=$_combo_little, M=$_combo_middle, B=$_combo_big, file=$FREQ_LOCK_FILE"
  return "$_combo_initial_result"
}

restore_core_freq() {
  _restore_core=$1

  stop_freq_lock
  [ "$FREQ_POLICY_SAVED" -eq 1 ] || return 0

  for _restore_cluster in $(get_lock_clusters "$_restore_core"); do
    _restore_min=$(get_saved_orig_min "$_restore_cluster")
    _restore_max=$(get_saved_orig_max "$_restore_cluster")
    is_unsigned_integer "$_restore_min" || return 1
    is_unsigned_integer "$_restore_max" || return 1
    set_cluster_freq_limits "$_restore_cluster" "$_restore_min" "$_restore_max" restore || return 1

    _restore_cpu=$(get_cluster_cpu "$_restore_cluster")
    _restore_sys="$CPU_SYS_ROOT/cpu$_restore_cpu/cpufreq"
    _restore_gov=$(get_saved_orig_gov "$_restore_cluster")
    if [ -n "$_restore_gov" ] && [ -w "$_restore_sys/scaling_governor" ]; then
      echo "$_restore_gov" > "$_restore_sys/scaling_governor" 2>/dev/null || true
    fi
  done
  return 0
}

restore_all_freqs() {
  restore_core_freq 0
  restore_core_freq 1
  restore_core_freq 2
  return 0
}

get_start_value() {
  case "$1" in
    0|3) echo -1 ;;
    1|2) echo -2 ;;
    *) echo 0 ;;
  esac
}

get_boot_id() {
  if [ -n "${UV_BOOT_ID:-}" ]; then
    echo "$UV_BOOT_ID"
    return 0
  fi
  if [ -r /proc/sys/kernel/random/boot_id ]; then
    cat /proc/sys/kernel/random/boot_id 2>/dev/null
  else
    echo ""
  fi
}

get_cpu_temp() {
  for _tz in "$THERMAL_SYS_ROOT"/thermal_zone*; do
    [ -r "$_tz/type" ] || continue
    _type=$(cat "$_tz/type" 2>/dev/null)
    if [ "$_type" = "mtktsc-cpu" ] || [ "$_type" = "cpu-thermal" ] || [ "$_type" = "soc_thermal" ] || [ "$_type" = "mtktsc-sys" ] || [ "$_type" = "soc_max" ] || echo "$_type" | grep -qE "^cpu_(big|little|bigbig)"; then
      _raw_temp=$(cat "$_tz/temp" 2>/dev/null)
      if is_integer "$_raw_temp"; then
        if [ "$_raw_temp" -ge 1000 ] || [ "$_raw_temp" -le -1000 ]; then
          echo $((_raw_temp / 1000))
        else
          echo "$_raw_temp"
        fi
        return 0
      fi
    fi
  done

  for _temp_zone in "$THERMAL_SYS_ROOT"/thermal_zone*; do
    [ -r "$_temp_zone/type" ] || continue
    _temp_type=$(cat "$_temp_zone/type" 2>/dev/null)
    case "$_temp_type" in
      *cpu*|*CPU*)
        _raw_temp=$(cat "$_temp_zone/temp" 2>/dev/null)
        if is_integer "$_raw_temp"; then
          if [ "$_raw_temp" -ge 1000 ] || [ "$_raw_temp" -le -1000 ]; then
            echo $((_raw_temp / 1000))
          else
            echo "$_raw_temp"
          fi
          return 0
        fi
        ;;
    esac
  done

  if [ -r "$THERMAL_SYS_ROOT/thermal_zone0/temp" ]; then
    _raw_temp=$(cat "$THERMAL_SYS_ROOT/thermal_zone0/temp" 2>/dev/null)
    if is_integer "$_raw_temp"; then
      if [ "$_raw_temp" -ge 1000 ] || [ "$_raw_temp" -le -1000 ]; then
        echo $((_raw_temp / 1000))
      else
        echo "$_raw_temp"
      fi
      return 0
    fi
  fi

  echo "N/A"
  return 1
}

cpu_is_online() {
  _online_cpu=$1
  [ -d "$CPU_SYS_ROOT/cpu$_online_cpu" ] || return 1
  if [ -r "$CPU_SYS_ROOT/cpu$_online_cpu/online" ]; then
    [ "$(cat "$CPU_SYS_ROOT/cpu$_online_cpu/online" 2>/dev/null)" = "1" ]
  else
    return 0
  fi
}

check_core_online() {
  for _online_cpu in $(get_core_cpus "$1"); do
    if ! cpu_is_online "$_online_cpu"; then
      log "[-] CPU $_online_cpu 当前离线，不能执行有效的绑核测试。"
      return 1
    fi
  done
  return 0
}

get_cur_freq() {
  _freq_cpu=$1
  _freq_path="$CPU_SYS_ROOT/cpu$_freq_cpu/cpufreq/scaling_cur_freq"
  [ -r "$_freq_path" ] || return 1
  _freq_value=$(cat "$_freq_path" 2>/dev/null)
  is_unsigned_integer "$_freq_value" || return 1
  echo "$_freq_value"
}

get_max_freq() {
  _freq_cpu=$1
  _freq_path="$CPU_SYS_ROOT/cpu$_freq_cpu/cpufreq/scaling_max_freq"
  [ -r "$_freq_path" ] || return 1
  _freq_value=$(cat "$_freq_path" 2>/dev/null)
  is_unsigned_integer "$_freq_value" || return 1
  echo "$_freq_value"
}

update_frequency_peaks() {
  _peak_core=$1
  case "$_peak_core" in
    0|3)
      _freq_value=$(get_cur_freq 0) || return 1
      [ "$_freq_value" -gt "$PEAK_0" ] && PEAK_0=$_freq_value
      ;;
  esac
  case "$_peak_core" in
    1|3)
      _freq_value=$(get_cur_freq 4) || return 1
      [ "$_freq_value" -gt "$PEAK_1" ] && PEAK_1=$_freq_value
      ;;
  esac
  case "$_peak_core" in
    2|3)
      _freq_value=$(get_cur_freq 7) || return 1
      [ "$_freq_value" -gt "$PEAK_2" ] && PEAK_2=$_freq_value
      ;;
  esac
  return 0
}

check_frequency_coverage_one() {
  _coverage_cpu=$1
  _coverage_peak=$2
  _coverage_name=$3
  _coverage_max=$(get_max_freq "$_coverage_cpu") || return 1
  if [ $((_coverage_peak * 100)) -lt $((_coverage_max * MIN_FREQ_PERCENT)) ]; then
    log "[-] $_coverage_name 峰值频率 ${_coverage_peak}kHz，未达到最大频率 ${_coverage_max}kHz 的 ${MIN_FREQ_PERCENT}%。"
    return 1
  fi
  log "[+] $_coverage_name 频率覆盖: 峰值 ${_coverage_peak}kHz / 最大 ${_coverage_max}kHz。"
  return 0
}

check_frequency_coverage() {
  _coverage_core=$1
  case "$_coverage_core" in
    0) check_frequency_coverage_one 0 "$PEAK_0" "Little" ;;
    1) check_frequency_coverage_one 4 "$PEAK_1" "Middle" ;;
    2) check_frequency_coverage_one 7 "$PEAK_2" "Big" ;;
    3)
      check_frequency_coverage_one 0 "$PEAK_0" "Little" || return 1
      check_frequency_coverage_one 4 "$PEAK_1" "Middle" || return 1
      check_frequency_coverage_one 7 "$PEAK_2" "Big" || return 1
      ;;
    *) return 1 ;;
  esac
}

wait_for_safe_temperature() {
  _cooldown_waited=0
  while true; do
    _cooldown_temp=$(get_cpu_temp)
    if ! is_integer "$_cooldown_temp"; then
      log "[-] 无法读取有效 CPU 温度，拒绝开始测试。"
      return 1
    fi
    if [ "$_cooldown_temp" -le "$START_TEMP" ]; then
      return 0
    fi
    if [ "$_cooldown_waited" -ge "$COOLDOWN_TIMEOUT" ]; then
      log "[-] 等待散热超过 ${COOLDOWN_TIMEOUT}s，当前仍为 ${_cooldown_temp}°C。"
      return 1
    fi
    printf "    等待散热: %s°C，目标 <= %s°C (%ss/%ss)\r" \
      "$_cooldown_temp" "$START_TEMP" "$_cooldown_waited" "$COOLDOWN_TIMEOUT"
    sleep 5
    _cooldown_waited=$((_cooldown_waited + 5))
  done
}

write_offset() {
  _offset_core=$1
  _offset_value=$2
  if ! is_integer "$_offset_core" || ! is_integer "$_offset_value"; then
    log "[-] 拒绝写入非法偏移: core=$_offset_core, value=$_offset_value"
    return 1
  fi
  if [ "$_offset_core" -lt 0 ] || [ "$_offset_core" -gt 3 ]; then
    log "[-] 拒绝写入非法核心编号: $_offset_core"
    return 1
  fi
  if [ "$_offset_value" -lt "$MIN_NEG_OFFSET" ] || [ "$_offset_value" -gt 0 ]; then
    log "[-] 偏移 $_offset_value 超出允许范围 [$MIN_NEG_OFFSET, 0]。"
    return 1
  fi
  # 该驱动要求 core 和 offset 由一次兼容的 proc 写入提交。
  # 部分 Android mksh 的 printf 写此 proc 会返回 EINVAL，模块原生 echo 写法可用。
  if ! echo "$_offset_core $_offset_value" > "$OFFSET_PROC"; then
    log "[-] 驱动拒绝偏移写入: core=$_offset_core, value=$_offset_value"
    return 1
  fi
  return 0
}

reset_all() {
  _reset_ok=0
  write_offset 0 0 || _reset_ok=1
  write_offset 1 0 || _reset_ok=1
  write_offset 2 0 || _reset_ok=1
  write_offset 3 0 || _reset_ok=1
  restore_all_freqs || _reset_ok=1
  [ "$_reset_ok" -eq 0 ] && RESTORE_ON_EXIT=0
  return "$_reset_ok"
}

apply_single_test_offsets() {
  _apply_core=$1
  _apply_value=$2
  reset_all || return 1
  if [ "$_apply_core" -eq 3 ]; then
    write_offset 0 "$BEST_0" || return 1
    write_offset 1 "$BEST_1" || return 1
    write_offset 2 "$BEST_2" || return 1
  fi
  write_offset "$_apply_core" "$_apply_value" || return 1
  RESTORE_ON_EXIT=1
  return 0
}

apply_joint_offsets() {
  reset_all || return 1
  write_offset 0 "$BEST_0" || return 1
  write_offset 1 "$BEST_1" || return 1
  write_offset 2 "$BEST_2" || return 1
  write_offset 3 "$BEST_3" || return 1
  RESTORE_ON_EXIT=1
  return 0
}

save_state() {
  _state_mode=${1:-sync}
  _state_tmp="$STATE_FILE.tmp.$$"
  if ! {
    echo "VERSION=$STATE_VERSION"
    echo "STAGE=$STAGE"
    echo "PHASE=$PHASE"
    echo "RUN_STATUS=$RUN_STATUS"
    echo "CUR_CORE=$CUR_CORE"
    echo "CUR_VAL=$CUR_VAL"
    echo "BEST_0=$BEST_0"
    echo "BEST_1=$BEST_1"
    echo "BEST_2=$BEST_2"
    echo "BEST_3=$BEST_3"
    echo "TEST_BOOT_ID=$TEST_BOOT_ID"
    echo "STRESS_PIDS=$STRESS_PIDS"
    echo "JOINT_RETRIES=$JOINT_RETRIES"
  } > "$_state_tmp"; then
    rm -f "$_state_tmp"
    log "[-] 无法写入临时状态文件。"
    return 1
  fi
  chmod 600 "$_state_tmp" 2>/dev/null || true
  [ "$_state_mode" = "fast" ] || sync
  if ! mv -f "$_state_tmp" "$STATE_FILE"; then
    rm -f "$_state_tmp"
    log "[-] 无法原子替换状态文件。"
    return 1
  fi
  [ "$_state_mode" = "fast" ] || sync
  return 0
}

validate_loaded_state() {
  [ "$VERSION" = "$STATE_VERSION" ] || return 1
  case "$STAGE" in testing|joint|done) ;; *) return 1 ;; esac
  case "$PHASE" in search|confirm|verify) ;; *) return 1 ;; esac
  case "$RUN_STATUS" in idle|running|interrupted) ;; *) return 1 ;; esac
  is_integer "$CUR_CORE" || return 1
  [ "$CUR_CORE" -ge 0 ] && [ "$CUR_CORE" -le 3 ] || return 1
  for _state_number in "$CUR_VAL" "$BEST_0" "$BEST_1" "$BEST_2" "$BEST_3"; do
    is_integer "$_state_number" || return 1
    [ "$_state_number" -ge "$MIN_NEG_OFFSET" ] && [ "$_state_number" -le 0 ] || return 1
  done
  is_unsigned_integer "$JOINT_RETRIES" || return 1
  [ "$JOINT_RETRIES" -le $((MAX_JOINT_RETRIES + 1)) ] || return 1
  case "$TEST_BOOT_ID" in *[!0-9a-fA-F-]*) return 1 ;; esac
  case "$STRESS_PIDS" in *[!0-9\ ]*) return 1 ;; esac
  case "$STAGE:$PHASE" in
    testing:search|testing:confirm|joint:verify|done:verify) ;;
    *) return 1 ;;
  esac
  if [ "$RUN_STATUS" = "running" ] && [ -z "$TEST_BOOT_ID" ]; then
    return 1
  fi
  return 0
}

load_state_from() {
  _load_file=$1
  VERSION=""
  STAGE=""
  PHASE=""
  RUN_STATUS=""
  CUR_CORE=""
  CUR_VAL=""
  BEST_0=""
  BEST_1=""
  BEST_2=""
  BEST_3=""
  TEST_BOOT_ID=""
  STRESS_PIDS=""
  JOINT_RETRIES=0

  while IFS='=' read -r _state_key _state_value || [ -n "$_state_key" ]; do
    case "$_state_key" in
      VERSION) VERSION=$_state_value ;;
      STAGE) STAGE=$_state_value ;;
      PHASE) PHASE=$_state_value ;;
      RUN_STATUS) RUN_STATUS=$_state_value ;;
      CUR_CORE) CUR_CORE=$_state_value ;;
      CUR_VAL) CUR_VAL=$_state_value ;;
      BEST_0) BEST_0=$_state_value ;;
      BEST_1) BEST_1=$_state_value ;;
      BEST_2) BEST_2=$_state_value ;;
      BEST_3) BEST_3=$_state_value ;;
      TEST_BOOT_ID) TEST_BOOT_ID=$_state_value ;;
      STRESS_PIDS) STRESS_PIDS=$_state_value ;;
      JOINT_RETRIES) JOINT_RETRIES=$_state_value ;;
      '') ;;
      *) log "[!] 忽略状态文件中的未知字段: $_state_key" ;;
    esac
  done < "$_load_file"

  validate_loaded_state
}

load_legacy_state() {
  _legacy_stage=""
  _legacy_core=""
  _legacy_val=""
  _legacy_best0=0
  _legacy_best1=0
  _legacy_best2=0
  _legacy_best3=0
  while IFS='=' read -r _state_key _state_value || [ -n "$_state_key" ]; do
    case "$_state_key" in
      STAGE) _legacy_stage=$_state_value ;;
      CUR_CORE) _legacy_core=$_state_value ;;
      CUR_VAL) _legacy_val=$_state_value ;;
      BEST_0) _legacy_best0=$_state_value ;;
      BEST_1) _legacy_best1=$_state_value ;;
      BEST_2) _legacy_best2=$_state_value ;;
      BEST_3) _legacy_best3=$_state_value ;;
    esac
  done < "$LEGACY_STATE_FILE"

  case "$_legacy_stage" in testing|joint|done) ;; *) return 1 ;; esac
  is_integer "$_legacy_core" || return 1
  [ "$_legacy_core" -ge 0 ] && [ "$_legacy_core" -le 4 ] || return 1
  if [ "$_legacy_core" -eq 4 ]; then
    case "$_legacy_stage" in joint|done) _legacy_core=3 ;; *) return 1 ;; esac
  fi
  for _legacy_number in "$_legacy_val" "$_legacy_best0" "$_legacy_best1" "$_legacy_best2" "$_legacy_best3"; do
    is_integer "$_legacy_number" || return 1
    [ "$_legacy_number" -ge "$MIN_NEG_OFFSET" ] && [ "$_legacy_number" -le 0 ] || return 1
  done

  STAGE=$_legacy_stage
  if [ "$STAGE" = "joint" ]; then PHASE=verify; else PHASE=search; fi
  RUN_STATUS=interrupted
  CUR_CORE=$_legacy_core
  CUR_VAL=$_legacy_val
  BEST_0=$_legacy_best0
  BEST_1=$_legacy_best1
  BEST_2=$_legacy_best2
  BEST_3=$_legacy_best3
  TEST_BOOT_ID=""
  STRESS_PIDS=""
  JOINT_RETRIES=0
  VERSION=$STATE_VERSION
  save_state || return 1
  mv -f "$LEGACY_STATE_FILE" "$LEGACY_STATE_FILE.migrated" 2>/dev/null || true
  log "[!] 已安全迁移旧版状态；由于旧格式无法区分中断和崩溃，当前值将重新测试。"
  return 0
}

init_state() {
  VERSION=$STATE_VERSION
  STAGE=testing
  PHASE=search
  RUN_STATUS=idle
  CUR_CORE=0
  CUR_VAL=-1
  BEST_0=0
  BEST_1=0
  BEST_2=0
  BEST_3=0
  TEST_BOOT_ID=""
  STRESS_PIDS=""
  JOINT_RETRIES=0
  save_state
}

process_looks_like_our_stress() {
  _pid_to_check=$1
  [ -r "/proc/$_pid_to_check/cmdline" ] || return 1
  _pid_cmdline=$(tr '\000' ' ' < "/proc/$_pid_to_check/cmdline" 2>/dev/null)
  case "$_pid_cmdline" in
    *sha256sum*|*gzip*|*"dd if=/dev/"*|*stress-ng*) return 0 ;;
    *) return 1 ;;
  esac
}

cleanup_stress_pids() {
  _cleanup_pids=$STRESS_PIDS
  if [ -z "$_cleanup_pids" ]; then
    return 0
  fi
  for _stress_pid in $_cleanup_pids; do
    is_unsigned_integer "$_stress_pid" || continue
    if kill -0 "$_stress_pid" 2>/dev/null && process_looks_like_our_stress "$_stress_pid"; then
      kill "$_stress_pid" 2>/dev/null || true
    fi
  done
  sleep 1
  for _stress_pid in $_cleanup_pids; do
    is_unsigned_integer "$_stress_pid" || continue
    if kill -0 "$_stress_pid" 2>/dev/null && process_looks_like_our_stress "$_stress_pid"; then
      kill -9 "$_stress_pid" 2>/dev/null || true
    fi
    wait "$_stress_pid" 2>/dev/null || true
  done
  STRESS_PIDS=""
}

acquire_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo "$$" > "$LOCK_DIR/pid"
    LOCK_HELD=1
    return 0
  fi

  _lock_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
  if is_unsigned_integer "$_lock_pid" && kill -0 "$_lock_pid" 2>/dev/null; then
    _lock_cmd=$(tr '\000' ' ' < "/proc/$_lock_pid/cmdline" 2>/dev/null)
    case "$_lock_cmd" in
      *uv_test.sh*)
        log "[-] 已有 uv_test.sh 正在运行 (PID=$_lock_pid)，拒绝重复启动。"
        return 1
        ;;
    esac
  fi

  rm -rf "$LOCK_DIR"
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo "$$" > "$LOCK_DIR/pid"
    LOCK_HELD=1
    return 0
  fi
  log "[-] 无法创建运行锁。"
  return 1
}

release_lock() {
  if [ "$LOCK_HELD" -eq 1 ]; then
    rm -rf "$LOCK_DIR"
    LOCK_HELD=0
  fi
}

on_exit() {
  if [ "$RESTORE_ON_EXIT" -eq 1 ]; then
    cleanup_stress_pids
    reset_all || true
  fi
  stop_freq_lock
  release_lock
}

on_signal() {
  _signal_name=${1:-unknown}
  trap - 0 INT TERM HUP
  log ""
  log_signal_context "$_signal_name"
  log "[!] 正在停止负载并恢复电压。"
  cleanup_stress_pids
  reset_all || log "[-] 警告: 恢复 0 偏移失败，请立即手动检查驱动接口。"
  RUN_STATUS=interrupted
  TEST_BOOT_ID=$CURRENT_BOOT_ID
  STRESS_PIDS=""
  save_state || true
  release_lock
  exit 130
}

validate_settings() {
  for _positive_setting in "$STRESS_TIME" "$CONFIRM_STRESS_TIME" "$JOINT_STRESS_TIME" \
    "$MAX_TEMP" "$START_TEMP" "$COOLDOWN_TIMEOUT" "$MIN_FREQ_PERCENT" \
    "$SAFETY_MARGIN" "$MAX_JOINT_RETRIES"; do
    is_unsigned_integer "$_positive_setting" || return 1
  done
  is_integer "$MIN_NEG_OFFSET" || return 1
  [ "$STRESS_TIME" -gt 0 ] || return 1
  [ "$CONFIRM_STRESS_TIME" -gt 0 ] || return 1
  [ "$JOINT_STRESS_TIME" -gt 0 ] || return 1
  [ "$STRESS_TIME" -le 86400 ] || return 1
  [ "$CONFIRM_STRESS_TIME" -le 86400 ] || return 1
  [ "$JOINT_STRESS_TIME" -le 86400 ] || return 1
  [ "$MAX_TEMP" -gt "$START_TEMP" ] || return 1
  [ "$MAX_TEMP" -ge 40 ] && [ "$MAX_TEMP" -le 120 ] || return 1
  [ "$START_TEMP" -ge 0 ] && [ "$START_TEMP" -le 100 ] || return 1
  [ "$COOLDOWN_TIMEOUT" -le 86400 ] || return 1
  [ "$MIN_FREQ_PERCENT" -gt 0 ] && [ "$MIN_FREQ_PERCENT" -le 100 ] || return 1
  [ "$SAFETY_MARGIN" -gt 0 ] && [ "$SAFETY_MARGIN" -le 30 ] || return 1
  [ "$MIN_NEG_OFFSET" -lt 0 ] && [ "$MIN_NEG_OFFSET" -ge -1000 ] || return 1
  [ "$MAX_JOINT_RETRIES" -le 20 ] || return 1
  case "$UV_BIG_CPU7_ONLY" in 0|1) ;; *) return 1 ;; esac
  case "$UV_FULL_OPP_SCAN" in 0|1) ;; *) return 1 ;; esac
  is_unsigned_integer "$UV_OPP_SAMPLE_COUNT" || return 1
  [ "$UV_OPP_SAMPLE_COUNT" -ge 3 ] && [ "$UV_OPP_SAMPLE_COUNT" -le 32 ] || return 1
  return 0
}

wait_for_driver() {
  _driver_waited=0
  while [ ! -e "$OFFSET_PROC" ] || [ ! -w "$OFFSET_PROC" ]; do
    if [ "$_driver_waited" -ge 120 ]; then
      log "[-] 等待 120 秒后驱动接口仍不可写: $OFFSET_PROC"
      return 1
    fi
    printf "    等待 cpuhvfs 驱动: %ss/120s\r" "$_driver_waited"
    sleep 5
    _driver_waited=$((_driver_waited + 5))
  done
  return 0
}

preflight() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "[-] 请先执行 su，以 root 权限运行。"
    return 1
  fi
  validate_settings || {
    echo "[-] 测试参数非法，请检查时间、温度、频率比例和偏移下限。"
    return 1
  }
  mkdir -p "$STATE_DIR" || return 1
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  touch "$LOG_FILE" || return 1
  chmod 600 "$LOG_FILE" 2>/dev/null || true

  for _required_cmd in id date cat tr grep wc taskset sha256sum gzip dd mv rm mkdir chmod sync sleep touch; do
    if ! command -v "$_required_cmd" >/dev/null 2>&1; then
      log "[-] 缺少必要命令: $_required_cmd"
      return 1
    fi
  done

  CURRENT_BOOT_ID=$(get_boot_id)
  if [ -z "$CURRENT_BOOT_ID" ]; then
    log "[-] 无法读取 boot_id，不能可靠区分中断与重启。"
    return 1
  fi
  wait_for_driver || return 1
  for _preflight_cpu in 0 4 7; do
    cpu_is_online "$_preflight_cpu" || {
      log "[-] CPU $_preflight_cpu 不存在或离线。"
      return 1
    }
    get_cur_freq "$_preflight_cpu" >/dev/null || {
      log "[-] 无法读取 CPU $_preflight_cpu 当前频率。"
      return 1
    }
    get_max_freq "$_preflight_cpu" >/dev/null || {
      log "[-] 无法读取 CPU $_preflight_cpu 最大频率。"
      return 1
    }
    _preflight_min_path="$CPU_SYS_ROOT/cpu$_preflight_cpu/cpufreq/scaling_min_freq"
    [ -r "$_preflight_min_path" ] || {
      log "[-] 无法读取 CPU $_preflight_cpu 最小频率控制节点。"
      return 1
    }
  done
  _preflight_temp=$(get_cpu_temp)
  is_integer "$_preflight_temp" || {
    log "[-] 无法找到有效温度传感器。"
    return 1
  }

  for _preflight_mask in f 70 ff; do
    if ! taskset_mask_available "$_preflight_mask"; then
      log "[-] taskset 掩码 $_preflight_mask 验证失败；请确认 CPU 在线状态和 toybox 兼容性。"
      return 1
    fi
  done
  if [ "$UV_BIG_CPU7_ONLY" = "1" ]; then
    taskset_mask_available 80 || {
      log "[-] 已要求只绑 CPU7，但 taskset 80 验证失败。"
      return 1
    }
  elif ! taskset_mask_available 80 && ! taskset_mask_available f0; then
    log "[-] 大核 fallback 掩码 f0 验证失败，无法绕过 CPU7-only 亲和性限制。"
    return 1
  fi
  return 0
}

start_load_process() {
  _load_mask=$1
  shift
  taskset "$_load_mask" "$@" >/dev/null 2>> "$LOG_FILE" &
  _load_pid=$!
  STRESS_PIDS="$STRESS_PIDS $_load_pid"
  if ! save_state fast; then
    kill "$_load_pid" 2>/dev/null || true
    wait "$_load_pid" 2>/dev/null || true
    return 1
  fi
  return 0
}

verify_stress_processes() {
  _alive_count=0
  for _stress_pid in $STRESS_PIDS; do
    if kill -0 "$_stress_pid" 2>/dev/null; then
      _alive_count=$((_alive_count + 1))
    else
      log "[-] 负载进程 $_stress_pid 提前退出；本轮不能判定为通过。"
      return 1
    fi
  done
  [ "$_alive_count" -gt 0 ]
}

run_integrity_check() {
  _integrity_mask=$1
  _integrity_output=$(printf '%s' "$INTEGRITY_PATTERN" | taskset "$_integrity_mask" sha256sum 2>> "$LOG_FILE") || return 1
  _integrity_hash=${_integrity_output%% *}
  [ "$_integrity_hash" = "$INTEGRITY_SHA256" ]
}

# 返回值：0=通过，10=疑似计算错误/不稳定，20=环境或测试设施异常。
stress_cpu() {
  _stress_core=$1
  _stress_duration=$2
  CURRENT_ACTION="stress_cpu init core=$_stress_core duration=$_stress_duration"
  check_core_online "$_stress_core" || return 20
  select_stress_mask "$_stress_core" || return 20
  _stress_mask=$SELECTED_STRESS_MASK
  _stress_display=$SELECTED_STRESS_DISPLAY

  case "$_stress_core" in
    0) _jobs_per_type=4 ;;
    1) _jobs_per_type=3 ;;
    2) _jobs_per_type=2 ;;
    3) _jobs_per_type=8 ;;
    *) return 20 ;;
  esac

  STRESS_PIDS=""
  CURRENT_ACTION="stress_cpu start_load core=$_stress_core mask=$_stress_mask duration=$_stress_duration"
  log "[*] 启动目标核心压力负载，绑定 CPU $_stress_display (mask=$_stress_mask, ${_stress_duration}s)。"
  _job_index=0
  while [ "$_job_index" -lt "$_jobs_per_type" ]; do
    start_load_process "$_stress_mask" sha256sum /dev/zero || {
      cleanup_stress_pids
      return 20
    }
    _job_index=$((_job_index + 1))
  done
  _job_index=0
  while [ "$_job_index" -lt "$_jobs_per_type" ]; do
    start_load_process "$_stress_mask" gzip -c /dev/zero || {
      cleanup_stress_pids
      return 20
    }
    _job_index=$((_job_index + 1))
  done
  _job_index=0
  while [ "$_job_index" -lt "$_jobs_per_type" ]; do
    start_load_process "$_stress_mask" dd if=/dev/zero of=/dev/null bs=8388608 || {
      cleanup_stress_pids
      return 20
    }
    _job_index=$((_job_index + 1))
  done

  # 保存 PID，SIGKILL 后在同一 boot 中重新运行也能清理残留负载。
  save_state || {
    cleanup_stress_pids
    return 20
  }
  sleep 1
  if ! verify_stress_processes; then
    cleanup_stress_pids
    return 20
  fi

  PEAK_0=0
  PEAK_1=0
  PEAK_2=0
  _stress_remaining=$_stress_duration
  _stress_result=0
  _integrity_countdown=0
  while [ "$_stress_remaining" -gt 0 ]; do
    CURRENT_ACTION="stress_cpu running core=$_stress_core mask=$_stress_mask remaining=$_stress_remaining"
    _stress_temp=$(get_cpu_temp)
    if ! is_integer "$_stress_temp"; then
      log "[-] 烤机期间温度读取失效。"
      _stress_result=20
      break
    fi
    if [ "$_stress_temp" -ge "$MAX_TEMP" ]; then
      log "[-] 温度达到 ${_stress_temp}°C（上限 ${MAX_TEMP}°C），立即中止本轮。"
      _stress_result=20
      break
    fi
    if ! update_frequency_peaks "$_stress_core"; then
      log "[-] 烤机期间频率读取失效。"
      _stress_result=20
      break
    fi
    if ! verify_stress_processes; then
      _stress_result=10
      break
    fi
    if [ "$_integrity_countdown" -le 0 ]; then
      if ! run_integrity_check "$_stress_mask"; then
        log "[-] 确定性 SHA-256 校验失败，当前偏移存在计算错误或执行异常。"
        _stress_result=10
        break
      fi
      _integrity_countdown=5
    fi
    printf "    剩余 %3ss | 温度 %s°C | 峰值频率 L/M/B: %s/%s/%s kHz\r" \
      "$_stress_remaining" "$_stress_temp" "$PEAK_0" "$PEAK_1" "$PEAK_2"
      
    # 保持持续满载 (移除了会引发 PMIC 保护重启的极端脉冲浪涌)
    sleep 1
    
    _stress_remaining=$((_stress_remaining - 1))
    _integrity_countdown=$((_integrity_countdown - 1))
  done
  printf "\n"

  cleanup_stress_pids
  if [ "$_stress_result" -ne 0 ]; then
    return "$_stress_result"
  fi
  if [ "$_stress_core" -ne 3 ]; then
    if ! check_frequency_coverage "$_stress_core"; then
      log "[-] 负载未覆盖目标高频区间，本轮作废，不算通过。"
      return 20
    fi
  else
    log "[+] CCI/联合流量阶段使用全核压力；不使用单一小核频点作频率覆盖判定。"
  fi
  log "[+] 本轮负载完成，温度和频率覆盖均有效。"
  return 0
}

execute_single_test() {
  _execute_duration=$1
  CURRENT_ACTION="execute_single_test start core=$CUR_CORE val=$CUR_VAL duration=$_execute_duration"
  wait_for_safe_temperature || return 20

  RUN_STATUS=running
  TEST_BOOT_ID=$CURRENT_BOOT_ID
  STRESS_PIDS=""
  save_state || return 20

  log "[*] 写入测试偏移: core=$CUR_CORE, offset=$CUR_VAL"
  if ! apply_single_test_offsets "$CUR_CORE" "$CUR_VAL"; then
    RUN_STATUS=interrupted
    save_state || true
    reset_all || true
    return 20
  fi

  if [ "$CUR_CORE" -eq 3 ]; then
    _cci_little_full=$(get_core_freq_list 0)
    _cci_middle_full=$(get_core_freq_list 1)
    _cci_big_full=$(get_core_freq_list 2)
    if [ -z "$_cci_little_full" ] || [ -z "$_cci_middle_full" ] || [ -z "$_cci_big_full" ]; then
      log "[-] CCI 测试无法获取三簇完整频率列表。"
      _execute_result=20
    else
      _cci_little_list=$(get_sampled_freq_list 0 $_cci_little_full)
      _cci_middle_list=$(get_sampled_freq_list 1 $_cci_middle_full)
      _cci_big_list=$(get_sampled_freq_list 2 $_cci_big_full)
      _cci_little_count=$(echo "$_cci_little_list" | wc -w 2>/dev/null)
      _cci_middle_count=$(echo "$_cci_middle_list" | wc -w 2>/dev/null)
      _cci_big_count=$(echo "$_cci_big_list" | wc -w 2>/dev/null)
      _cci_little_count=${_cci_little_count##* }
      _cci_middle_count=${_cci_middle_count##* }
      _cci_big_count=${_cci_big_count##* }
      _cci_combo_count=$_cci_little_count
      [ "$_cci_middle_count" -lt "$_cci_combo_count" ] && _cci_combo_count=$_cci_middle_count
      [ "$_cci_big_count" -lt "$_cci_combo_count" ] && _cci_combo_count=$_cci_big_count

      if [ "$_cci_combo_count" -le 0 ]; then
        log "[-] CCI 测试抽样频率组合为空。"
        _execute_result=20
      else
        if [ "$UV_FULL_OPP_SCAN" = "1" ]; then
          log "[*] CCI OPP 全量组合扫描: 使用三簇同步前 ${_cci_combo_count} 组。"
        else
          log "[*] CCI OPP 抽样组合: Little=${_cci_little_count}档, Middle=${_cci_middle_count}档, Big=${_cci_big_count}档，同步测试 ${_cci_combo_count} 组。"
        fi
        _execute_result=0
        _cci_index=1
        while [ "$_cci_index" -le "$_cci_combo_count" ]; do
          _cci_little_freq=$(get_word_at_index "$_cci_index" $_cci_little_list) || {
            _execute_result=20
            break
          }
          _cci_middle_freq=$(get_word_at_index "$_cci_index" $_cci_middle_list) || {
            _execute_result=20
            break
          }
          _cci_big_freq=$(get_word_at_index "$_cci_index" $_cci_big_list) || {
            _execute_result=20
            break
          }
          CURRENT_ACTION="execute_single_test cci_combo index=$_cci_index L=$_cci_little_freq M=$_cci_middle_freq B=$_cci_big_freq"
          log "[*] CCI 组合 ${_cci_index}/${_cci_combo_count}: L=${_cci_little_freq}kHz M=${_cci_middle_freq}kHz B=${_cci_big_freq}kHz，压测 ${_execute_duration}s"
          lock_cci_freq_combo "$_cci_little_freq" "$_cci_middle_freq" "$_cci_big_freq"
          _cci_lock_result=$?
          if [ "$_cci_lock_result" -eq 0 ] || [ "$_cci_lock_result" -eq 2 ]; then
            [ "$_cci_lock_result" -eq 2 ] && log "[!] CCI 组合 ${_cci_index} 被系统钳位，本轮使用系统实际可生效频率继续验证。"
            stress_cpu "$CUR_CORE" "$_execute_duration"
            _execute_result=$?
          else
            _execute_result=20
          fi
          sleep 2
          [ "$_execute_result" -ne 0 ] && break
          _cci_index=$((_cci_index + 1))
        done
      fi
    fi
    restore_core_freq 3 || _execute_result=20
  else
    _freq_list=$(get_core_freq_list "$CUR_CORE")
    if [ -z "$_freq_list" ]; then
      log "[!] 无法获取频率列表，将按默认策略进行测试。"
      stress_cpu "$CUR_CORE" "$_execute_duration"
      _execute_result=$?
    else
      _freq_total_count=$(echo "$_freq_list" | wc -w 2>/dev/null)
      _freq_total_count=${_freq_total_count##* }
      _freq_list=$(get_sampled_freq_list "$CUR_CORE" $_freq_list)
      _freq_sample_count=$(echo "$_freq_list" | wc -w 2>/dev/null)
      _freq_sample_count=${_freq_sample_count##* }
      if [ "$UV_FULL_OPP_SCAN" = "1" ]; then
        log "[*] OPP 全量扫描 core=$CUR_CORE: 共 ${_freq_total_count} 档。"
      elif [ "$_freq_sample_count" -lt "$_freq_total_count" ]; then
        log "[*] OPP 抽样 core=$CUR_CORE: 全量 ${_freq_total_count} 档，默认测试 ${_freq_sample_count} 档。需要全扫可设置 UV_FULL_OPP_SCAN=1。"
      fi
      _duration_per_freq=$_execute_duration
      _execute_result=0
      _tested_freq_count=0
      _skipped_freq_count=0
      for _freq in $_freq_list; do
        CURRENT_ACTION="execute_single_test freq core=$CUR_CORE val=$CUR_VAL freq=$_freq"
        log "[*] 锁定频率: ${_freq}kHz，压测 ${_duration_per_freq}s"
        lock_core_freq "$CUR_CORE" "$_freq"
        _lock_result=$?
        case "$_lock_result" in
          0)
            _tested_freq_count=$((_tested_freq_count + 1))
            ;;
          2)
            _skipped_freq_count=$((_skipped_freq_count + 1))
            log "[!] 频点 ${_freq}kHz 当前被系统钳位，跳过该频点，继续下一个可锁定频点。"
            restore_core_freq "$CUR_CORE" || true
            sleep 1
            continue
            ;;
          *)
            _execute_result=20
            break
            ;;
        esac
        stress_cpu "$CUR_CORE" "$_duration_per_freq"
        _execute_result=$?

        # 每次频点测试后强制冷却 2 秒，防止高频下热量极速堆积。
        sleep 2

        if [ "$_execute_result" -ne 0 ]; then
          break
        fi
      done
      restore_core_freq "$CUR_CORE" || _execute_result=20
      if [ "$_execute_result" -eq 0 ] && [ "$_tested_freq_count" -eq 0 ]; then
        log "[-] 所有频点都被系统钳位，无法完成有效频点覆盖。"
        _execute_result=20
      elif [ "$_skipped_freq_count" -gt 0 ]; then
        log "[!] 已跳过 ${_skipped_freq_count} 个当前不可锁定频点，其余可锁定频点已完成。"
      fi
    fi
  fi

  cleanup_stress_pids
  RUN_STATUS=idle
  TEST_BOOT_ID=$CURRENT_BOOT_ID
  STRESS_PIDS=""
  save_state || _execute_result=20
  return "$_execute_result"
}

record_best_and_advance() {
  _best_value=$CUR_VAL
  case "$CUR_CORE" in
    0) BEST_0=$_best_value ;;
    1) BEST_1=$_best_value ;;
    2) BEST_2=$_best_value ;;
    3) BEST_3=$_best_value ;;
  esac
  log "[+] $(get_core_name "$CUR_CORE") 安全余量复验通过，采用偏移 ${_best_value}。"
  reset_all || return 1

  CUR_CORE=$((CUR_CORE + 1))
  RUN_STATUS=idle
  STRESS_PIDS=""
  if [ "$CUR_CORE" -gt 3 ]; then
    CUR_CORE=3
    CUR_VAL=$BEST_3
    STAGE=joint
    PHASE=verify
    JOINT_RETRIES=0
  else
    CUR_VAL=$(get_start_value "$CUR_CORE")
    STAGE=testing
    PHASE=search
  fi
  save_state
}
schedule_confirmation_after_failure() {
  _failure_reason=$1
  if [ "$PHASE" = "search" ]; then
    _next_safe=$((CUR_VAL + SAFETY_MARGIN))
  else
    if [ "$CUR_VAL" -eq 0 ]; then
      log "[-] 0 偏移复验仍出现不稳定，故障不能归因于降压；停止自动测试。"
      RUN_STATUS=interrupted
      save_state || true
      return 1
    fi
    _next_safe=$((CUR_VAL + 1))
  fi
  _next_safe=$(clamp_to_zero "$_next_safe")
  log "[!] ${_failure_reason}：偏移 $CUR_VAL 未通过。"
  log "[*] 下一步以 $_next_safe 进行更长时间的安全余量复验。"
  CUR_VAL=$_next_safe
  PHASE=confirm
  RUN_STATUS=idle
  STRESS_PIDS=""
  reset_all || true
  save_state
}

run_single_stage() {
  while [ "$STAGE" = "testing" ]; do
    log ""
    log "============================================================"
    if [ "$PHASE" = "search" ]; then
      log ">>> 搜索 $(get_core_name "$CUR_CORE")：offset=$CUR_VAL <<<"
      _single_duration=$STRESS_TIME
    else
      log ">>> 安全余量复验 $(get_core_name "$CUR_CORE")：offset=$CUR_VAL <<<"
      _single_duration=$CONFIRM_STRESS_TIME
    fi

    execute_single_test "$_single_duration"
    _single_result=$?
    case "$_single_result" in
      0)
        if [ "$PHASE" = "confirm" ]; then
          record_best_and_advance || return 1
        elif [ "$CUR_VAL" -le "$MIN_NEG_OFFSET" ]; then
          _bounded_safe=$((CUR_VAL + SAFETY_MARGIN))
          _bounded_safe=$(clamp_to_zero "$_bounded_safe")
          log "[!] 已达到脚本安全下限 ${MIN_NEG_OFFSET}，不再继续降低。"
          CUR_VAL=$_bounded_safe
          PHASE=confirm
          RUN_STATUS=idle
          save_state || return 1
        else
          log "[+] offset=$CUR_VAL 通过 ${STRESS_TIME}s 有效负载，继续下一档。"
          CUR_VAL=$((CUR_VAL - 1))
          RUN_STATUS=idle
          save_state || return 1
        fi
        ;;
      10)
        schedule_confirmation_after_failure "负载进程异常退出，疑似计算不稳定" || return 1
        ;;
      20)
        log "[-] 测试环境无效，本轮不计入稳定性结论；恢复 0 偏移后停止。"
        reset_all || true
        RUN_STATUS=interrupted
        save_state || true
        return 1
        ;;
      *) return 1 ;;
    esac
  done
  return 0
}

backoff_all_best() {
  _old_best="$BEST_0 $BEST_1 $BEST_2 $BEST_3"
  BEST_0=$(clamp_to_zero $((BEST_0 + 1)))
  BEST_1=$(clamp_to_zero $((BEST_1 + 1)))
  BEST_2=$(clamp_to_zero $((BEST_2 + 1)))
  BEST_3=$(clamp_to_zero $((BEST_3 + 1)))
  if [ "$_old_best" = "$BEST_0 $BEST_1 $BEST_2 $BEST_3" ]; then
    return 1
  fi
  return 0
}

handle_joint_instability() {
  JOINT_RETRIES=$((JOINT_RETRIES + 1))
  if [ "$JOINT_RETRIES" -gt "$MAX_JOINT_RETRIES" ]; then
    log "[-] 联合验证失败次数超过 ${MAX_JOINT_RETRIES}，停止自动调整。"
    RUN_STATUS=interrupted
    reset_all || true
    save_state || true
    return 1
  fi
  if ! backoff_all_best; then
    log "[-] 所有偏移已回到 0，联合测试仍失败；停止，避免永久重启循环。"
    RUN_STATUS=interrupted
    reset_all || true
    save_state || true
    return 1
  fi
  RUN_STATUS=idle
  STRESS_PIDS=""
  reset_all || true
  save_state || return 1
  log "[*] 联合验证回退第 $JOINT_RETRIES 次: L=$BEST_0 M=$BEST_1 B=$BEST_2 CCI=$BEST_3"
  return 0
}

write_final_config() {
  _conf_tmp="$CONF_FILE.tmp.$$"
  if ! {
    echo "# Generated by uv_test.sh v3.0 after joint validation"
    echo "# Little Cores(0-3)"
    echo "little=$BEST_0"
    echo "# Middle Cores(4-6)"
    echo "middle=$BEST_1"
    echo "# Big Cores(7)"
    echo "big=$BEST_2"
    echo "# CCI"
    echo "cci=$BEST_3"
  } > "$_conf_tmp"; then
    rm -f "$_conf_tmp"
    return 1
  fi
  chmod 600 "$_conf_tmp" 2>/dev/null || true
  sync
  mv -f "$_conf_tmp" "$CONF_FILE" || {
    rm -f "$_conf_tmp"
    return 1
  }
  sync
}

show_final_report() {
  log ""
  log "============================================================"
  log "降压搜索、安全余量复验和联合验证均已完成。"
  log "保守推荐值: Little=$BEST_0, Middle=$BEST_1, Big=$BEST_2, CCI=$BEST_3"
  log "说明：有限时长压力测试不能保证所有应用和环境下绝对稳定。"
  if write_final_config; then
    log "[+] 已原子写入配置: $CONF_FILE"
  else
    log "[-] 写入配置失败；状态保留为 done，可修复存储问题后重新运行。"
    return 1
  fi
  log "[*] 日志: $LOG_FILE"
  log "============================================================"
  rm -f "$STATE_FILE"
  return 0
}

run_joint_stage() {
  while [ "$STAGE" = "joint" ]; do
    wait_for_safe_temperature || return 1
    log ""
    log "============================================================"
    log ">>> 联合验证：L=$BEST_0 M=$BEST_1 B=$BEST_2 CCI=$BEST_3 <<<"

    RUN_STATUS=running
    TEST_BOOT_ID=$CURRENT_BOOT_ID
    STRESS_PIDS=""
    save_state || return 1
    if ! apply_joint_offsets; then
      RUN_STATUS=interrupted
      reset_all || true
      save_state || true
      return 1
    fi

    stress_cpu 3 "$JOINT_STRESS_TIME"
    _joint_result=$?
    cleanup_stress_pids
    RUN_STATUS=idle
    STRESS_PIDS=""
    save_state || {
      reset_all || true
      return 1
    }

    case "$_joint_result" in
      0)
        # 联合验证通过后保留这些偏移；普通退出钩子不再自动归零。
        RESTORE_ON_EXIT=0
        STAGE=done
        PHASE=verify
        RUN_STATUS=idle
        save_state || return 1
        show_final_report
        return $?
        ;;
      10)
        log "[!] 联合负载出现计算进程异常，按组合不稳定处理。"
        handle_joint_instability || return 1
        ;;
      20)
        log "[-] 联合测试环境无效，本轮不回退参数；恢复 0 偏移后停止。"
        reset_all || true
        RUN_STATUS=interrupted
        save_state || true
        return 1
        ;;
    esac
  done
}

recover_running_state() {
  if [ "$TEST_BOOT_ID" = "$CURRENT_BOOT_ID" ]; then
    log "[!] 检测到同一次开机中的异常退出；不判定为降压崩溃，清理负载后原值重试。"
    cleanup_stress_pids
    reset_all || true
    RUN_STATUS=interrupted
    STRESS_PIDS=""
    save_state
    return $?
  fi

  log "[!] 测试运行期间设备发生重启，按当前偏移不稳定处理。"
  STRESS_PIDS=""
  RUN_STATUS=idle
  TEST_BOOT_ID=$CURRENT_BOOT_ID
  if [ "$STAGE" = "joint" ]; then
    handle_joint_instability
  elif [ "$STAGE" = "testing" ]; then
    schedule_confirmation_after_failure "设备在测试期间重启"
  else
    save_state
  fi
}

confirm_start() {
  echo "============================================================"
  echo "天玑 8100/9000 安全降压摸底 v3.0"
  echo "搜索 ${STRESS_TIME}s / 安全复验 ${CONFIRM_STRESS_TIME}s / 联合 ${JOINT_STRESS_TIME}s"
  echo "温度: 开始 <= ${START_TEMP}°C，强制停止 >= ${MAX_TEMP}°C"
  echo "偏移下限: ${MIN_NEG_OFFSET}，崩溃点安全回退: $SAFETY_MARGIN 档"
  echo "状态与日志目录: $STATE_DIR"
  echo "测试仍可能导致死机重启，请确认重要数据已经保存。"
  echo "============================================================"
  printf "是否开始？(y/n): "
  read -r _start_answer
  case "$_start_answer" in y|Y) return 0 ;; *) return 1 ;; esac
}

main() {
  preflight || exit 1
  acquire_lock || exit 1
  trap on_exit 0

  if [ -f "$STATE_FILE" ]; then
    if ! load_state_from "$STATE_FILE"; then
      log "[-] 状态文件格式无效，已拒绝执行；文件未被 source，也不会执行其中内容。"
      exit 1
    fi
  elif [ -f "$LEGACY_STATE_FILE" ]; then
    load_legacy_state || {
      log "[-] 旧版状态文件非法，拒绝迁移。"
      exit 1
    }
  else
    confirm_start || {
      echo "测试已取消。"
      exit 0
    }
    echo "=== 安全降压测试开始 $(date '+%Y-%m-%d %H:%M:%S') ===" > "$LOG_FILE"
    init_state || exit 1
  fi

  # 状态完成初始化后才安装清理信号，避免在极小的启动窗口写出残缺状态。
  trap 'on_signal INT' INT
  trap 'on_signal TERM' TERM
  trap 'on_signal HUP' HUP

  if [ "$RUN_STATUS" = "running" ]; then
    recover_running_state || exit 1
  elif [ "$RUN_STATUS" = "interrupted" ]; then
    log "[*] 从上次正常中断处继续，当前值不会被误判为崩溃点。"
    RUN_STATUS=idle
    STRESS_PIDS=""
    save_state || exit 1
  fi

  case "$STAGE" in
    testing)
      run_single_stage || exit 1
      [ "$STAGE" = "joint" ] && run_joint_stage
      ;;
    joint) run_joint_stage ;;
    done) show_final_report ;;
  esac
}

if [ "${UV_TEST_LIB_ONLY:-0}" != "1" ]; then
  main "$@"
fi
