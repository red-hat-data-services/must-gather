#!/bin/bash
# shellcheck disable=SC1091
: "${SCRIPT_DIR:=$(dirname "$0")}"
source "${SCRIPT_DIR}/common.sh"

# The TrainingService CR is collected by gather.sh; its operand runs in the
# applications namespace, which gather.sh inspects. Here: the namespaces with
# RayJobs submitted through the Training Service API.
nslist=$($KUBECTL get rayjobs --all-namespaces -o json \
    | jq -r '.items[] | select(.metadata.annotations["training.rhoai.io/submission"]) | .metadata.namespace')
nslist=$(uniq_list "$nslist")

run_mustgather "$nslist" "rayjobs" "rayclusters"
