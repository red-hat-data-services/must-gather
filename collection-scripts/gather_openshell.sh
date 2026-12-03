#!/bin/bash
# shellcheck disable=SC1091
: "${SCRIPT_DIR:=$(dirname "$0")}"
source "${SCRIPT_DIR}/common.sh"
source "${SCRIPT_DIR}/llm-d/xks_util.sh"
: "${KUBECTL:=kubectl}"
: "${log_collection_args:=}"

# OpenShell's Kubernetes backend can use the optional Agent Sandbox API.
resources=()
if "${KUBECTL}" api-resources --api-group=agents.x-k8s.io -o name | \
    grep -qx 'sandboxes.agents.x-k8s.io'; then
    resources+=("sandboxes.agents.x-k8s.io")
fi

# Gateways and shared supervisors use Helm labels. Sandbox pods and managed
# workspace namespaces use OpenShell labels, including workspaces outside the
# gateway namespace. Keep discovery independent of release and namespace names.
nslist=$(
    {
        printf '%s\n' "${OPENSHELL_NAMESPACE:-}"
        "${KUBECTL}" get deployments,statefulsets,pods --all-namespaces \
            -l 'app.kubernetes.io/name in (openshell,openshell-supervisor)' \
            -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}'
        "${KUBECTL}" get pods --all-namespaces \
            -l openshell.ai/managed-by=openshell \
            -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}'
        "${KUBECTL}" get pods --all-namespaces \
            -l openshell.ai/boundary-role=workload \
            -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}'
        "${KUBECTL}" get deployments --all-namespaces \
            -l 'app in (agent-sandbox-controller,sandbox-router)' \
            -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}'
        for resource in "${resources[@]}"; do
            "${KUBECTL}" get "$resource" --all-namespaces \
                -l openshell.ai/managed-by=openshell \
                -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}'
        done
        "${KUBECTL}" get namespaces \
            -l openshell.ai/managed-by=openshell \
            -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
    } | sort -u | sed '/^$/d'
)

if [[ -z "$nslist" ]]; then
    exit 0
fi

# Runtime configuration is cluster-scoped and is not included in namespace
# inspection. Keep query failures nonfatal, as in the other collectors.
runtime_dir="${DST_DIR}/openshell/runtime"
mkdir -p "$runtime_dir"
for resource in runtimeclasses.node.k8s.io kataconfigs.kataconfiguration.openshift.io; do
    resource_output=$(mktemp)
    if "${KUBECTL}" get "$resource" -o yaml > "$resource_output" 2>/dev/null; then
        mv "$resource_output" "$runtime_dir/${resource}.yaml"
    else
        rm -f "$resource_output"
    fi
done

# Follow the same namespace collection paths as the other components. The
# kubectl helper needs an explicit namespace resource to include pod logs.
if [[ "${K8S_DISTRO:-}" == "ocp" ]] && command -v oc >/dev/null 2>&1; then
    run_mustgather "$nslist" "${resources[@]}"
else
    run_k8sgather "$nslist" namespace
fi
