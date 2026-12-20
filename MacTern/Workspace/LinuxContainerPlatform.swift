import Foundation

struct LinuxContainerPlatform: Codable {
    enum Kind: String, CaseIterable, Codable {
        case docker, kubernetes, k3s, rke2, microk8s, podman

        var name: String {
            switch self {
            case .docker: "Docker"
            case .podman: "Podman"
            case .kubernetes, .k3s, .rke2, .microk8s: "Kubernetes"
            }
        }

        var distribution: String? {
            switch self {
            case .k3s: "K3s"
            case .rke2: "RKE2"
            case .microk8s: "MicroK8s"
            default: nil
            }
        }
    }

    private let kind: Kind
    private let version: String?

    init(kind: Kind, reportedVersion: String) {
        self.kind = kind
        let token = reportedVersion.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        let version = token.hasPrefix("v") ? String(token.dropFirst()) : token
        self.version = version.wholeMatch(of: #/[0-9]+\.[0-9]+(?:\.[0-9]+)?(?:[+~-][0-9A-Za-z.+~-]+)?/#) == nil
            ? nil : version
    }

    var description: String {
        let platform = version.map { "\(kind.name) \($0)" } ?? kind.name
        guard let distribution = kind.distribution else { return platform }
        return String(localized: "\(platform) (\(distribution))")
    }

    static let remoteProbe = #"""
    (
        PATH=$PATH:/usr/local/bin
        platforms_complete=1
        set -f
        original_ifs=$IFS
        IFS=:
        for search_directory in $PATH; do
            can_check_directory "$search_directory" || platforms_complete=0
        done
        IFS=$original_ifs

        # Version probes run concurrently so slow tools share the same SSH time budget.
        platform_version() {
            if command -v timeout >/dev/null 2>&1; then
                timeout -k 1 2 "$1" --version 2>/dev/null
            else
                "$1" --version 2>/dev/null
            fi | awk '
                $1 == "Kubernetes" && $2 ~ /^v?[0-9]/ { print $2; exit }
                $2 == "version" && $3 ~ /^v?[0-9]/ { sub(/,$/, "", $3); print $3; exit }
            '
        }

        # The Docker CLI can be installed without the local Docker engine.
        daemon=$(command -v dockerd 2>/dev/null)
        if [ -z "$daemon" ]; then
            for candidate in "$HOME/bin/dockerd" /snap/docker/current/bin/dockerd /var/lib/snapd/snap/docker/current/bin/dockerd; do
                can_check_directory "${candidate%/*}" || platforms_complete=0
                if [ -e "$candidate" ] && [ ! -x "$candidate" ]; then platforms_complete=0; fi
                [ -x "$candidate" ] || continue
                daemon=$candidate
                break
            done
        fi
        if [ -n "$daemon" ]; then
            printf 'containerPlatform=docker\t%s\n' "$(platform_version "$daemon")" &
        fi

        for platform in podman k3s rke2; do
            binary=$(command -v "$platform" 2>/dev/null) || continue
            if [ "$platform" = podman ]; then
                case "$(readlink -f "$binary" 2>/dev/null)" in */podman-remote) continue ;; esac
            fi
            printf 'containerPlatform=%s\t%s\n' "$platform" "$(platform_version "$binary")" &
        done

        (
            installed=
            for component in kubelet kube-apiserver; do
                binary=$(command -v "$component" 2>/dev/null) || continue
                installed=1
                version=$(platform_version "$binary")
                [ -n "$version" ] && break
            done
            if [ -n "$installed" ]; then
                printf 'containerPlatform=kubernetes\t%s\n' "$version"
            fi
        ) &

        # MicroK8s ships Kubernetes inside its snap.
        for metadata in /snap/microk8s/current/meta/snap.yaml /var/lib/snapd/snap/microk8s/current/meta/snap.yaml; do
            can_check_directory "${metadata%/*}" || platforms_complete=0
            if [ -e "$metadata" ] && [ ! -r "$metadata" ]; then platforms_complete=0; fi
            [ -r "$metadata" ] || continue
            version=$(awk '/^version:/ { print $2; exit }' "$metadata" 2>/dev/null)
            printf 'containerPlatform=microk8s\t%s\n' "$version"
            break
        done

        wait
        if [ "$platforms_complete" -eq 1 ]; then
            printf 'containerPlatformScan=complete\n'
        else
            printf 'containerPlatformScan=1\n'
        fi
    )
    """#
}
