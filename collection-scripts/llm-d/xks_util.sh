#!/bin/bash
# Common auto-discovery function for both namespaced and cluster-scoped resources
function auto_discover_resources() {
    local namespaced="$1"
    local dest_dir="$2"
    local namespace="$3"   # only used if namespaced=true

    local scope_flag="--namespaced=${namespaced}"
    local ns_flag=""
    if [[ "$namespaced" == "true" ]]; then
        ns_flag="-n ${namespace}"
    fi

    # shellcheck disable=SC2086
    while IFS= read -r line; do
        local resource_name
        local api_version
        resource_name=$(echo "$line" | awk '{print $1}')
        api_version=$(echo "$line" | awk '{print $3}')
        [[ -z "$resource_name" ]] && continue # handle warning line

        # Check if any resources of this type exist
        if ! $KUBECTL get "$resource_name" $ns_flag --no-headers 2>/dev/null | grep -q .; then
            continue  # skip if not exist
        fi

        local api_group="${api_version%/*}"
        [[ "$api_version" != */* ]] && api_group="core" # core only show as v1
        local subdir="${api_group}"

        mkdir -p "${dest_dir}/${subdir}"

        # Special handling for events: transform 'kind: List' to 'kind: EventList'
        # This is needed for oc adm must-gather post-processing
        if [[ "$resource_name" == "events" ]]; then
            $KUBECTL get "$resource_name" $ns_flag -o yaml 2>/dev/null | \
                sed 's/^kind: List$/kind: EventList/' > "${dest_dir}/${subdir}/${resource_name}.yaml"
        else
            $KUBECTL get "$resource_name" $ns_flag -o yaml > "${dest_dir}/${subdir}/${resource_name}.yaml" 2>/dev/null
        fi
    done < <($KUBECTL api-resources $scope_flag --no-headers 2>/dev/null)
}

# kubectl-based replacement for 'oc adm inspect'
# Collects: namespace yaml, all resources, pod logs, events etc
function kubectl_inspect() {
    local resource="$1"
    local namespace="$2"
    local dest_dir="${DST_DIR}"

    # Handle namespace/name format
    if [[ "$resource" == namespace/* ]]; then
        namespace="${resource#namespace/}"
        resource="namespace"
    fi

    if [[ "$resource" == "namespace" ]] && [[ -n "$namespace" ]]; then
        # Check if namespace exists first
        if ! $KUBECTL get namespace "$namespace" &>/dev/null; then
            echo "WARNING: Namespace $namespace does not exist, skipping"
            return 1
        fi
        echo "DEBUG: kubectl_inspect: resource type as ${resource} in namesapce ${namespace}"
        local ns_dir="${dest_dir}/namespaces/${namespace}"
        mkdir -p "${ns_dir}"

        # Get namespace yaml
        $KUBECTL get namespace "$namespace" -o yaml > "${ns_dir}/${namespace}.yaml" 2>/dev/null

        # Auto-discover all namespaced resources
        auto_discover_resources "true" "${ns_dir}" "${namespace}"

        # Get container logs from pods in parallel
        local log_pids=()
        for pod in $($KUBECTL get pods -n "$namespace" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
            (
                local pod_dir="${ns_dir}/pods/${pod}"
                mkdir -p "${pod_dir}"
                $KUBECTL get pod "$pod" -n "$namespace" -o yaml > "${pod_dir}/${pod}.yaml" 2>/dev/null

                # Get logs for each container
                for container in $($KUBECTL get pod "$pod" -n "$namespace" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null); do
                    mkdir -p "${pod_dir}/${container}/logs"
                    # shellcheck disable=SC2086,SC2154
                    $KUBECTL logs "$pod" -n "$namespace" -c "$container" $log_collection_args > "${pod_dir}/${container}/logs/current.log" 2>/dev/null || true
                    # shellcheck disable=SC2086
                    $KUBECTL logs "$pod" -n "$namespace" -c "$container" --previous $log_collection_args > "${pod_dir}/${container}/logs/previous.log" 2>/dev/null || true
                done
            ) &
            log_pids+=($!)
        done
        # Wait for all pod log collections
        for pid in "${log_pids[@]}"; do
            wait "$pid" 2>/dev/null
        done
        return 0
    elif [[ -n "$namespace" ]]; then
        # Collect specific resource type in namespace
        echo "DEBUG: kubectl_inspect: resource type as ${resource} in namespace ${namespace}"
        local res_name="${resource##*/}"  # extract name after last /
        local res_dir="${dest_dir}/namespaces/${namespace}/${resource}"
        mkdir -p "${res_dir}"
        $KUBECTL get "$resource" -n "$namespace" -o yaml > "${res_dir}/${res_name}.yaml" 2>/dev/null || true
        return 0
    fi
}

# Auto-discover and collect all cluster-scoped resources
function collect_cluster_scoped_resources() {
    local dest_dir="${DST_DIR}/cluster-scoped-resources"
    auto_discover_resources "false" "${dest_dir}"
}

# run gather in the namespaces in parallel, also collecting custom resources
function run_k8sgather() {
    local namespaces="$1"
    shift
    local resources=("$@")
    local pids=()

    for ns in $namespaces; do
        (
            # Only collect specific resource types, not entire namespace
            for resource in "${resources[@]}"; do
                kubectl_inspect "$resource" "$ns" 2>/dev/null
            done
        ) &
        pids+=($!)
    done

    # Wait for all namespace collections to complete
    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null
    done
}

# Detect xKS distro
function detect_k8s_distro() {
    local distro="other" # the rest from ocp, cks, aks, eks and gke for now.

    # Determine which command to use (take oc proceed at this stage does not really matter which one to use)
    local cmd
    if command -v oc &> /dev/null; then
        cmd="oc"
    elif command -v kubectl &> /dev/null; then
        cmd="kubectl"
    else # This should never get hit
        echo "ERROR: Neither 'oc' nor 'kubectl' command found. Cannot proceed." >&2
        exit 1
    fi

    # Check if infrastructures.config.openshift.io exists - definitive OCP indicator
    if ${cmd} get infrastructures.config.openshift.io cluster &>/dev/null; then
        distro="ocp"
    else
        local kernel_version provider_id os_image
        kernel_version=$(${cmd} get nodes -o jsonpath='{.items[0].status.nodeInfo.kernelVersion}' 2>/dev/null)
        provider_id=$(${cmd} get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null)

        # Check kernel version for CKS
        if echo "$kernel_version" | grep -qi "coreweave"; then
            distro="cks"
        # Check provider for AKS
        elif echo "$provider_id" | grep -q "^azure://"; then
            distro="aks"
        # Check for GKE
        elif echo "$provider_id" | grep -q "^gce://"; then
            distro="gke"
        # Check for EKS
        elif echo "$provider_id" | grep -q "^aws://" && \
            ${cmd} version -o json 2>/dev/null | grep -q '\-eks-'; then
            distro="eks"
        else
            # Fallback: check os_image for OpenShift
            os_image=$(${cmd} get nodes -o jsonpath='{.items[0].status.nodeInfo.osImage}' 2>/dev/null)
            if echo "$os_image" | grep -q "Red Hat Enterprise Linux CoreOS"; then
                distro="ocp"
            fi
        fi
    fi

    echo "$distro"
}
