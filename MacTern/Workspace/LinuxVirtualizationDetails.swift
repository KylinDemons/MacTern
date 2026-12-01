import Foundation

struct LinuxVirtualizationDetails: Codable {
    private enum CPU: String, Codable {
        case vmx, svm, armEL2, notDetected, unknown
    }

    private enum KVMDevice: String, Codable {
        case accessible, inaccessible, present, notExposed, notDetected, unknown
    }

    private enum Nested: String, Codable {
        case enabled, disabled, guestExposed, guestNotExposed, cpuExtensionsUnavailable, configurationUnknown, unknown
    }

    private enum IOMMU: String, Codable {
        case active, registered, disabledAtBoot, notDetected, unknown
    }

    private let cpu: CPU
    private let cpuTranslation: String?
    private let kvmDevice: KVMDevice
    private let nested: Nested
    private let iommu: IOMMU
    private let iommuDrivers: [String]
    private let iommuGroups: Int?
    private let iommuDomain: String?

    init?(fields: [String: String], records: [String: [String]]) {
        guard fields["virtualizationScan"] == "1" else { return nil }
        cpu = fields["cpuVirtualization"].flatMap(CPU.init(rawValue:)) ?? .unknown
        cpuTranslation = fields["cpuTranslation"]
        kvmDevice = fields["kvmDevice"].flatMap(KVMDevice.init(rawValue:)) ?? .unknown
        iommu = fields["iommu"].flatMap(IOMMU.init(rawValue:)) ?? .unknown
        iommuDrivers = Set(records["iommuDriver"] ?? []).sorted()
        iommuGroups = fields["iommuGroups"].flatMap(Int.init)
        iommuDomain = fields["iommuDomain"]

        switch fields["virtKind"] {
        case "vm", "wsl":
            // In a guest, the local nested setting controls its own guests, not the outer hypervisor.
            switch cpu {
            case .vmx, .svm, .armEL2: nested = .guestExposed
            case .notDetected: nested = .guestNotExposed
            case .unknown: nested = .unknown
            }
        case "container":
            nested = .unknown
        default:
            switch fields["kvmNested"] {
            case "enabled": nested = .enabled
            case "disabled": nested = .disabled
            default:
                switch cpu {
                case .vmx, .svm, .armEL2: nested = .configurationUnknown
                case .notDetected: nested = .cpuExtensionsUnavailable
                case .unknown: nested = .unknown
                }
            }
        }
    }

    var cpuDescription: String {
        switch cpu {
        case .vmx: cpuTranslation == "ept" ? "Intel VT-x · EPT" : "Intel VT-x"
        case .svm: cpuTranslation == "npt" ? "AMD-V · NPT" : "AMD-V"
        case .armEL2: "Arm EL2"
        case .notDetected: String(localized: "No CPU Virtualization Extensions Detected")
        case .unknown: String(localized: "Unknown")
        }
    }

    var nestedDescription: String {
        switch nested {
        case .enabled: String(localized: "Enabled in KVM")
        case .disabled: String(localized: "Disabled in KVM")
        case .guestExposed: String(localized: "Virtualization Extensions Exposed by the Hypervisor")
        case .guestNotExposed: String(localized: "Virtualization Extensions Not Exposed by the Hypervisor")
        case .cpuExtensionsUnavailable: String(localized: "Unavailable with Current CPU Configuration")
        case .configurationUnknown: String(localized: "KVM Nesting Setting Unknown")
        case .unknown: String(localized: "Unknown")
        }
    }

    var kvmDescription: String? {
        switch kvmDevice {
        case .accessible, .present: String(localized: "Supported")
        case .inaccessible, .notExposed, .notDetected: String(localized: "Not Supported")
        case .unknown: nil
        }
    }

    var iommuDescription: String {
        let status: String
        switch iommu {
        case .active: status = String(localized: "Enabled")
        case .registered: status = String(localized: "Registered Without Device Groups")
        case .disabledAtBoot: return String(localized: "Kernel Boot Option Requests IOMMU Off")
        case .notDetected: return String(localized: "Not Detected")
        case .unknown: return String(localized: "Unknown")
        }
        var details = [status] + iommuDrivers
        if let iommuGroups, iommuGroups > 0 {
            details.append(String(localized: "\(iommuGroups) device groups"))
        }
        switch iommuDomain {
        case "translated": details.append(String(localized: "Default DMA Translation"))
        case "identity": details.append(String(localized: "Default DMA Passthrough"))
        case "mixed": details.append(String(localized: "Mixed Default DMA Domains"))
        default: break
        }
        return details.joined(separator: " · ")
    }

    static let remoteProbe = #"""
    printf 'virtualizationScan=1\n'
    cpu_virt=
    cpu_vendor=
    case "$architecture" in
        x86_64|i[3-6]86)
            cpu_features=$(awk '
                /^flags[[:space:]]*:/ {
                    seen = 1
                    for (i = 1; i <= NF; i++) {
                        if ($i == "vmx") vmx = 1
                        if ($i == "svm") svm = 1
                        if ($i == "ept") ept = 1
                        if ($i == "npt") npt = 1
                    }
                }
                END {
                    if (vmx) print (ept ? "vmx ept" : "vmx")
                    else if (svm) print (npt ? "svm npt" : "svm")
                    else if (seen) print "notDetected"
                }
            ' /proc/cpuinfo 2>/dev/null)
            cpu_virt=${cpu_features%% *}
            case "$cpu_features" in
                *' '*) printf 'cpuTranslation=%s\n' "${cpu_features#* }" ;;
            esac
            cpu_vendor=$(awk '/^vendor_id[[:space:]]*:/ { print $NF; exit }' /proc/cpuinfo 2>/dev/null)
            ;;
    esac

    kvm_probe=
    if [ -c /dev/kvm ]; then
        if command -v python3 >/dev/null 2>&1; then
            kvm_probe=$(python3 -I -S -c '
    import fcntl
    import sys

    try:
        device = open("/dev/kvm", "r+b", buffering=0)
    except OSError:
        print("kvmDevice=inaccessible")
    else:
        with device:
            print("kvmDevice=accessible")
            if sys.argv[1] in ("aarch64", "arm64"):
                # KVM_CHECK_EXTENSION and KVM_CAP_ARM_EL2 from Linux UAPI.
                try:
                    supported = fcntl.ioctl(device, 0xAE03, 240)
                except OSError:
                    pass
                else:
                    print("kvmNested=enabled" if supported > 0 else "kvmNested=disabled")
    ' "$architecture" 2>/dev/null)
        fi
        if [ -n "$kvm_probe" ]; then
            printf '%s\n' "$kvm_probe"
        elif [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
            printf 'kvmDevice=present\n'
        else
            printf 'kvmDevice=inaccessible\n'
        fi
    elif [ -d /sys/class/misc/kvm ]; then
        printf 'kvmDevice=notExposed\n'
    elif [ -r /dev ] && [ -x /dev ]; then
        printf 'kvmDevice=notDetected\n'
    fi

    case "$architecture" in
        aarch64|arm64)
            if [ -d /sys/class/misc/kvm ] || [ "$kvm_probe" != "${kvm_probe#kvmDevice=accessible}" ]; then
                cpu_virt=armEL2
            fi
            ;;
    esac
    printf 'cpuVirtualization=%s\n' "$cpu_virt"

    nested_parameter=
    case "$cpu_virt" in
        vmx) nested_parameter=/sys/module/kvm_intel/parameters/nested ;;
        svm) nested_parameter=/sys/module/kvm_amd/parameters/nested ;;
    esac
    if [ -n "$nested_parameter" ]; then
        case "$(read_value "$nested_parameter")" in
            [Yy1]) printf 'kvmNested=enabled\n' ;;
            [Nn0]) printf 'kvmNested=disabled\n' ;;
        esac
    fi

    iommu_registered=0
    for unit in /sys/class/iommu/*; do
        [ -d "$unit" ] || continue
        iommu_registered=1
        driver=$(readlink "$unit/device/driver" 2>/dev/null)
        case "${unit##*/}:${driver##*/}" in
            dmar*:*) printf 'iommuDriver=Intel VT-d\n' ;;
            ivhd*:*) printf 'iommuDriver=AMD-Vi\n' ;;
            *smmu*:*|*:arm-smmu*) printf 'iommuDriver=Arm SMMU\n' ;;
            *virtio*:*|*:virtio_iommu) printf 'iommuDriver=Virtio IOMMU\n' ;;
        esac
    done

    iommu_groups=0
    iommu_dma=0
    iommu_identity=0
    group_root=/sys/kernel/iommu_groups
    if [ -r "$group_root" ] && [ -x "$group_root" ]; then
        for group in "$group_root"/[0-9]*; do
            [ -d "$group/devices" ] || continue
            iommu_groups=$((iommu_groups + 1))
            case "$(read_value "$group/type")" in
                DMA|DMA-FQ) iommu_dma=$((iommu_dma + 1)) ;;
                identity) iommu_identity=$((iommu_identity + 1)) ;;
            esac
        done
    fi
    if [ "$iommu_groups" -gt 0 ]; then
        printf 'iommu=active\niommuGroups=%s\n' "$iommu_groups"
        if [ "$iommu_dma" -eq "$iommu_groups" ]; then
            printf 'iommuDomain=translated\n'
        elif [ "$iommu_identity" -eq "$iommu_groups" ]; then
            printf 'iommuDomain=identity\n'
        elif [ "$((iommu_dma + iommu_identity))" -eq "$iommu_groups" ]; then
            printf 'iommuDomain=mixed\n'
        fi
    elif [ "$iommu_registered" -eq 1 ]; then
        printf 'iommu=registered\n'
    else
        boot_options=$(read_value /proc/cmdline)
        case "$cpu_vendor $boot_options " in
            *' iommu=off '*|*' iommu=off,'*|GenuineIntel*' intel_iommu=off '*|AuthenticAMD*' amd_iommu=off '*)
                printf 'iommu=disabledAtBoot\n'
                ;;
            *)
                if [ -r /sys/kernel ] && [ -x /sys/kernel ]; then
                    printf 'iommu=notDetected\n'
                fi
                ;;
        esac
    fi
    """#
}
