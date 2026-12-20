extension LinuxHostDetails {
    static let remoteProbe = #"""
    PATH=$PATH:/usr/sbin:/sbin
    export PATH

    read_value() {
        [ -r "$1" ] && head -n 1 "$1" 2>/dev/null
    }

    can_list() {
        [ -d "$1" ] && [ -r "$1" ] && [ -x "$1" ]
    }

    # A missing directory counts as checked only when its ancestor is visible.
    can_check_directory() (
        case "$1" in
            /*) directory=$1 ;;
            *) directory=$PWD/${1:-.} ;;
        esac
        while [ ! -e "$directory" ] && [ ! -L "$directory" ]; do
            [ "$directory" != / ] || return 1
            directory=${directory%/*}
            directory=${directory:-/}
        done
        can_list "$directory"
    )

    (
        \#(LinuxGraphicsAPIs.remoteProbe)
    ) &
    graphics_inventory=$!
    (
        \#(LinuxHostResources.remoteProbe)
    ) &
    resources_inventory=$!

    printf 'linuxRelease=%s\n' "$release_version"

    # The kernel state is available on some hosts without SELinux userspace tools.
    case "$(read_value /sys/fs/selinux/enforce)" in
        1) selinux_mode=Enforcing ;;
        0) selinux_mode=Permissive ;;
        *)
            selinux_mode=$(getenforce 2>/dev/null) || selinux_mode=
            case "$selinux_mode" in
                Enforcing|Permissive|Disabled) ;;
                *)
                    active_lsms=$(read_value /sys/kernel/security/lsm)
                    case ",$active_lsms," in
                        ,,|*,selinux,*) selinux_mode= ;;
                        *) selinux_mode=Disabled ;;
                    esac
                    ;;
            esac
            ;;
    esac
    if [ -n "$selinux_mode" ]; then
        printf 'selinuxMode=%s\n' "$selinux_mode"
    fi

    awk '
        /^MemTotal:/  && $2 ~ /^[0-9]+$/ { printf "memory=%.0f\n", $2 * 1024 }
        /^SwapTotal:/ && $2 ~ /^[0-9]+$/ { total = $2; have_total = 1 }
        /^SwapFree:/  && $2 ~ /^[0-9]+$/ { free = $2; have_free = 1 }
        END {
            if (have_total) printf "swapTotal=%.0f\n", total * 1024
            if (have_total && have_free && free <= total) printf "swapUsed=%.0f\n", (total - free) * 1024
        }
    ' /proc/meminfo 2>/dev/null

    printf 'desktopScan=1\n'
    if command -v loginctl >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
        (
            session_list=$(timeout -k 1 2 loginctl list-sessions --no-legend --no-pager 2>/dev/null) || exit 0
            sessions=$(printf '%s\n' "$session_list" | awk '
                NF {
                    if ($1 !~ /^[[:alnum:]][[:alnum:]_-]*$/) exit 1
                    print $1
                }
            ') || exit 0
            set -- $sessions
            if [ "$#" -eq 0 ]; then
                printf 'desktopSessionScan=complete\n'
            elif session_details=$(timeout -k 1 2 loginctl show-session --all -p Type -p Class -p Desktop -- "$@" 2>/dev/null); then
                printf '%s\n' "$session_details" | awk -v expected="$#" '
                    BEGIN { RS = ""; FS = "\n" }
                    {
                        desktop = kind = class = ""
                        for (i = 1; i <= NF; i++) {
                            if ($i ~ /^Desktop=/) desktop = substr($i, 9)
                            if ($i ~ /^Type=/) kind = substr($i, 6)
                            if ($i ~ /^Class=/) class = substr($i, 7)
                        }
                        if (kind != "") checked++
                        if (kind ~ /^(wayland|x11|mir)$/ && (class == "" || class ~ /^user($|-)/)) {
                            print "graphicalSession=1"
                            if (desktop != "") print "activeDesktop=" desktop
                        }
                    }
                    END { if (checked == expected) print "desktopSessionScan=complete" }
                '
            fi
        )
    fi
    desktop_entries_complete=1
    for directory in /usr/share/xsessions /usr/share/wayland-sessions \
                     /usr/local/share/xsessions /usr/local/share/wayland-sessions; do
        if ! can_check_directory "$directory"; then
            desktop_entries_complete=0
            continue
        fi
        for session in "$directory"/*.desktop; do
            [ -e "$session" ] || [ -L "$session" ] || continue
            session_id=${session##*/}
            awk -v id="${session_id%.desktop}" '
                { sub(/\r$/, "") }
                /^\[/ {
                    entry = ($0 == "[Desktop Entry]")
                    if (entry) seen = 1
                }
                entry && /^Name=/ { name = substr($0, 6) }
                entry && /^DesktopNames=/ { names = substr($0, 14) }
                entry && /^Hidden=true$/ { hidden = 1 }
                END {
                    if (seen && !hidden) printf "desktopEntry=%s\t%s\t%s\n", id, names, name
                }
            ' "$session" 2>/dev/null || desktop_entries_complete=0
        done
    done
    if [ "$desktop_entries_complete" -eq 1 ]; then printf 'desktopEntryScan=complete\n'; fi

    \#(LinuxContainerPlatform.remoteProbe)

    dmi=/sys/class/dmi/id
    for field in board_vendor board_name board_version bios_vendor bios_version bios_date; do
        printf '%s=%s\n' "$field" "$(read_value "$dmi/$field")"
    done

    virt_kind=
    virt_name=
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        virt_name=$(systemd-detect-virt 2>/dev/null)
        virt_status=$?
        if [ "$virt_status" -eq 0 ] && [ -n "$virt_name" ] && [ "$virt_name" != none ]; then
            if [ "$virt_name" = wsl ]; then
                virt_kind=wsl
            elif systemd-detect-virt --container --quiet 2>/dev/null; then
                virt_kind=container
            else
                virt_kind=vm
            fi
        elif [ "$virt_status" -eq 1 ] && [ "$virt_name" = none ]; then
            virt_kind=physical
        fi
    fi
    if [ -z "$virt_kind" ]; then
        if [ -r /run/systemd/container ]; then
            virt_kind=container
            virt_name=$(read_value /run/systemd/container)
        elif [ -f /.dockerenv ]; then
            virt_kind=container
            virt_name=docker
        elif [ -f /run/.containerenv ]; then
            virt_kind=container
            virt_name=podman
        else
            virt_name=
            dmi_product=$(read_value "$dmi/product_name")
            dmi_vendor=$(read_value "$dmi/sys_vendor")
            case "$release_version" in *[Mm]icrosoft*) virt_kind=wsl ;; esac
            case "$dmi_vendor|$dmi_product" in
                *'Microsoft Corporation|Virtual Machine'*) virt_name=microsoft ;;
                *VMware*) virt_name=vmware ;;
                *VirtualBox*) virt_name=oracle ;;
                *Parallels*) virt_name=parallels ;;
                *'Apple Virtual Machine'*|*VirtualMac*) virt_name=apple ;;
                *KVM*|*KubeVirt*|*OpenStack*) virt_name=kvm ;;
                *QEMU*) virt_name=qemu ;;
                *bhyve*) virt_name=bhyve ;;
            esac
            if [ -z "$virt_kind" ] && [ -z "$virt_name" ] && [ -r /sys/hypervisor/type ]; then
                virt_name=$(read_value /sys/hypervisor/type)
                if [ "$virt_name" = xen ] && [ "$(read_value /proc/xen/capabilities)" = control_d ]; then
                    virt_name=
                fi
            fi
            if [ -z "$virt_kind" ]; then
                if [ -n "$virt_name" ] || grep -Eq '^flags[[:space:]]*:.*[[:space:]]hypervisor([[:space:]]|$)' /proc/cpuinfo 2>/dev/null; then
                    virt_kind=vm
                fi
            fi
        fi
    fi
    printf 'virtKind=%s\nvirtName=%s\n' "$virt_kind" "$virt_name"

    \#(LinuxVirtualizationDetails.remoteProbe)

    if [ -d /sys/firmware/efi ]; then
        printf 'efi=uefi\nefiBits=%s\n' "$(read_value /sys/firmware/efi/fw_platform_size)"
        sb=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
        sb_byte=
        if [ -r "$sb" ]; then
            # efivarfs stores four attribute bytes before the UEFI variable value.
            sb_byte=$(od -An -tu1 -j4 -N1 "$sb" 2>/dev/null | tr -d '[:space:]')
        fi
        case "$sb_byte" in
            1) printf 'secureBoot=enabled\n' ;;
            0) printf 'secureBoot=disabled\n' ;;
            *)
                if command -v mokutil >/dev/null 2>&1; then
                    mokutil --sb-state 2>/dev/null | awk '
                        /^SecureBoot enabled$/ { print "secureBoot=enabled" }
                        /^SecureBoot disabled$/ { print "secureBoot=disabled" }
                    '
                fi
                ;;
        esac
    elif [ "$virt_kind" != container ] && [ "$virt_kind" != wsl ] && can_list /sys/firmware &&
         [ ! -e /sys/firmware/efi ] && [ ! -L /sys/firmware/efi ]; then
        printf 'efi=absent\n'
    fi

    tpm_status=
    for tpm in /sys/class/tpm/tpm[0-9]*; do
        [ -d "$tpm" ] || continue
        tpm_status=present
        case "$(read_value "$tpm/tpm_version_major")" in
            1) printf 'tpmVersion=1\n' ;;
            2) printf 'tpmVersion=2\n' ;;
        esac
    done
    if [ -z "$tpm_status" ]; then
        for tpm in /dev/tpm[0-9]* /dev/tpmrm[0-9]*; do
            if [ -c "$tpm" ]; then tpm_status=present; break; fi
        done
    fi
    if [ -z "$tpm_status" ] && [ "$virt_kind" != container ] && [ "$virt_kind" != wsl ] &&
       can_check_directory /sys/class/tpm && can_check_directory /sys/bus/acpi/devices && can_list /dev &&
       can_check_directory /sys/firmware/acpi/tables &&
       { can_list /sys/class/tpm || can_list /sys/bus/acpi/devices; }; then
        tpm_status=absent
        for tpm in /sys/bus/acpi/devices/MSFT0101:* /sys/bus/acpi/devices/PNP0C31:*; do
            [ -e "$tpm" ] || [ -L "$tpm" ] || continue
            # Firmware may keep the ACPI entry while reporting the device as absent.
            if ! acpi_status=$(read_value "$tpm/status") || [ "$acpi_status" != 0 ]; then
                tpm_status=
                break
            fi
        done
        for table in /sys/firmware/acpi/tables/TPM2 /sys/firmware/acpi/tables/TCPA; do
            if [ -e "$table" ] || [ -L "$table" ]; then
                tpm_status=
                break
            fi
        done
    fi
    printf 'tpmStatus=%s\n' "$tpm_status"

    if command -v dmidecode >/dev/null 2>&1 && [ "$virt_kind" != container ] && [ "$virt_kind" != wsl ]; then
        dmidecode --type 17 2>/dev/null | awk '
            function emit(  unit) {
                if (!device || !size || size == "No Module Installed") return
                split(size, part, " ")
                unit = part[2]
                if (part[1] ~ /^[0-9]+$/ && unit ~ /^(kB|KB|MB|GB|TB)$/) {
                    printf "memoryModule=%.0f\t%s\t%s\n", part[1] * scale[unit], kind, rate
                } else {
                    printf "memoryModule=\t%s\t%s\n", kind, rate
                }
            }
            BEGIN {
                scale["kB"] = scale["KB"] = 1024
                scale["MB"] = 1024^2; scale["GB"] = 1024^3; scale["TB"] = 1024^4
            }
            /^Handle / { emit(); device = 0; size = kind = rate = "" }
            /^Memory Device$/ { device = 1 }
            device && /^[[:space:]]+Size:/ { sub(/^[^:]*:[[:space:]]*/, ""); size = $0 }
            device && /^[[:space:]]+Type:/ { sub(/^[^:]*:[[:space:]]*/, ""); kind = $0 }
            device && /^[[:space:]]+Configured (Memory|Clock) Speed:/ {
                sub(/^[^:]*:[[:space:]]*/, "")
                if ($0 ~ /^[1-9][0-9]* (MT\/s|MHz)$/) rate = $0
            }
            END { emit() }
        '
    fi
    report_gpu_driver() {
        case "$1" in
            ''|vfio-pci|pci-stub|uio_pci_generic|virtio-pci|simpledrm|simple-framebuffer|efi-framebuffer|vesa-framebuffer)
                return 0
                ;;
        esac
        gpu_module=$(readlink "$2/driver/module" 2>/dev/null)
        gpu_module=${gpu_module##*/}
        printf 'gpuDriver=%s\t%s\n' "$1" "$(read_value "/sys/module/${gpu_module:-$1}/version")"
    }

    gpu_pci_complete=0
    gpu_candidate=0
    gpu_driver_possible=0
    if can_list /sys/bus/pci/devices; then
        gpu_pci_complete=1
        printf 'gpuScan=1\ngpuDriverScan=1\n'
        for pci in /sys/bus/pci/devices/*; do
            [ -e "$pci" ] || [ -L "$pci" ] || continue
            case "$(read_value "$pci/class")" in
                0x03*)
                    gpu_candidate=1
                    if [ -L "$pci/driver" ] || [ ! -x "$pci" ]; then gpu_driver_possible=1; fi
                    vendor=$(read_value "$pci/vendor")
                    device=$(read_value "$pci/device")
                    printf 'gpuID=%s\t%s\t%s\n' "${pci##*/}" "${vendor#0x}" "${device#0x}"
                    vram=$(read_value "$pci/mem_info_vram_total")
                    if [ -n "$vram" ]; then printf 'gpuMemory=%s\t%s\n' "${pci##*/}" "$vram"; fi
                    driver=$(readlink "$pci/driver" 2>/dev/null)
                    report_gpu_driver "${driver##*/}" "$pci"
                    ;;
                0x12*)
                    gpu_candidate=1
                    if [ -L "$pci/driver" ] || [ ! -x "$pci" ]; then gpu_driver_possible=1; fi
                    driver=$(readlink "$pci/driver" 2>/dev/null)
                    case "${driver##*/}" in
                        nvidia|nouveau|amdgpu|radeon|i915|xe) report_gpu_driver "${driver##*/}" "$pci" ;;
                    esac
                    ;;
                0x[0-9a-fA-F]*) ;;
                *) gpu_pci_complete=0 ;;
            esac
        done
    fi
    if command -v lspci >/dev/null 2>&1; then
        lspci -D -nn -vmm 2>/dev/null | awk '
            function emit() {
                if (slot && class ~ /\[03[0-9a-fA-F][0-9a-fA-F]\]$/) {
                    printf "gpuPCI=%s\t%s\t%s\n", slot, vendor, device
                }
                slot = class = vendor = device = ""
            }
            /^$/ { emit() }
            /^Slot:/   { sub(/^[^:]*:[[:space:]]*/, ""); slot = $0 }
            /^Class:/  { sub(/^[^:]*:[[:space:]]*/, ""); class = $0 }
            /^Vendor:/ { sub(/^[^:]*:[[:space:]]*/, ""); vendor = $0 }
            /^Device:/ { sub(/^[^:]*:[[:space:]]*/, ""); device = $0 }
            END { emit() }
        '
    fi
    # NVML supplies GPU names and the CUDA version supported by the loaded driver.
    if command -v nvidia-smi >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
        (
            includes_vram=1
            if ! nvidia_devices=$(timeout -k 1 3 nvidia-smi --query-gpu=pci.bus_id,name,memory.total --format=csv,noheader,nounits 2>/dev/null); then
                includes_vram=0
                nvidia_devices=$(timeout -k 1 3 nvidia-smi --query-gpu=pci.bus_id,name --format=csv,noheader 2>/dev/null)
            fi
            printf '%s\n' "$nvidia_devices" | awk -F, -v includes_vram="$includes_vram" '
                NF >= (includes_vram ? 3 : 2) {
                    slot = $1
                    memory = $NF
                    sub(/^[^,]*,[[:space:]]*/, "")
                    if (includes_vram) sub(/,[^,]*$/, "")
                    printf "gpuNVIDIA=%s\t%s\n", slot, $0
                    gsub(/[[:space:]]/, "", memory)
                    if (includes_vram && memory ~ /^[0-9]+$/ && memory > 0) {
                        printf "gpuMemory=%s\t%.0f\n", slot, memory * 1048576
                    }
                }
            '
        ) &
        nvidia_inventory=$!
        timeout -k 1 3 nvidia-smi -q 2>/dev/null | awk -F: '
            $1 ~ /^[[:space:]]*(Driver Version|KMD Version|CUDA Version|CUDA UMD Version)[[:space:]]*$/ {
                label = $1
                value = $2
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
                if (value !~ /^[0-9]+\.[0-9]+(\.[0-9]+)*$/) next
                if (label ~ /KMD Version/) kmd = value
                else if (label ~ /Driver Version/) driver = value
                else if (label ~ /CUDA UMD Version/) umd = value
                else cuda = value
            }
            END {
                if (kmd || driver) printf "nvidiaDriverVersion=%s\n", (kmd ? kmd : driver)
                if (umd || cuda) printf "nvidiaCUDAVersion=%s\n", (umd ? umd : cuda)
            }
        '
        wait "$nvidia_inventory"
    fi
    # Platform GPUs on ARM systems can expose DRM devices without a PCI address.
    if can_list /sys/class/drm; then
        printf 'gpuDriverScan=1\n'
    fi
    for card in /sys/class/drm/card[0-9]*; do
        case "${card##*/}" in *-*) continue ;; esac
        [ -e "$card" ] || [ -L "$card" ] || continue
        gpu_candidate=1
        gpu_driver_possible=1
        dev=$(readlink "$card/device" 2>/dev/null) || continue
        [ -r "$card/device/class" ] && continue
        driver=$(readlink "$card/device/driver" 2>/dev/null)
        case "${driver##*/}" in ''|simple-framebuffer|efi-framebuffer|vesa-framebuffer) continue ;; esac
        model=$(read_value "$card/device/of_node/compatible" | tr '\000' '\n' | head -n 1)
        printf 'gpuPlatform=%s\t%s\n' "$dev" "${model:-${driver##*/}}"
        report_gpu_driver "${driver##*/}" "$card/device"
    done
    if [ "$gpu_pci_complete" -eq 1 ] && can_list /sys/class/drm &&
       [ "$virt_kind" != container ] && [ "$virt_kind" != wsl ]; then
        if [ "$gpu_candidate" -eq 0 ]; then printf 'overviewAbsent=gpu\n'; fi
        if [ "$gpu_driver_possible" -eq 0 ]; then printf 'overviewAbsent=gpuDrivers\n'; fi
    fi

    if can_list /sys/block; then
        printf 'diskScan=1\n'
        disks_absent=1
        for disk in /sys/block/*; do
            [ -e "$disk" ] || [ -L "$disk" ] || continue
            name=${disk##*/}
            case "$name" in loop*|ram*|zram*|dm-*|md[0-9]*|sr[0-9]*|fd[0-9]*|mmcblk*boot*|mmcblk*rpmb*) continue ;; esac
            sectors=$(read_value "$disk/size")
            # An unreadable disk must not turn an empty result into confirmed absence.
            if [ "$sectors" != 0 ]; then disks_absent=0; fi
            case "$sectors" in ''|0|*[!0-9]*) continue ;; esac
            path=$(readlink "$disk" 2>/dev/null)
            virtual=
            case "$name:$path" in vd[[:alpha:]]*:*|xvd*:*|nbd*:*|rbd*:*|*:*/virtio[0-9]*/*|*:*/devices/vbd-*) virtual=1 ;; esac
            model=$(read_value "$disk/device/model")
            if [ -z "$model" ]; then model=$(read_value "$disk/device/name"); fi
            printf 'disk=%s\t%s\t%s\t%s\t%s\n' "$name" "$model" "$sectors" "$(read_value "$disk/queue/rotational")" "$virtual"
        done
        if [ "$disks_absent" -eq 1 ] && [ "$virt_kind" != container ] && [ "$virt_kind" != wsl ]; then
            printf 'overviewAbsent=disks\n'
        fi
    fi
    wait "$graphics_inventory"
    wait "$resources_inventory"
    """#
}
