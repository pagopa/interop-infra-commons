#!/bin/bash
set -euo pipefail

help() {
    echo "Usage:
        [ -e | --environment ] Environment used to detect values.yaml for linting
        [ -u | --untar ] Untar downloaded charts
        [ -v | --verbose ] Show debug messages
        [ -cp | --chart-path ] Path to Chart.yaml file (overrides environment selection; must be an existing file)
        [ -h | --help ] This help
        [ -dpi | --disable-plugins-install ] Do not install helm plugins (default: false)
        [ --argocd-plugin ] Set argocd plugin as caller of the script (default: false)"
    exit 2
}

PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"
ROOT_DIR="$PROJECT_DIR"

#SCRIPTS_FOLDER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"


args=$#
untar=false
environment=""
step=1
verbose=false
chart_path=""
disable_plugins_install=false
argocd_plugin=false

# Check args
for (( i=0; i<$args; i+=$step ))
do
    case "$1" in
        -e| --environment )
          [[ "${2:-}" ]] || "Environment cannot be null" || help
          environment=$2
          step=2
          shift 2
          ;;
        -u| --untar )
          untar=true
          step=1
          shift 1
          ;;
        -v| --verbose )
          verbose=true
          step=1
          shift 1
          ;;
        -h | --help )
          help
          ;;
        -cp | --chart-path )
          [[ "${2:-}" ]] || { echo "Error: The chart path (-cp/--chart-path) cannot be null or empty."; help; }
          chart_path="$2"
          step=2
          shift 2
          ;;
        -dpi | --disable-plugins-install )
          disable_plugins_install=true
          step=1
          shift 1
          ;;
        --argocd-plugin )
          argocd_plugin=true
          step=1
          shift 1
          ;;
        *)
          echo "Unexpected option: $1"
          help

          ;;
    esac
done

if [[ "$argocd_plugin" == "true" ]]; then
    suppressOutput
fi

# Validate path to Chart.yaml
if [[ -n "$chart_path" ]]; then
    resolved_chart_path="$chart_path"
else
    resolved_chart_path="$ROOT_DIR/commons/$environment/Chart.yaml"
fi

if [[ ! -e "$resolved_chart_path" ]]; then
    echo "ERROR: Directory or file not found: '$resolved_chart_path'" >&2
    exit 1
fi

if [[ "$(basename "$resolved_chart_path")" != "Chart.yaml" ]]; then
    echo "ERROR: Chart path must be a file named 'Chart.yaml' (got: $(basename "$resolved_chart_path"))" >&2
    exit 1
fi

echo "Resolved chart path: $resolved_chart_path"

function getHelmDiffPluginVersion()
{
    local version
    if ! version=$(helm diff version); then
        echo "Error: Helm diff is missing or cannot run. Install a compatible helm-diff plugin." >&2
        return 1
    fi
    if [[ -z "$version" ]]; then
        echo "Error: Helm diff did not report its version." >&2
        return 1
    fi
    printf '%s\n' "$version"
}

function setupHelmDiffPlugin()
{
    local helm_version plugin_list plugin_version os arch plugin_url data_home
    local plugin_release="3.15.16"
    local -a install_options=()

    if ! helm_version=$(helm version --template '{{.Version}}'); then
        echo "Error: Cannot determine Helm version." >&2
        return 1
    fi
    case "$helm_version" in
        v3.*|v4.*) ;;
        *) echo "Error: Unsupported Helm version '$helm_version'; Helm 3 or 4 is required." >&2; return 1 ;;
    esac

    if ! plugin_list=$(helm plugin list); then
        echo "Error: Cannot list Helm plugins." >&2
        return 1
    fi
    if ! awk 'NR > 1 && $1 == "diff" { found = 1 } END { exit !found }' <<< "$plugin_list"; then
        echo "Installing helm-diff $plugin_release"
        case "$helm_version" in
            v3.*)
                plugin_url="https://github.com/databus23/helm-diff"
                install_options=(--version "v$plugin_release")
                ;;
            v4.*)
                if [[ -n "${HELM_PLUGINS:-}" ]]; then
                    if ! data_home=$(helm env HELM_DATA_HOME); then
                        echo "Error: Cannot determine Helm data directory." >&2
                        return 1
                    fi
                    if [[ "${HELM_PLUGINS%/}" != "${data_home%/}/plugins" ]]; then
                        echo "Error: Helm 4 installs plugins under HELM_DATA_HOME/plugins, but HELM_PLUGINS points elsewhere. Align these paths before installation." >&2
                        return 1
                    fi
                fi
                case "$(uname -s)" in
                    Linux) os=linux ;;
                    Darwin) os=macos ;;
                    FreeBSD) os=freebsd ;;
                    MINGW*|MSYS*|CYGWIN*) os=windows ;;
                    *) echo "Error: Unsupported operating system for helm-diff." >&2; return 1 ;;
                esac
                case "$(uname -m)" in
                    x86_64|amd64) arch=amd64 ;;
                    aarch64|arm64) arch=arm64 ;;
                    armv6l) arch=armv6 ;;
                    armv7l) arch=armv7 ;;
                    ppc64le|s390x) arch=$(uname -m) ;;
                    *) echo "Error: Unsupported architecture for helm-diff." >&2; return 1 ;;
                esac
                case "$os/$arch" in
                    linux/amd64|linux/arm64|linux/armv6|linux/armv7|linux/ppc64le|linux/s390x|\
                    macos/amd64|macos/arm64|freebsd/amd64|freebsd/arm64|windows/amd64|windows/arm64) ;;
                    *) echo "Error: No helm-diff package for $os/$arch." >&2; return 1 ;;
                esac
                plugin_url="https://github.com/databus23/helm-diff/releases/download/v$plugin_release/helm-diff-$os-$arch.tgz"
                install_options=(--verify)
                if [[ -n "${HELM_DIFF_KEYRING:-}" ]]; then
                    install_options+=(--keyring "$HELM_DIFF_KEYRING")
                fi
                ;;
        esac
        if ! helm plugin install "$plugin_url" "${install_options[@]}"; then
            echo "Error: Failed to install helm-diff $plugin_release. For Helm 4, configure a trusted signing key in the Helm keyring or HELM_DIFF_KEYRING." >&2
            return 1
        fi
    fi

    if ! plugin_version=$(getHelmDiffPluginVersion); then
        return 1
    fi
    echo "Helm diff plugin ready: $plugin_version"
}

function setupHelmDeps()
{
    untar=$1
    # Create charts directory and copy Chart.yaml into it
    cd "$ROOT_DIR"

    rm -rf charts

    if [[ $verbose == true ]]; then
        echo "Creating directory charts"
    fi
    mkdir -p charts

    if [[ $verbose == true ]]; then
        echo "Copying Chart.yaml to charts"
    fi
    cp "$resolved_chart_path" charts/Chart.yaml
    
    # Execute helm commands
    echo "# Helm dependencies setup #"
    echo "-- Add PagoPA eks repos --"
    
    helm repo add interop-eks-microservice-chart https://pagopa.github.io/interop-eks-microservice-chart > /dev/null
    helm repo add interop-eks-cronjob-chart https://pagopa.github.io/interop-eks-cronjob-chart > /dev/null

    echo "-- Update PagoPA eks repo --"
    
    helm repo update interop-eks-microservice-chart > /dev/null
    helm repo update interop-eks-cronjob-chart > /dev/null

    if [[ $verbose == true ]]; then
        echo "-- Search PagoPA charts in repo --"
    fi
    helm search repo interop-eks-microservice-chart > /dev/null
    helm search repo interop-eks-cronjob-chart > /dev/null

    if [[ $verbose == true ]]; then
        echo "-- List chart dependencies --"
    fi
    
    helm dep list charts | awk '{printf "%-35s %-15s %-20s\n", $1, $2, $3}'
    
    cd charts

    if [[ $verbose == true ]]; then
        echo "-- Build chart dependencies --"
    fi
    
    # Execute helm dependency update command
    dep_up_result=$(helm dep up)
    if [[ $verbose == true ]]; then
        echo $dep_up_result
    fi

    cd "$ROOT_DIR"
    if [[ $untar == true ]]; then
    # Untar downloaded charts to the root charts directory
        for filename in charts/charts/*.tgz; do
            [ -e "$filename" ] || continue
            
            echo "Processing $filename"
            
            basename_file=$(basename "$filename" .tgz)
            chart_name="${basename_file%-*}"
            target_dir="charts/$chart_name"

            echo "→ Extracting to $target_dir"
            
            mkdir -p "$target_dir"
            tar -xzf "$filename" -C "$target_dir" --strip-components=1
            rm -f "$filename"
        done
    fi
    # Remove temp charts directory
    if [[ $verbose == true ]]; then
        echo "Removing charts/charts directory"
    fi
    rm -rf charts/charts

    if [[ "$disable_plugins_install" == "false" ]]; then
        echo "-- Setting up helm diff plugin --"
        setupHelmDiffPlugin
    fi

    echo "-- Helm dependencies setup ended --"
}

setupHelmDeps $untar

if [[ "$argocd_plugin" == "true" ]]; then
    restoreOutput
fi

exit 0