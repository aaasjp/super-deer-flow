#!/bin/bash
# DeerFlow k3s 一键健康检查
# 用法: bash docs/k3s-health-check.sh
set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m'

check() {
    local label="$1"; shift
    if "$@" &>/dev/null; then
        echo -e "  ${GREEN}✓${NC} $label"
        return 0
    else
        echo -e "  ${RED}✗${NC} $label"
        return 1
    fi
}

echo "========== k3s 服务 =========="
systemctl is-active k3s 2>/dev/null && echo -e "${GREEN}k3s: active${NC}" || echo -e "${RED}k3s: inactive${NC}"

echo ""
echo "========== 节点状态 =========="
kubectl get nodes 2>/dev/null || echo -e "${RED}无法连接集群${NC}"

echo ""
echo "========== DeerFlow Pods =========="
kubectl -n deer-flow get pods 2>/dev/null

echo ""
echo "========== 组件连通性 =========="
check "gateway → nginx (:2026)" \
    kubectl -n deer-flow exec deploy/deer-flow-deer-flow-gateway -- \
    curl -s -o /dev/null -w "%{http_code}" http://nginx:2026
check "gateway → postgres (:5432)" \
    kubectl -n deer-flow exec deploy/deer-flow-deer-flow-gateway -- \
    python3 -c "import socket;s=socket.socket();s.settimeout(3);s.connect(('postgres',5432));print('OK')"
check "gateway → redis (:6379)" \
    kubectl -n deer-flow exec deploy/deer-flow-deer-flow-gateway -- \
    python3 -c "import socket;s=socket.socket();s.settimeout(3);s.connect(('redis',6379));print('OK')"

echo ""
echo "========== PVC 状态 =========="
kubectl -n deer-flow get pvc 2>/dev/null

echo ""
echo "========== 最近 Warning 事件 =========="
kubectl -n deer-flow get events --field-selector type=Warning --sort-by=.metadata.creationTimestamp 2>/dev/null | tail -10

echo ""
echo -e "${GREEN}检查完成${NC}"