import Foundation

enum LinuxGPUProbe {
    static let script = #"""
    if command -v nvidia-smi >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
        fields=uuid,index,utilization.gpu,memory.used,memory.total
        if readings=$(timeout -k 1 2 nvidia-smi --query-gpu="$fields,temperature.gpu,power.draw,power.limit,name" \
                          --format=csv,noheader,nounits 2>/dev/null); then
            printf '%s\n' "$readings" | awk 'NF {print "nvidia " $0}'
        else
            timeout -k 1 2 nvidia-smi --query-gpu="$fields,name" --format=csv,noheader,nounits 2>/dev/null |
                awk 'NF {print "gpu " $0}'
        fi
    fi

    read_gpu_value() {
        gpu_value=
        [ ! -r "$1" ] || IFS= read -r gpu_value 2>/dev/null < "$1" || gpu_value=
    }

    i915_load() {
        command -v perf >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 || return 0
        bus=$(printf '%s' "$1" | tr : _)
        pmu=i915_$bus
        if [ ! -d "/sys/bus/event_source/devices/$pmu/events" ]; then
            [ "$1" = "0000:00:02.0" ] || return 0
            pmu=i915
        fi
        events=
        for counter in "/sys/bus/event_source/devices/$pmu/events/"*-busy; do
            [ -r "$counter" ] || continue
            events=${events:+$events,}$pmu/${counter##*/}/
        done
        [ -n "$events" ] || return 0

        # i915 busy counters are in ns. With scaling off, compare each with its measured runtime.
        timeout -k 1 1 perf stat -a --no-scale -x ';' -e "$events" -- sleep 0.2 2>&1 |
            awk -F ';' '
                $1 ~ /^[[:space:]]*[0-9]+([.][0-9]+)?[[:space:]]*$/ && $2 == "ns" &&
                $3 ~ /-busy(\/|$)/ && $4 > 0 && $5 + 0 > 0 {
                    busy = 100 * $1 / $4
                    if (!found || busy > highest) highest = busy
                    found = 1
                }
                END { if (found) printf "%.2f", (highest > 100 ? 100 : highest) }
            '
    }

    gpu_seen='|'
    emit_linux_gpu() {
        node_device=$1
        node_index=$2
        node_vendor=$3
        node_driver=$4
        load_path=$5
        physical_path=$(readlink -f "$node_device" 2>/dev/null) || return
        [ -d "$physical_path" ] || return
        case "$gpu_seen" in *"|$physical_path|"*) return ;; esac
        gpu_seen=$gpu_seen$physical_path'|'

        slot=${physical_path##*/}
        read_gpu_value "$node_device/gpu_busy_percent"
        busy=$gpu_value
        case "$node_vendor" in
            amd) name="AMD GPU" ;;
            intel)
                name="Intel GPU (${node_driver:-DRM})"
                if [ -z "$busy" ] && [ "$node_driver" = i915 ]; then
                    busy=$(i915_load "$slot")
                fi
                ;;
            mali)
                name="ARM Mali (${node_driver:-Mali})"
                if [ -z "$busy" ]; then
                    # Rockchip devfreq reports percent as <busy>@<frequency>Hz.
                    for load in "$load_path" "$node_device"/devfreq/*/load; do
                        read_gpu_value "$load"
                        case "$gpu_value" in
                            *@*) busy=${gpu_value%%@*}; break ;;
                        esac
                    done
                fi
                ;;
        esac

        read_gpu_value "$node_device/product_name"; model=$gpu_value
        read_gpu_value "$node_device/mem_info_vram_used"; used=$gpu_value
        read_gpu_value "$node_device/mem_info_vram_total"; total=$gpu_value
        temp= power= cap=
        for sensor in "$node_device"/hwmon/hwmon*; do
            [ -d "$sensor" ] || continue
            if [ -z "$temp" ]; then read_gpu_value "$sensor/temp1_input"; temp=$gpu_value; fi
            if [ -z "$power" ]; then read_gpu_value "$sensor/power1_average"; power=$gpu_value; fi
            if [ -z "$power" ]; then read_gpu_value "$sensor/power1_input"; power=$gpu_value; fi
            if [ -z "$cap" ]; then read_gpu_value "$sensor/power1_cap"; cap=$gpu_value; fi
        done
        printf '%s %s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$node_vendor" "$slot" "$node_index" "$busy" \
            "$used" "$total" "$temp" "$power" "$cap" "${model:-$name}"
    }

    for node in /sys/class/drm/card[0-9]* /sys/class/drm/renderD[0-9]*; do
        [ -d "$node/device" ] || continue
        index=${node##*/}
        index=${index#card}
        index=${index#renderD}
        case "$index" in ''|*[!0-9]*) continue ;; esac

        driver=$(readlink "$node/device/driver" 2>/dev/null)
        driver=${driver##*/}
        case "$driver" in
            amdgpu|radeon) vendor=amd ;;
            i915|xe) vendor=intel ;;
            panfrost|panthor|lima|mali|mali_kbase) vendor=mali ;;
            *)
                read_gpu_value "$node/device/vendor"
                case "$gpu_value" in
                    0x1002) vendor=amd ;;
                    0x8086) vendor=intel ;;
                    *) continue ;;
                esac
                ;;
        esac
        emit_linux_gpu "$node/device" "$index" "$vendor" "$driver" ""
    done

    for node in /sys/class/misc/mali[0-9]*; do
        [ -d "$node/device" ] || continue
        index=${node##*mali}
        case "$index" in ''|*[!0-9]*) continue ;; esac
        driver=$(readlink "$node/device/driver" 2>/dev/null)
        emit_linux_gpu "$node/device" "$index" mali "${driver##*/}" ""
    done

    index=0
    for node in /sys/class/devfreq/*; do
        [ -d "$node/device" ] || continue
        driver=$(readlink "$node/device/driver" 2>/dev/null)
        driver=${driver##*/}
        case "$driver" in
            panfrost|panthor|lima|mali|mali_kbase) ;;
            *)
                case "${node##*/}" in *.gpu-mali|*.gpu-panthor|*.gpu-panfrost) ;; *) continue ;; esac
                ;;
        esac
        emit_linux_gpu "$node/device" "$index" mali "$driver" "$node/load"
        index=$((index + 1))
    done
    """#
}
