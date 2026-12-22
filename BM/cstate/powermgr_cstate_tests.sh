#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2022 Intel Corporation
# @Author   wendy.wang@intel.com
# @Desc     Test script to verify Intel CPU Core Cstate functionality
# @History  Created Nov 01 2022 - Created

cd "$(dirname "$0")" 2>/dev/null || exit 1
source ../.env

CPU_SYSFS_PATH="/sys/devices/system/cpu"
CPU_BUS_SYSFS_PATH="/sys/bus/cpu/devices/"
CPU_IDLE_SYSFS_PATH="/sys/devices/system/cpu/cpuidle"
PKG_CST_CTL="0xe2"
MSR_PKG2="0x60d"
MSR_PKG6="0x3f9"

current_cpuidle_driver=$(cat "$CPU_IDLE_SYSFS_PATH"/current_driver)

# Turbostat tool is required to run core cstate cases
if which turbostat 1>/dev/null 2>&1; then
  turbostat -q sleep 1 1>/dev/null || block_test "Failed to run turbostat tool,
please check turbostat tool error message."
else
  block_test "Turbostat tool is required to run CSTATE cases,
please get it from latest upstream kernel-tools."
fi

# Perf tool is required to run this cstate perf cases
if which perf 1>/dev/null 2>&1; then
  perf list 1>/dev/null || block_test "Failed to run perf tool,
please check perf tool error message."
else
  block_test "perf tool is required to run CSTATE cases,
please get it from latest upstream kernel-tools."
fi

# msr-tools is required to run this cstate pc case
if which rdmsr 1>/dev/null 2>&1; then
  test_print_trc "rdmsr tool is available."
else
  block_test "msr-tools is required to run CSTATE cases."
fi

# stress tool is required to run cstate cases
if which stress 1>/dev/null 2>&1; then
  stress --help 1>/dev/null || block_test "Failed to run stress tool,
please check stress tool error message."
else
  block_test "stress tool is required to run cstate cases,
please get it from latest upstream kernel-tools."
fi

# This function is used to kill stress process if it is still running.
# We do this to release cpu resource.
do_kill_pid() {
  [[ $# -ne 1 ]] && die "You must supply 1 parameter"
  local upid="$1"
  upid=$(ps -e | awk '{if($1~/'"$upid"'/) print $1}')
  [[ -n "$upid" ]] && do_cmd "kill -9 $upid"
}

# Function to check tuned.service is enabled or disabled
# This may impact the cpu frequency when a workload is running
check_tuned_service() {
  # Check the status of tuned.service using systemctl
  if systemctl is-enabled --quiet tuned.service; then
    test_print_trc "tuned.service is enabled, which may change the performance profile and impact the CPU frequency,\
please consider disabling it with the command: 'sudo systemctl disable tuned.service', then reboot the system."
  else
    test_print_trc "tuned.service is disabled, so it will not impact the CPU frequency."
  fi
}

# Function to check if there is any package and core power limitation being asserted
# When CPU Frequency is lower than the expected value.
power_limit_check() {
  pkg_power_limitation_log=$(rdmsr -p 1 0x1b1 -f 11:11 2>/dev/null)
  test_print_trc "The power limitation log from package thermal status 0x1b1 bit 11 is: \
$pkg_power_limitation_log"

  core_power_limitation_log=$(rdmsr -p 1 0x19c -f 11:11 2>/dev/null)
  test_print_trc "The power limitation log from IA32 thermal status 0x19c bit 11 is: \
$core_power_limitation_log"

  hwp_cap_value=$(rdmsr -a 0x771)
  test_print_trc "MSR HWP Capabilities shows: $hwp_cap_value"

  hwp_req_value=$(rdmsr -a 0x774)
  test_print_trc "MSR HWP Request shows: $hwp_req_value"

  core_perf_limit_reason=$(rdmsr -a 0x64f 2>/dev/null)
  test_print_trc "The core perf limit reasons msr 0x64f value is: $core_perf_limit_reason"

  if [ "${pkg_power_limitation_log}" == "1" ] && [ "${core_power_limitation_log}" == "1" ]; then
    return 0
  else
    return 1
  fi
}

# Check idle-state names without inferring the ACPI table used.
test_cstate_table_name() {
  local cstate_name=""
  local name=""

  cstate_name=$(cat "$CPU_SYSFS_PATH"/cpu0/cpuidle/state*/name)
  name=$(echo "$cstate_name" | grep ACPI)
  if [[ -n $name ]]; then
    test_print_trc "$cstate_name"
    die "Intel_idle driver refers to ACPI cstate table."
  else
    test_print_trc "$cstate_name"
    test_print_trc "No ACPI-prefixed idle state names detected."
  fi
}

# Function to verify if current idle driver is intel_idle
check_intel_idle() {
  [[ $current_cpuidle_driver == "intel_idle" ]] || {
    block_test "If the platform does not support Intel_Idle driver yet, \
please ignore this test case."
  }
}

# Function to switch each core cstate
test_cstate_switch_idle() {
  local usage_before=()
  local usage_after=()
  local -a cpus=()
  local -a states=()
  local cpu_num=""
  local cpu_path state_path cpu state

  for cpu_path in "$CPU_BUS_SYSFS_PATH"/cpu[0-9]*; do
    [[ -d "$cpu_path" && ${cpu_path##*/} =~ ^cpu[0-9]+$ ]] || continue
    cpus+=("${cpu_path##*/}")
  done
  cpu_num=$(lscpu | grep "^CPU(s)" | awk '{print $2}')

  if ((${#cpus[@]} > 0)); then
    for cpu in "${cpus[@]}"; do
      states=()
      for state_path in "$CPU_BUS_SYSFS_PATH"/"$cpu"/cpuidle/state[0-9]*; do
        [[ -d "$state_path" && ${state_path##*/} =~ ^state[0-9]+$ ]] || continue
        states+=("${state_path##*/}")
      done
      if ((${#states[@]} > 0)); then
        for state in "${states[@]}"; do
          # Disable stateX of cpuX
          echo 1 >"${CPU_SYSFS_PATH}/${cpu}/cpuidle/${state}/disable"
        done
      else
        die "fail to get state node for $cpu"
      fi
    done
  else
    die "fail to get cpu sysfs directory"
  fi

  for state in "${states[@]}"; do
    test_print_trc ------ loop for "$state" ------

    # Count usage of the stateX of cpuX before enable stateX
    i=0
    while [[ "$i" != "$cpu_num" ]]; do
      usage_before[i]=$(cat "$CPU_SYSFS_PATH"/cpu"${i}"/cpuidle/"$state"/usage)
      [[ -n ${usage_before[i]} ]] || die "fail to count usage_before of $state of cpu${i}"
      i=$(("$i" + 1))
    done

    # Enable stateX of cpuX
    for cpu in "${cpus[@]}"; do
      echo 0 >"${CPU_SYSFS_PATH}/${cpu}/cpuidle/${state}/disable"
    done

    # Sleep and wait for entry of the state
    sleep 30

    # Count usage of the stateX for cpuX after enable stateX
    i=0
    while [[ "$i" != "$cpu_num" ]]; do
      usage_after[i]=$(cat "$CPU_SYSFS_PATH"/cpu"${i}"/cpuidle/"$state"/usage)
      [[ -n ${usage_after[i]} ]] || die "fail to count usage_after of $state of cpu${i}"
      i=$(("$i" + 1))
    done

    # Compare the usage to see if the cpuX enter stateX
    i=0
    while [[ "$i" != "$cpu_num" ]]; do
      if [[ ${usage_after[i]} -gt ${usage_before[i]} ]]; then
        test_print_trc "cpu${i} enter $state successfully"
      else
        die "cpu${i} fail to enter $state"
      fi
      i=$(("$i" + 1))
    done
  done
}

test_cstate_switch_intel_idle() {
  check_intel_idle
  test_cstate_switch_idle
}

# The Core C7 is only supported on Intel® Client platform
# This function is to check Core C7 residency during runtime
judge_cc7_residency_during_idle() {
  columns="Core,CPU%c1,CPU%c6,CPU%c7"
  turbostat_output=$(turbostat -i 10 --quiet \
    --show $columns sleep 10 2>&1)
  test_print_trc "$turbostat_output"
  CC7_val=$(echo "$turbostat_output" | grep -E "^-" | awk '{print $4}')
  test_print_trc "CPU Core C7 residency :$CC7_val"
  [[ $CC7_val == "0.00" ]] && die "CPU Core C7 residency is not available."

  # Judge whether CC7 residency is available during idle
  turbostat_CC7_value=$(echo "scale=2; $CC7_val > 0.00" | bc)
  [[ $turbostat_CC7_value -eq 1 ]] ||
    die "Did not get CPU Core C7 residency during idle \
when $current_cpuidle_driver is running."
  test_print_trc "CPU Core C7 residency is available during idle \
when $current_cpuidle_driver is running"
}

# The Core C7 is only supported on Intel® Client platforms
# This function is to check Core C7 residency for S2idle path
judge_cc7_residency_during_s2idle() {
  columns="Core,CPU%c1,CPU%c6,CPU%c7"
  turbostat_output=$(
    turbostat --show $columns \
      rtcwake -m freeze -s 15 2>&1
  )
  turbostat_output=$(grep "CPU%c7" -A1 <<<"$turbostat_output")
  test_print_trc "$turbostat_output"
  CC7_val=$(echo "$turbostat_output" | grep -E "^-" | awk '{print $4}')
  test_print_trc "CPU Core C7 residency :$CC7_val"
  [[ $CC7_val == "0.00" ]] && die "CPU Core C7 residency is not available."

  # Judge whether CC7 residency is available during idle
  turbostat_CC7_value=$(echo "scale=2; $CC7_val > 0.00" | bc)
  [[ $turbostat_CC7_value -eq 1 ]] ||
    die "Did not get CPU Core C7 residency during S2idle \
when $current_cpuidle_driver is running"
  test_print_trc "CPU Core C7 residency is available during S2idle \
when $current_cpuidle_driver is running."
}

# Check one residency sample per online core or PMU representative CPU.
# Ignore the summary row.
check_server_residency() {
  local column=$1
  local msr=$2
  local cpu siblings online output rc mask representatives
  local selection=core unit=core
  local cpu_map=""
  local -A cores=()

  if [[ -n ${3:-} ]]; then
    mask=$(cat "$3") || block_test "Cannot read module PMU cpumask"
    representatives=$(LC_ALL=C awk -v mask="$mask" 'BEGIN {
      n = split(mask, ranges, ",")
      if (!n) exit 1
      for (i = 1; i <= n; i++) {
        if (ranges[i] !~ /^[0-9]+(-[0-9]+)?$/) exit 1
        k = split(ranges[i], bounds, "-")
        first = bounds[1] + 0
        last = (k == 2 ? bounds[2] + 0 : first)
        if (last < first || last > 1048575) exit 1
        for (j = first; j <= last; j++) {
          if (seen[j]++) exit 1
          print j
        }
      }
    }') || block_test "Invalid module PMU cpumask: $mask"
    while IFS= read -r cpu; do
      [[ -d "$CPU_SYSFS_PATH/cpu$cpu" ]] ||
        block_test "Unknown module representative CPU $cpu"
      if [[ -f "$CPU_SYSFS_PATH/cpu$cpu/online" ]]; then
        online=$(cat "$CPU_SYSFS_PATH/cpu$cpu/online") ||
          block_test "Cannot read online status for CPU $cpu"
        [[ $online == 1 ]] || block_test "Module representative CPU $cpu is not online"
      fi
      cores["$cpu"]=1
      cpu_map+=" $cpu=$cpu"
    done <<< "$representatives"
    selection=$mask
    unit=module
    test_print_trc "Module PMU representative CPUs: $mask"
  else
    for cpu in "$CPU_SYSFS_PATH"/cpu[0-9]*; do
      [[ -d "$cpu" ]] || continue
      if [[ -f "$cpu/online" ]]; then
        online=$(cat "$cpu/online") || block_test "Cannot read $cpu/online"
        [[ $online == 0 ]] && continue
        [[ $online == 1 ]] || block_test "Invalid online status for $cpu"
      fi
      siblings=$(cat "$cpu/topology/thread_siblings_list") ||
        block_test "Cannot read core topology for $cpu"
      [[ -n $siblings ]] || block_test "Empty core topology for $cpu"
      cores["$siblings"]=1
      cpu_map+=" ${cpu##*/cpu}=$siblings"
    done
    [[ ${#cores[@]} -gt 0 ]] || block_test "No online cores found"

  fi
  [[ ${#cores[@]} -gt 0 ]] || block_test "No online $unit samples expected"

  output=$(LC_ALL=C turbostat -i 10 --quiet --cpu "$selection" \
    --show "CPU,$column" sleep 10 2>&1) ||
    block_test "Failed to measure $column: $output"
  test_print_trc "Turbostat log: $output"

  # A zero is a valid measurement but a failed entry test. Missing or
  # malformed samples are measurement failures, not evidence of entry.
  rc=0
  LC_ALL=C awk -v metric="$column" -v expected="${#cores[@]}" \
    -v cpu_map="$cpu_map" -v unit="$unit" '
    BEGIN {
      n = split(cpu_map, entries, " ")
      for (i = 1; i <= n; i++) {
        split(entries[i], pair, "=")
        groups[pair[1]] = pair[2]
      }
    }
    {
      for (i = 1; i <= NF; i++) {
        if ($i == "CPU") cpu_col = i
        if ($i == metric) value_col = i
      }
      if (cpu_col && value_col && $cpu_col == "CPU") {
        headers++
        next
      }
      if (!headers || NF == 0 || $cpu_col == "-") next
      if ($cpu_col !~ /^[0-9]+$/ || NF < cpu_col || NF < value_col ||
          !($cpu_col in groups) || seen[groups[$cpu_col]]++) {
        print "Invalid or duplicate " unit " sample: " $0
        invalid = 1
        next
      }
      value = $value_col
      if (value !~ /^[0-9]+([.][0-9]+)?$/ || value + 0 > 100) {
        print "Invalid " metric " sample: " $0
        invalid = 1
        next
      }
      count++
      if (value + 0 == 0) {
        print "CPU " $cpu_col " has zero " metric
        zero = 1
      }
    }
    END {
      printf "%s: %d/%d valid %s samples\n", metric, count, expected, unit
      if (invalid || headers != 1 || count != expected) exit 2
      if (zero) exit 10
    }
  ' <<< "$output" || rc=$?

  case $rc in
    0) test_print_trc "All reported ${unit}s have nonzero $column residency" ;;
    10)
      test_print_trc "Getting $column residency by reading MSR $msr:"
      rdmsr -a "$msr"
      die "At least one $unit has zero $column residency"
      ;;
    *) block_test "Incomplete or invalid $column residency measurement" ;;
  esac
}

# The Core C6 is the deepest cstate on Intel® Server platforms
test_server_all_cpus_deepest_cstate() {
  check_server_residency CPU%c6 0x3fd
}

# Verify Module C6 using enumerated PMU domains instead of CPU model IDs.
test_server_all_cpus_mc6() {
  local pmu=/sys/bus/event_source/devices/cstate_module
  local columns

  columns=$(LC_ALL=C turbostat --list 2>&1) ||
    block_test "Cannot enumerate turbostat columns: $columns"
  if [[ ! -d "$pmu" ]]; then
    if grep -Eq '(^|,)Mod%c6(,|$)' <<< "$columns"; then
      block_test "Module C6 is reported by turbostat but module PMU is unavailable"
    fi
    skip_test "Module C6 is not enumerated by the kernel or turbostat"
  fi
  [[ -r "$pmu/events/c6-residency" && -r "$pmu/cpumask" ]] ||
    block_test "Module C6 PMU event or cpumask is unavailable"
  grep -Eq '(^|,)Mod%c6(,|$)' <<< "$columns" ||
    block_test "Module C6 PMU is present but turbostat lacks Mod%c6"
  check_server_residency Mod%c6 0x664 "$pmu/cpumask"
}

# The Core C6 is only supported on Intel® Server platform
# This function is to check Core C6 residency during runtime
judge_cc6_residency_during_idle() {
  columns="Core,CPU%c1,CPU%c6"
  turbostat_output=$(turbostat -i 10 --quiet \
    --show $columns sleep 10 2>&1)
  test_print_trc "Turbostat log: $turbostat_output"
  CC6_val=$(echo "$turbostat_output" | grep -E "^-" | awk '{print $3}')
  test_print_trc "CPU Core C6 residency :$CC6_val"
  [[ -n $CC6_val ]] || die "CPU Core C6 residency is not available."

  # Judge whether CC6 residency is available during idle
  turbostat_CC6_value=$(echo "scale=2; $CC6_val > 0.00" | bc)
  if [[ $turbostat_CC6_value -eq 1 ]]; then
    test_print_trc "CPU Core C6 residency is available \
during idle when $current_cpuidle_driver is running"
  else
    die "Did not get CPU Core C6 residency during idle \
when $current_cpuidle_driver is running"
  fi
}

test_cpu_core_c7_residency_intel_idle() {
  check_intel_idle
  judge_cc7_residency_during_idle
}

test_cpu_core_c7_residency_intel_s2idle() {
  check_intel_idle
  judge_cc7_residency_during_s2idle
}

test_cpu_core_c6_residency_intel_idle() {
  check_intel_idle
  judge_cc6_residency_during_idle
}

cc_state_disable_enable() {
  local cc=$1
  local setting=$2

  for ((i = 0; i < cpu_num; i++)); do
    # Find Core Cx state
    cc_num=$(grep . /sys/devices/system/cpu/cpu0/cpuidle/state*/name |
      sed -n "/$cc$/p" | awk -F "/" '{print $8}' | cut -c 6)
    test_print_trc "Core $cc state name is: $cc_num"
    [[ -n "$cc_num" ]] || block_test "Did not get Core $cc state."
    # Change Core Cx state
    do_cmd "echo $setting > /sys/devices/system/cpu/cpu$i/cpuidle/state$cc_num/disable"
    deeper=$(("$cc_num" + 1))
    # Change deeper Core Cx state
    for ((j = deeper; j < state_num; j++)); do
      do_cmd "echo $setting > /sys/devices/system/cpu/cpu$i/cpuidle/state$j/disable"
    done
  done
}

disable_cc_check_pc() {
  local cc=$1
  local pc_y=$2
  local pc_n=$3
  local cpu_num=""
  local columns=""

  cpu_num=$(lscpu | grep "^CPU(s)" | awk '{print $2}')
  local state_path
  state_num=0
  for state_path in "$CPU_BUS_SYSFS_PATH"/cpu0/cpuidle/state[0-9]*; do
    [[ -d "$state_path" && ${state_path##*/} =~ ^state[0-9]+$ ]] || continue
    ((state_num+=1))
  done
  ((state_num > 0)) || block_test "No CPUIdle states found on cpu0"
  columns="Pkg%pc2,Pkg%pc3,Pkg%pc6,Pkg%pc7,Pkg%pc8,Pkg%pc9,Pk%pc10"

  cc_state_disable_enable "$cc" 1

  # Check Package Cstates, CC10 disable--> expect PC8 only
  # CC8 and deeper disable--> PC6 only
  tc_out=$(turbostat -q --show $columns -i 1 sleep 20 2>&1)
  [[ -n "$tc_out" ]] || die "Did not get turbostat log"
  test_print_trc "turbostat tool output: $tc_out"
  pc_y_res=$(echo "$tc_out" |
    awk '{for(k=0;++k<=NF;)a[k]=a[k]?a[k] FS $k:$k} END{for(k=0;k++<NF;)print a[k]}' |
    grep "$pc_y" | awk -F " " '{print $3}')
  pc_n_res=$(echo "$tc_out" |
    awk '{for(k=0;++k<=NF;)a[k]=a[k]?a[k] FS $k:$k} END{for(k=0;k++<NF;)print a[k]}' |
    grep "$pc_n" | awk -F " " '{print $3}')
  [[ -n "$pc_y_res" ]] || die "Did not get $pc_y state."
  [[ -n "$pc_n_res" ]] || die "Did not get $pc_n state."
  if [[ $(echo "scale=2; $pc_y_res > 0.00" | bc) -eq 1 ]] && [[ $pc_n_res == "0.00" ]]; then
    cc_state_disable_enable "$cc" 0
    test_print_trc "Expected to get $pc_y only when disable $cc and deeper state.\
$pc_y residency: $pc_y_res; $pc_n residency: $pc_n_res"
  else
    cc_state_disable_enable "$cc" 0
    die "Did not get $pc_y residency after disable $cc and deeper states. \
$pc_y residency: $pc_y_res; $pc_n residency: $pc_n_res"
  fi
}

# perf tool listed cstate is based on kernel MSRs, turbostat tool listed
# cstate is based on user space MSRs, these two outputs should be aligned
# also client and server platforms support different core and pkg cstates.
perf_client_cstate_list() {
  tc_out=$(turbostat -q --show idle sleep 1 2>&1)
  [[ -n "$tc_out" ]] || block_test "Did not get turbostat log"
  test_print_trc "turbostat tool output: $tc_out"
  tc_out_cstate_list=$(echo "$tc_out" | grep -E "^POLL")

  perf_cstates=$(perf list | grep cstate | grep "Kernel PMU event")
  [[ -n "$perf_cstates" ]] || block_test "Did not get cstate events by perf list"
  test_print_trc "perf list shows cstate events: $perf_cstates"
  perf_core_cstate_num=$(perf list | grep "Kernel PMU event" | grep -c cstate_core)
  for ((i = 1; i <= perf_core_cstate_num; i++)); do
    perf_core_cstate=$(perf list | grep "Kernel PMU event" | grep cstate_core | sed -n "$i, 1p")
    if [[ $perf_core_cstate =~ c1 ]] && [[ $tc_out_cstate_list =~ CPU%c1 ]]; then
      test_print_trc "$perf_core_cstate is supported and aligned with turbostat"
    elif [[ $perf_core_cstate =~ c6 ]] && [[ $tc_out_cstate_list =~ CPU%c6 ]]; then
      test_print_trc "$perf_core_cstate is supported and aligned with turbostat"
    elif [[ $perf_core_cstate =~ c7 ]] && [[ $tc_out_cstate_list =~ CPU%c7 ]]; then
      test_print_trc "$perf_core_cstate is supported and aligned with turbostat"
    else
      die "perf list shows unexpected core_cstate event."
    fi
  done

  perf_pkg_cstate_num=$(perf list | grep "Kernel PMU event" | grep -c cstate_pkg)
  for ((i = 1; i <= perf_pkg_cstate_num; i++)); do
    perf_pkg_cstate=$(perf list | grep "Kernel PMU event" | grep cstate_pkg | sed -n "$i, 1p")
    if [[ $perf_pkg_cstate =~ c2 ]] && [[ $tc_out_cstate_list =~ Pkg%pc2 ]]; then
      test_print_trc "$perf_pkg_cstate is supported and aligned with turbostat"
    elif [[ $perf_pkg_cstate =~ c3 ]] && [[ $tc_out_cstate_list =~ Pkg%pc3 ]]; then
      test_print_trc "$perf_pkg_cstate is supported and aligned with turbostat"
    elif [[ $perf_pkg_cstate =~ c6 ]] && [[ $tc_out_cstate_list =~ Pkg%pc6 ]]; then
      test_print_trc "$perf_pkg_cstate is supported and aligned with turbostat"
    elif [[ $perf_pkg_cstate =~ c7 ]] && [[ $tc_out_cstate_list =~ Pkg%pc7 ]]; then
      test_print_trc "$perf_pkg_cstate is supported and aligned with turbostat"
    elif [[ $perf_pkg_cstate =~ c8 ]] && [[ $tc_out_cstate_list =~ Pkg%pc8 ]]; then
      test_print_trc "$perf_pkg_cstate is supported and aligned with turbostat"
    elif [[ $perf_pkg_cstate =~ c9 ]] && [[ $tc_out_cstate_list =~ Pkg%pc9 ]]; then
      test_print_trc "$perf_pkg_cstate is supported and aligned with turbostat"
    elif [[ $perf_pkg_cstate =~ c10 ]] && [[ $tc_out_cstate_list =~ Pk%pc10 ]]; then
      test_print_trc "$perf_pkg_cstate is supported and aligned with turbostat"
    else
      die "perf list shows unexpected pkg_cstate event."
    fi
  done
}

override_residency_latency() {
  local idle_debugfs="/sys/kernel/debug/intel_idle"
  test_print_trc "Will override state3 with new target residency:100 us,new exit latency value\
to 30 us:"
  [[ -e "$idle_debugfs"/control ]] || block_test "Intel idle debugfs file does not exist"
  do_cmd "echo 3:100:30 > $idle_debugfs/control"

  test_print_trc "Switch to the default intel idle driver"
  do_cmd "echo > $idle_debugfs/control"

  test_print_trc "Change two changes together"
  do_cmd "echo 1:0:10 3:100:30 > $idle_debugfs/control"

  test_print_trc "Switch to the default intel idle driver"
  do_cmd "echo > $idle_debugfs/control"
}

# Server platforms support different core cstate and package cstate
perf_server_cstate_list() {
  tc_out=$(turbostat -q --show idle sleep 1 2>&1)
  [[ -n "$tc_out" ]] || block_test "Did not get turbostat log"
  test_print_trc "turbostat tool output: $tc_out"
  tc_out_cstate_list=$(echo "$tc_out" | grep -E "POLL")

  perf_cstates=$(perf list | grep cstate | grep "Kernel PMU event")
  [[ -n "$perf_cstates" ]] || block_test "Did not get cstate events by perf list"
  test_print_trc "perf list shows cstate events: $perf_cstates"
  perf_core_cstate_num=$(perf list | grep "Kernel PMU event" | grep -c cstate_core)
  for ((i = 1; i <= perf_core_cstate_num; i++)); do
    perf_core_cstate=$(perf list | grep "Kernel PMU event" | grep cstate_core | sed -n "$i, 1p")
    if [[ $perf_core_cstate =~ c1 ]] && [[ $tc_out_cstate_list =~ CPU%c1 ]]; then
      test_print_trc "$perf_core_cstate is supported and aligned with turbostat"
    elif [[ $perf_core_cstate =~ c6 ]] && [[ $tc_out_cstate_list =~ CPU%c6 ]]; then
      test_print_trc "$perf_core_cstate is supported and aligned with turbostat"
    else
      die "perf list shows unexpected core_cstate event."
    fi
  done

  perf_pkg_cstate_num=$(perf list | grep "Kernel PMU event" | grep -c cstate_pkg)
  for ((i = 1; i <= perf_pkg_cstate_num; i++)); do
    perf_pkg_cstate=$(perf list | grep "Kernel PMU event" | grep cstate_pkg | sed -n "$i, 1p")
    if [[ $perf_pkg_cstate =~ c2 ]] && [[ $tc_out_cstate_list =~ Pkg%pc2 ]]; then
      test_print_trc "$perf_pkg_cstate is supported and aligned with turbostat"
    elif [[ $perf_pkg_cstate =~ c6 ]] && [[ $tc_out_cstate_list =~ Pkg%pc6 ]]; then
      test_print_trc "$perf_pkg_cstate is supported and aligned with turbostat"
    else
      die "perf list shows unexpected pkg_cstate event."
    fi
  done
}

# Verify if server cstate_core or cstate_pkg pmu event updates during idle
perf_server_cstat_update() {
  local cstate_name=$1

  perf_cstates=$(perf list | grep "Kernel PMU event" | grep "$cstate_name" 2>&1)
  perf_cstates_num=$(perf list | grep "Kernel PMU event" | grep -c "$cstate_name" 2>&1)
  [[ -n $perf_cstates ]] || block_test "Did not get $cstate_name event by perf list"

  # Sleep 20 seconds to capture the cstate counter update
  for ((i = 1; i <= perf_cstates_num; i++)); do
    perf_cstate=$(echo "$perf_cstates" | awk '{print $1}' | sed -n "$i, 1p" 2>&1)
    test_print_trc "perf event name: $perf_cstate"
    option="$option -e $perf_cstate"
    test_print_trc "option name: $option"
  done
  do_cmd "perf stat -o out.txt --per-socket $option sleep 20"
  test_print_trc "$cstate_name perf events log:"
  do_cmd "cat out.txt"
  perf_cstates_sockets=$(grep cstate out.txt | awk '{print $NF}' | wc -l 2>&1)

  if ! counter=$(grep cstate out.txt | awk '{print $3}'); then
    block_test "Did not get $cstate_name perf event: $counter"
  else
    for ((i = 1; i <= perf_cstates_sockets; i++)); do
      perf_cstat_counter=$(grep cstate out.txt | awk '{print $3}' | sed -n "$i, 1p" 2>&1)
      perf_cstat_name=$(grep cstate out.txt | awk '{print $4}' | sed -n "$i, 1p" 2>&1)
      if [[ $perf_cstat_counter -eq 0 ]]; then
        die "$perf_cstat_name event counter shows 0"
      else
        test_print_trc "$perf_cstat_name event counter is updated"
      fi
    done
  fi
}

# Discover online package IDs or package-die pairs independently of perf.
server_package_ids() {
  local cpu pkg online die
  for cpu in "$CPU_SYSFS_PATH"/cpu[0-9]*; do
    [[ -d "$cpu" ]] || return 1
    if [[ -f "$cpu/online" ]]; then
      online=$(cat "$cpu/online") || return 1
      [[ $online == 0 ]] && continue
      [[ $online == 1 ]] || return 1
    fi
    pkg=$(cat "$cpu/topology/physical_package_id") || return 1
    [[ $pkg =~ ^[0-9]+$ ]] || return 1
    if [[ ${1:-} == die ]]; then
      read -r die < "$cpu/topology/die_id" || return 1
      [[ $die =~ ^[0-9]+$ ]] || return 1
      printf '%s-D%s\n' "$pkg" "$die"
    else
      printf '%s\n' "$pkg"
    fi
  done
}

# Match CPU identity before sharing a platform-specific MSR decoding.
package_cpu_identity() {
  LC_ALL=C awk -v cpu="$1" '
    BEGIN { RS=""; FS="\n" }
    {
      id=vendor=family=model=stepping=""
      for (i=1; i<=NF; i++) {
        split($i, fields, ":")
        key=fields[1]; value=fields[2]
        gsub(/[[:space:]]/, "", key)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
        if (key=="processor") id=value
        if (key=="vendor_id") vendor=value
        if (key=="cpufamily") family=value
        if (key=="model") model=value
        if (key=="stepping") stepping=value
      }
      if (id==cpu && vendor!="" && family~/^[0-9]+$/ &&
          model~/^[0-9]+$/ && stepping~/^[0-9]+$/) {
        print vendor ":" family ":" model ":" stepping
        found=1
        exit
      }
    }
    END { if (!found) exit 1 }
  ' /proc/cpuinfo
}

# Normalize hexadecimal text without signed shell arithmetic.
package_limit_raw() {
  local raw=$1
  raw=${raw,,}
  raw=${raw#0x}
  [[ $raw =~ ^[0-9a-f]+$ ]] || return 1
  raw=${raw#"${raw%%[!0]*}"}
  printf '%s\n' "${raw:-0}"
}

# Use turbostat's platform-specific decoding, not the raw MSR encoding.
# Return 0 if all packages allow the state, 1 if none do, 2 otherwise.
package_state_allowed() {
  local target=$1 log=$2 packages=$3 line cpu pkg depth label
  local allowed=0 denied=0 missing=0
  local raw identity key path online known_depth
  local -A limits=() decoded_cpu=() decoded_raw=() known=() inferred=()
  local raw_pattern='MSR_PKG_CST_CONFIG_CONTROL:[[:space:]]*0x([[:xdigit:]]+)'
  local pattern='cpu([0-9]+):.*pkg-cstate-limit=[0-9]+[[:space:]]*\(([^)]+)\)'
  local old_pattern='cpu([0-9]+):.*pkg-cstate-limit=[0-9]+:[[:space:]]*(pc[0-9]+[nrs]?|unlimited|unknown|reserved)'

  while IFS= read -r line; do
    if [[ $line =~ $pattern ]] || [[ $line =~ $old_pattern ]]; then
      cpu=${BASH_REMATCH[1]}
      label=${BASH_REMATCH[2]}
      pkg=$(cat "$CPU_SYSFS_PATH/cpu$cpu/topology/physical_package_id") || return 2
      case "$label" in
        pc0|pc1|pc2|pc3|pc4|pc6|pc6n|pc6r|pc7|pc7s|pc8|pc9|pc10)
          depth=${label#pc}
          depth=${depth%[nrs]}
          ;;
        unlimited) depth=100 ;;
        *) return 2 ;;
      esac
      if [[ -n ${limits[$pkg]+x} && ${limits[$pkg]} != "$depth" ]]; then
        return 2
      fi
      limits[$pkg]=$depth
      if [[ $line =~ $raw_pattern ]]; then
        raw=$(package_limit_raw "${BASH_REMATCH[1]}") || return 2
        decoded_cpu[$cpu]=$depth
        decoded_raw[$cpu]=$raw
      fi
    fi
  done <<< "$log"

  while IFS= read -r pkg; do
    [[ -n ${limits[$pkg]+x} ]] || missing=1
  done <<< "$packages"

  # Older turbostat may decode only one CPU on a multi-package system.
  # Reuse a decoding only for matching CPU identity and unchanged raw MSR.
  if ((missing)); then
    for cpu in "${!decoded_cpu[@]}"; do
      identity=$(package_cpu_identity "$cpu") || return 2
      raw=$(rdmsr -p "$cpu" 0xe2) || return 2
      raw=$(package_limit_raw "$raw") || return 2
      [[ $raw == "${decoded_raw[$cpu]}" ]] || return 2
      key="$identity/$raw"
      if [[ -n ${known[$key]+x} && ${known[$key]} != "${decoded_cpu[$cpu]}" ]]; then
        return 2
      fi
      known[$key]=${decoded_cpu[$cpu]}
    done
    for path in "$CPU_SYSFS_PATH"/cpu[0-9]*; do
      [[ -d $path ]] || return 2
      if [[ -f "$path/online" ]]; then
        online=$(cat "$path/online") || return 2
        [[ $online == 0 ]] && continue
        [[ $online == 1 ]] || return 2
      fi
      pkg=$(cat "$path/topology/physical_package_id") || return 2
      [[ $pkg =~ ^[0-9]+$ ]] || return 2
      [[ -n ${limits[$pkg]+x} ]] && continue
      cpu=${path##*/cpu}
      identity=$(package_cpu_identity "$cpu") || return 2
      raw=$(rdmsr -p "$cpu" 0xe2) || return 2
      raw=$(package_limit_raw "$raw") || return 2
      key="$identity/$raw"
      [[ -n ${known[$key]+x} ]] || return 2
      known_depth=${known[$key]}
      if [[ -n ${inferred[$pkg]+x} && ${inferred[$pkg]} != "$known_depth" ]]; then
        return 2
      fi
      inferred[$pkg]=$known_depth
    done
    for pkg in "${!inferred[@]}"; do
      limits[$pkg]=${inferred[$pkg]}
      test_print_trc "Package $pkg limit inferred from matching CPU identity and raw MSR"
    done
  fi

  while IFS= read -r pkg; do
    [[ -n ${limits[$pkg]+x} ]] || return 2
    if ((limits[$pkg] >= target)); then
      ((allowed+=1))
    else
      ((denied+=1))
    fi
  done <<< "$packages"
  ((allowed > 0 && denied == 0)) && return 0
  ((denied > 0 && allowed == 0)) && return 1
  return 2
}

require_package_state() {
  local target=$1 packages log rc=0
  packages=$(server_package_ids) || block_test "Cannot discover online packages"
  packages=$(printf '%s\n' "$packages" | sort -un)
  [[ -n $packages ]] || block_test "No online packages found"
  log=$(LC_ALL=C turbostat --debug sleep 1 2>&1) ||
    block_test "Cannot read package C-state limit: $log"
  package_state_allowed "$target" "$log" "$packages" || rc=$?
  case "$rc" in
    0) test_print_trc "PC$target allowed by decoded package limit on all packages" ;;
    1) skip_test "PC$target excluded by current package C-state limit" ;;
    *) block_test "Cannot establish uniform PC$target applicability across packages" ;;
  esac
}

# Require one complete sample per online socket or die. Report missing
# measurements before deciding whether a valid counter stayed at zero.
check_package_perf_counts() {
  local output=$1 ids=$2 event=$3
  local unit instances count name rest id zero=0
  local -A expected=() seen=()
  while IFS= read -r id; do
    expected["S$id"]=1
  done <<< "$ids"
  while read -r unit instances count name rest; do
    [[ $unit =~ ^S[0-9] ]] || continue
    if [[ ! $unit =~ ^S[0-9]+(-D[0-9]+)?$ || -z ${expected[$unit]+x} ||
          -n ${seen[$unit]+x} || ! $instances =~ ^[1-9][0-9]*$ ||
          ( $event == cstate_die/* && $instances != 1 ) || ! $count =~ ^[0-9]+$ ||
          $name != "$event" ]]; then
      block_test "Invalid perf sample: $unit $instances $count $name $rest"
    fi
    seen[$unit]=1
    test_print_trc "$unit $event counter: $count"
    [[ $count =~ ^0+$ ]] && zero=1
  done <<< "$output"
  [[ ${#seen[@]} -eq ${#expected[@]} ]] || block_test "Missing perf samples for $event"
  test_print_trc "$event: ${#seen[@]}/${#expected[@]} valid samples"
  [[ $zero == 0 ]] || die "$event has at least one zero counter"
}

perf_package_state_update() {
  local target=$1 pmu scope ids event output
  local root=/sys/bus/event_source/devices
  require_package_state "$target"
  if [[ -r "$root/cstate_pkg/events/c$target-residency" ]]; then
    pmu=cstate_pkg
    scope=socket
  elif [[ -r "$root/cstate_die/events/c$target-residency" ]]; then
    pmu=cstate_die
    scope=die
  else
    block_test "No package or die PMU event for C$target residency"
  fi
  ids=$(server_package_ids "$scope") || block_test "Cannot discover online $scope IDs"
  [[ -n $ids ]] || block_test "No online $scope IDs found"
  event="$pmu/c$target-residency/"
  output=$(LC_ALL=C perf stat -a "--per-$scope" --no-big-num -e "$event" sleep 20 2>&1) ||
    block_test "perf failed for $event: $output"
  test_print_trc "Package perf log: $output"
  check_package_perf_counts "$output" "$ids" "$event"
}

# Function to check if the server platform can enter the runtime PC2 state
# by reading the data using the turbostat tool
runtime_pc2_entry() {
  local pc2_val=""
  local time_to_enter_pc2=10

  require_package_state 2

  pkg_cst_ctl=$(rdmsr -a $PKG_CST_CTL 2>/dev/null)

  msr_pkg2_before=$(rdmsr -a $MSR_PKG2 2>/dev/null)
  test_print_trc "MSR_PKG_C2_RESIDENCY before: $msr_pkg2_before"

  sleep $time_to_enter_pc2

  columns="Core,CPU,CPU%c1,CPU%c6,Pkg%pc2,Pkg%pc6"
  turbostat_output=$(turbostat -i 10 --quiet --show $columns sleep 10 2>&1)
  test_print_trc "turbostat log: $turbostat_output"

  pc2_val=$(echo "$turbostat_output" | awk '/^-/{print $5}')
  msr_pkg2_after=$(rdmsr -a $MSR_PKG2 2>/dev/null)
  test_print_trc "MSR_PKG_C2_RESIDENCY after: $msr_pkg2_after"

  [[ -n $pc2_val ]] || block_test "PC2 was not detected by the turbostat tool.
Please check the turbostat tool version or if the BIOS has disabled Pkg cstate."
  test_print_trc "PC2 residency for all CPUs: $pc2_val"
  test_print_trc "MSR_PKG_CST_CONFIG_CONTROL: $pkg_cst_ctl"

  if [ "$(echo "scale=2; $pc2_val > 0.01" | bc)" -eq 1 ]; then
    test_print_trc "The system successfully enters the runtime PC2 state."
  else
    die "The system fails to enter the runtime PC2 state."
  fi
}

# Function to check if the server platform can enter the runtime PC6 state
# by reading the data using the turbostat tool
runtime_pc6_entry() {
  local pc6_residency=""
  local time_to_enter_pc6=10

  require_package_state 6

  # Read MSR_PKG_CST_CONFIG_CONTROL: 0xe2
  pkg_cst_ctl=$(rdmsr -a $PKG_CST_CTL 2>/dev/null)

  # Read MSR_PKG_C6_RESIDENCY: 0x3f9
  msr_pkg6_before=$(rdmsr -a $MSR_PKG6 2>/dev/null)
  test_print_trc "MSR_PKG_C6_RESIDENCY before: $msr_pkg6_before"

  sleep $time_to_enter_pc6

  # Check PC6 residency after idling for the specified time
  columns="Core,CPU,CPU%c1,CPU%c6,Pkg%pc2,Pkg%pc6"
  turbostat_output=$(turbostat -i 10 --quiet --show $columns sleep 10 2>&1)
  test_print_trc "turbostat log: $turbostat_output"
  pc6_residency=$(echo "$turbostat_output" | grep -E "^-" | awk '{print $6}')
  msr_pkg6_after=$(rdmsr -a $MSR_PKG6 2>/dev/null)
  test_print_trc "MSR_PKG_C6_RESIDENCY after: $msr_pkg6_after"

  [ -z "$pc6_residency" ] && die "Did not receive PC6 data from the turbostat tool.
Please check the turbostat tool version or if the BIOS has disabled Pkg cstate."
  test_print_trc "PC6 residency for all CPUs: $pc6_residency"
  test_print_trc "MSR_PKG_CST_CONFIG_CONTROL: $pkg_cst_ctl"

  if [ "$(echo "scale=2; $pc6_residency > 0.01" | bc)" -eq 1 ]; then
    test_print_trc "The system has entered the runtime PC6 state."
  else
    die "The system has failed to enter the runtime PC6 state."
  fi
}

# Function to check runtime PC6 residency and stability
runtime_pc6_residency() {
  local policy=${LKVS_PC6_POLICY:-strict} i output value stats
  local -a samples=()

  require_package_state 6
  [[ $policy == strict || $policy == average ]] || block_test "Unknown PC6 policy: $policy"
  test_print_trc "PC6 residency policy: $policy"
  for ((i = 1; i <= 10; i++)); do
    output=$(LC_ALL=C turbostat --quiet --show Core,CPU,Pkg%pc6 sleep 10 2>&1) ||
      block_test "Cycle $i: turbostat failed: $output"
    value=$(LC_ALL=C awk '
      $1 == "Core" && $2 == "CPU" && $3 == "Pkg%pc6" { header = 1 }
      $1 == "-" && $2 == "-" {
        if (!header || NF != 3 || $3 !~ /^[0-9]+([.][0-9][0-9]?)?$/ || $3 > 100) exit 1
        print $3
        n++
      }
      END { if (n != 1) exit 1 }
    ' <<< "$output") || block_test "Cycle $i: invalid PC6 summary: $output"
    samples+=("$value")
    test_print_trc "Cycle $i: PC6 residency $value%"
  done

  # Keep the original per-cycle threshold unless average mode is requested.
  stats=$(printf '%s\n' "${samples[@]}" | LC_ALL=C awk -v policy="$policy" '
    NR == 1 { min = max = $1 }
    {
      if ($1 < min) min = $1
      if ($1 > max) max = $1
      if ($1 <= 70.01) low++
      sum += int($1 * 100 + 0.5)
    }
    END {
      printf "PC6 min=%.2f%% max=%.2f%% mean=%.3f%% low=%d/%d", min, max, sum/(100 * NR), low, NR
      if (min <= 5.01 || (policy == "strict" ? low > 0 : sum <= 7001 * NR)) exit 1
    }
  ') || die "$policy policy failed: $stats"
  test_print_trc "$policy policy passed: $stats"
}

# Function to check if the deepest PC6 counter is available after CPU offline and online
offline_cpu_pc() {
  local pc=$1
  local pc_ori=""
  local pc_af=""
  local cpus_num=""

  cpus_num=$(lscpu | grep "On-line CPU(s) list" | awk -F "-" '{print $NF}' 2>&1)

  test_print_trc "Reading the deepest Package cstate counter before CPU offline"
  pc_ori=$(rdmsr "$pc" 2>&1)
  dec_pc_ori=$((16#$pc_ori))
  if [[ -n "$dec_pc_ori" ]]; then
    test_print_trc "The deepest Package cstate counter before CPU offline is available: $dec_pc_ori"
  else
    die "The deepest Package cstate counter before CPU offline is not available: $dec_pc_ori"
  fi

  # Offline all the CPUs except CPU0
  for ((i = 1; i <= cpus_num; i++)); do
    do_cmd "echo 0 > /sys/devices/system/cpu/cpu$i/online"
  done

  # Read the deepest Package cstate counter residency after CPU offline
  test_print_trc "Reading the deepest Package cstate counter after CPU offline"
  pc_res_bf=$(rdmsr "$pc" 2>&1)
  dec_pc_res_bf=$((16#$pc_res_bf))
  test_print_trc "The deepest Package cstate counter after CPU offline: $dec_pc_res_bf"
  sleep 20
  pc_res_af=$(rdmsr "$pc" 2>&1)
  dec_pc_res_af=$((16#$pc_res_af))
  test_print_trc "The deepest Package cstate counter after CPU offline and idle: $dec_pc_res_af"

  # Online all the CPUs
  for ((i = 1; i <= cpus_num; i++)); do
    do_cmd "echo 1 > /sys/devices/system/cpu/cpu$i/online"
  done

  # Check if the PC6 counter is updated after CPU offline, if offline CPUs are stucked in C1
  # PC6 will not be available
  if [[ -n "$dec_pc_res_bf" ]] && [[ -n "$dec_pc_res_af" ]] && ((dec_pc_res_af > dec_pc_res_bf)); then
    test_print_trc "The deepest Package cstate counter is updated after CPU offline"
  else
    die "The deepest Package cstate counter after CPU offline is not updated."
  fi

  # Recheck the PC6 counter after CPUs online
  test_print_trc "Reading the deepest Package cstate counter after CPU online"
  pc_af=$(rdmsr "$pc" 2>&1)
  dec_pc_af=$((16#$pc_af))
  if [[ -n "$pc_af" ]] && ((dec_pc_af > dec_pc_ori)); then
    test_print_trc "The deepest Package cstate counter after CPU online is updated: $dec_pc_af"
  else
    die "The deepest Package cstate counter after CPU online is not updated: $dec_pc_af"
  fi
}

# Function to check the core cstae residency after CPU1 offline and online
# Server CC1 residency MSR: 0x660, CC6 residency MSR: 0x3fd, TSC MSR: 0x10
ccstate_res_offline_online() {
  local tcs=$1
  local cc1=$2
  local cc6=$3

  tsc_bf=$(rdmsr -p 1 "$tcs" 2>&1)
  cc1_bf=$(rdmsr -p 1 "$cc1" 2>&1)
  cc6_bf=$(rdmsr -p 1 "$cc6" 2>&1)

  tsc_bf_dec=$((16#$tsc_bf))
  cc1_bf_dec=$((16#$cc1_bf))
  cc6_bf_dec=$((16#$cc6_bf))
  test_print_trc "tsc before counter: $tsc_bf_dec"
  test_print_trc "cc1 before counter: $cc1_bf_dec"
  test_print_trc "cc6 before counter: $cc6_bf_dec"

  # Offline CPU1
  do_cmd "echo 0 > /sys/devices/system/cpu/cpu1/online"

  test_print_trc "Sleep 10 seconds:"
  sleep 10

  # Online CPU1
  do_cmd "echo 1 > /sys/devices/system/cpu/cpu1/online"

  tsc_af=$(rdmsr -p 1 "$tcs" 2>&1)
  cc1_af=$(rdmsr -p 1 "$cc1" 2>&1)
  cc6_af=$(rdmsr -p 1 "$cc6" 2>&1)

  tsc_af_dec=$((16#$tsc_af))
  cc1_af_dec=$((16#$cc1_af))
  cc6_af_dec=$((16#$cc6_af))
  test_print_trc "tsc after counter: $tsc_af_dec"
  test_print_trc "cc1 after counter: $cc1_af_dec"
  test_print_trc "cc6 after counter: $cc6_af_dec"

  # Check the residency of CPU1 C1 and CPU1 C6
  # Expect CC6 residency is larger than 90%, CC1 residency is less than 10%
  tsc_delta=$((tsc_af_dec - tsc_bf_dec))
  cc1_delta=$((cc1_af_dec - cc1_bf_dec))
  cc6_delta=$((cc6_af_dec - cc6_bf_dec))
  cc1_res=$((cc1_delta * 100 / tsc_delta))
  cc6_res=$((cc6_delta * 100 / tsc_delta))
  test_print_trc "CPU1 C1 residency: $cc1_res%"
  test_print_trc "CPU1 C6 residency: $cc6_res%"

  if [[ "$cc1_res" -lt 10 ]]; then
    test_print_trc "CPU1 C1 residency is less than 10%"
  else
    die "CPU1 C1 residency is not less than 10%."
  fi

  if [[ "$cc6_res" -gt 90 ]]; then
    test_print_trc "CPU1 C6 residency is larger than 90%"
  else
    die "CPU1 C6 residency is not larger than 90%."
  fi
}

# For an explicitly requested shallow-idle experiment, use the lowest
# advertised multi-core bin. Do not infer active core counts from Busy%.
turbo_reference_mhz() {
  local policy=$1
  LC_ALL=C awk -v policy="$policy" '
    $6 == "MHz" && $7 == "max" && $8 == "turbo" {
      if ($5 !~ /^[0-9]+([.][0-9]+)?$/ || $5 <= 0) exit 1
      if (policy == "lowest" && ($9 !~ /^[1-9][0-9]*$/ || $10 != "active")) exit 1
      if (!max || $5 > max) max = $5
      if (!min || $5 < min) min = $5
    }
    END {
      if (!max || (policy == "lowest" && min == max)) exit 1
      print (policy == "lowest" ? min : max)
    }
  '
}

# Only POLL and C1E may opt into the experimental reference.
verify_single_cpu_freq() {
  local state=${1:-default} policy=highest
  local stress_pid cpu_stat cpu_stat_debug max_freq current_freq delta turbo_on
  local cpu_no_turbo_mode="$CPU_SYSFS_PATH/intel_pstate/no_turbo"

  if [[ $state == POLL || $state == C1E ]]; then
    policy=${LKVS_SHALLOW_TURBO_POLICY:-highest}
  fi
  [[ $policy == highest || $policy == lowest ]] || block_test "Unknown Turbo policy: $policy"
  read -r turbo_on < "$cpu_no_turbo_mode" || block_test "Cannot read $cpu_no_turbo_mode"
  [[ $turbo_on == 0 || $turbo_on == 1 ]] || block_test "Invalid no_turbo value"
  cpu_stat_debug=$(LC_ALL=C turbostat --debug sleep 1 2>&1) ||
    block_test "Cannot read frequency limits: $cpu_stat_debug"
  if [[ $turbo_on == 0 ]]; then
    max_freq=$(turbo_reference_mhz "$policy" <<< "$cpu_stat_debug") ||
      block_test "Cannot determine $policy Turbo bin: $cpu_stat_debug"
  else
    policy=base
    max_freq=$(awk '/MHz base frequency/ {print $5; exit}' <<< "$cpu_stat_debug")
  fi
  [[ $max_freq =~ ^[0-9]+([.][0-9]+)?$ ]] || block_test "Invalid frequency reference"
  test_print_trc "Idle state=$state policy=$policy reference=$max_freq MHz"

  taskset -c 0 stress -c 1 -t 90 &
  stress_pid=$!
  sleep 1
  if ! cpu_stat=$(LC_ALL=C turbostat --quiet --show CPU,Busy%,Bzy_MHz sleep 1 2>&1); then
    do_cmd "do_kill_pid $stress_pid"
    block_test "Cannot measure CPU0: $cpu_stat"
  fi
  kill -0 "$stress_pid" 2>/dev/null || block_test "CPU0 workload exited early"
  do_cmd "do_kill_pid $stress_pid"
  test_print_trc "Turbostat output: $cpu_stat"
  current_freq=$(LC_ALL=C awk '
    $1 == "CPU" && $2 == "Busy%" && $3 == "Bzy_MHz" { header = 1 }
    $1 == "0" {
      if (!header || $2 !~ /^[0-9]+([.][0-9]+)?$/ || $2 < 95 ||
          $3 !~ /^[0-9]+([.][0-9]+)?$/ || $3 <= 0) exit 1
      print $3
      n++
    }
    END { if (n != 1) exit 1 }
  ' <<< "$cpu_stat") || block_test "Missing, invalid or insufficiently busy CPU0 sample"
  test_print_trc "current freq: $current_freq"

  delta=$(LC_ALL=C awk -v x="$max_freq" -v y="$current_freq" \
    'BEGIN{printf "%.1f\n", x-y}')
  test_print_trc "Delta freq between max_freq and current_freq is:$delta MHz"

  if LC_ALL=C awk -v delta="$delta" 'BEGIN {exit !(delta > 100)}'; then
    if power_limit_check; then
      test_print_trc "The package and core power limitation is asserted."
      test_print_trc "$current_freq is lower than $max_freq with power limitation assert"
    else
      test_print_trc "The package and core power limitation is NOT assert."
      check_tuned_service
      die "$current_freq is lower than $max_freq without power limitation assert"
    fi
  else
    test_print_trc "checking single cpu freq when other CPUs are in idle: PASS"
  fi
}

# Function to verify the turbo frequency of a single CPU
# when all CPUs are in P0, L1, C1, or C1E states
turbo_freq_when_idle() (
  local idle_state=$1
  local cpu state path name value target index
  local cpu_count=0 missing_count=0
  local -A saved=() disable_paths=()
  local -a states=()

  # Validate every CPU before changing any idle state. Do not enable a state
  # that was disabled by the platform or OS policy.
  for cpu in "$CPU_SYSFS_PATH"/cpu[0-9]*/cpuidle; do
    [[ -d "$cpu" ]] || continue
    cpu_count=$((cpu_count + 1))
    states=("$cpu"/state[0-9]*)
    [[ -d ${states[0]} ]] || block_test "No CPUIdle states found on $cpu"
    target=""
    for state in "${states[@]}"; do
      [[ -d "$state" ]] || continue
      name=$(cat "$state/name") || die "Cannot read $state/name"
      path="$state/disable"
      value=$(cat "$path") || die "Cannot read $path"
      [[ "$value" == 0 || "$value" == 1 ]] || die "Invalid value for $path"
      saved["$path"]=$value
      # ACPI LPI may expose C1e instead of C1E. Match the full name.
      if [[ "${name,,}" == "${idle_state,,}" ]]; then
        [[ -z "$target" ]] || block_test "Duplicate $idle_state state on $cpu"
        target=${state##*state}
        [[ "$value" == 0 ]] || block_test "$idle_state is disabled on $cpu"
      fi
    done
    if [[ -z "$target" ]]; then
      missing_count=$((missing_count + 1))
      continue
    fi
    [[ "$target" =~ ^[0-9]+$ ]] || die "Invalid idle state index: $target"
    for state in "${states[@]}"; do
      [[ -d "$state" ]] || continue
      index=${state##*state}
      [[ "$index" =~ ^[0-9]+$ ]] || die "Invalid idle state index: $state"
      if (( 10#$index > 10#$target )); then
        path="$state/disable"
        disable_paths["$path"]=1
      fi
    done
  done
  [[ ${#saved[@]} -gt 0 ]] || block_test "No CPUIdle states found"
  if [[ $missing_count -eq $cpu_count ]]; then
    skip_test "The $idle_state state is not present on any CPU"
  elif [[ $missing_count -ne 0 ]]; then
    block_test "The $idle_state state is not present on all CPUs"
  fi

  # Invoked indirectly by the EXIT trap.
  # shellcheck disable=SC2317
  restore_idle_states() {
    local status=$? file current failed=0
    trap - EXIT INT TERM
    for file in "${!saved[@]}"; do
      if ! current=$(cat "$file"); then
        failed=1
        continue
      fi
      if [[ "$current" != "${saved[$file]}" ]]; then
        printf '%s\n' "${saved[$file]}" > "$file" || failed=1
      fi
      [[ $(cat "$file") == "${saved[$file]}" ]] || failed=1
    done
    if [[ $failed -ne 0 ]]; then
      test_print_err "Failed to restore original CPUIdle configuration"
      exit 1
    fi
    test_print_trc "Original CPUIdle configuration restored"
    exit "$status"
  }
  trap restore_idle_states EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  for path in "${!disable_paths[@]}"; do
    if [[ ${saved[$path]} != 1 ]]; then
      printf '1\n' > "$path" || die "Cannot disable $path"
    fi
    [[ $(cat "$path") == 1 ]] || die "Disable readback mismatch: $path"
  done
  test_print_trc "Verified deeper idle states disabled for $idle_state"

  verify_single_cpu_freq "$idle_state"
)

while getopts :t:H arg; do
  case $arg in
  t)
    TEST_SCENARIO=$OPTARG
    ;;
  H)
    usage && exit 0
    ;;
  \?)
    usage
    die "Invalid Option -$OPTARG"
    ;;
  :)
    usage
    die "Option -$OPTARG requires an argument."
    ;;
  esac
done

core_cstate_test() {
  case $TEST_SCENARIO in
  verify_cstate_name)
    test_cstate_table_name
    ;;
  verify_cstate_switch)
    test_cstate_switch_intel_idle
    ;;
  verify_client_core_c7_residency_during_runtime)
    test_cpu_core_c7_residency_intel_idle
    ;;
  verify_client_core_c7_residency_during_s2idle)
    test_cpu_core_c7_residency_intel_s2idle
    ;;
  verify_client_pkg6_by_disabling_cc8)
    disable_cc_check_pc C8 Pkg%pc6 Pkg%pc8
    ;;
  verify_client_pkg8_by_disabling_cc10)
    disable_cc_check_pc C10 Pkg%pc8 Pk%pc10
    ;;
  verify_cstate_list_by_perf)
    perf_client_cstate_list
    ;;
  verify_residency_latency_override)
    override_residency_latency
    ;;
  verify_server_core_cstate6_residency)
    test_cpu_core_c6_residency_intel_idle
    ;;
  verify_server_all_cores_cstate6)
    test_server_all_cpus_deepest_cstate
    ;;
  verify_server_all_cpus_mc6)
    test_server_all_cpus_mc6
    ;;
  verify_server_cstate_list)
    perf_server_cstate_list
    ;;
  verify_server_perf_core_cstat_update)
    perf_server_cstat_update cstate_core
    ;;
  verify_server_perf_pkg_cstat_update)
    # Keep the legacy combined test, but do not require a prohibited PC6.
    # Use the independent cases for partial package-state validation.
    require_package_state 6
    perf_server_cstat_update cstate_pkg
    ;;
  verify_server_perf_pkg_pc2_update)
    perf_package_state_update 2
    ;;
  verify_server_perf_pkg_pc6_update)
    perf_package_state_update 6
    ;;
  verify_server_perf_module_cstat_update)
    perf_server_cstat_update cstate_module
    ;;
  verify_server_pc2_entry)
    runtime_pc2_entry
    ;;
  verify_server_pc6_entry)
    runtime_pc6_entry
    ;;
  verify_server_pc6_residency)
    runtime_pc6_residency
    ;;
  verify_offline_cpu_deepest_pc)
    require_package_state 6
    offline_cpu_pc 0x3f9
    ;;
  verify_ccstate_res_offline_online)
    ccstate_res_offline_online 0x10 0x660 0x3fd
    ;;
  verify_turbo_freq_in_default)
    verify_single_cpu_freq
    ;;
  verify_turbo_freq_in_poll)
    turbo_freq_when_idle POLL
    ;;
  verify_turbo_freq_in_c1)
    turbo_freq_when_idle C1
    ;;
  verify_turbo_freq_in_c1e)
    turbo_freq_when_idle C1E
    ;;
  *)
    block_test "Wrong Case Id is assigned: $CASE_ID"
    ;;
  esac
}

core_cstate_test
