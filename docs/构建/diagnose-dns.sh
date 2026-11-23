#!/usr/bin/env bash
# maven-build Pod 出网诊断脚本（在 master 节点或任何可 kubectl 的机器上执行）
# 用法：bash diagnose-dns.sh [namespace]（默认 argo）
set -u
NS="${1:-argo}"

run() { echo; echo "===== $* ====="; "$@" 2>&1 | head -25; }

echo "######## A. 宿主机（VM）层 ########"
run cat /etc/resolv.conf
run ip route
run ping -c 2 -W 3 192.168.10.2
run nslookup maven.aliyun.com
run curl -sI -m 8 https://maven.aliyun.com/repository/public/ -o /dev/null -w 'aliyun HTTP %{http_code} 耗时%{time_total}s\n'

echo
echo "######## B. Pod 层（模拟 maven-build 容器环境）########"
# 用集群里已有的 maven-ci 镜像起一次性 Pod，容器内完整复现 JVM/glibc 解析路径
run kubectl -n "$NS" run dns-diag --rm -i --restart=Never \
    --overrides='{"spec":{"imagePullSecrets":[{"name":"nexus-registry-credentials"}]}}' \
    --image=192.168.10.134:8082/maven-ci:3.9.9-temurin-8 -- bash -c '
      echo "--- /etc/resolv.conf ---"; cat /etc/resolv.conf
      echo "--- getent hosts maven.aliyun.com（glibc 路径，JVM 用的就是它）---"
      getent hosts maven.aliyun.com || echo "FAIL: glibc 解析失败（Name or service not known 的来源）"
      echo "--- getent hosts 192.168.10.134（IP 反查，测 CoreDNS 是否只对内网正常）---"
      getent hosts 192.168.10.134 || echo "（无 PTR 记录，正常）"
      echo "--- 直连内网 nexus3 ---"
      curl -s -m 5 -o /dev/null -w "nexus3 HTTP %{http_code}\n" http://192.168.10.134:8081/repository/maven-public/ || echo "nexus3 不可达"
      echo "--- 绕过 DNS 直连 aliyun IP（分离『解析失败』与『网络不通』）---"
      curl -s -m 8 -o /dev/null -w "aliyun-by-IP HTTP %{http_code}\n" https://36.151.63.53/ -k || echo "直连 IP 失败：网络层不通（NAT/SNAT 问题）"
    '
