# 多集群

## 配置

搭建第二个k8s集群是为了实现流水线的多集群调度功能，本地电脑配置有限，所以第二集群只保留master一个节点

- k8s-master一台，2c6g，80g硬盘

## 前置操作

k8s的搭建参考 [v1.23.3.md](./v1.23.3.md)

## 安装 Master 节点

```shell
sudo kubeadm init \
    --pod-network-cidr=10.10.0.0/16 \
    --apiserver-advertise-address=192.168.10.135 \
    --kubernetes-version=v1.23.3
```

- --pod-network-cidr，设置集群里 Pod 的 IP 地址段
- 192.168.10.135是master虚拟机节点的ip地址

命令输出

```shell
Your Kubernetes control-plane has initialized successfully!

To start using your cluster, you need to run the following as a regular user:

  mkdir -p $HOME/.kube
  sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
  sudo chown $(id -u):$(id -g) $HOME/.kube/config

Alternatively, if you are the root user, you can run:

  export KUBECONFIG=/etc/kubernetes/admin.conf

You should now deploy a pod network to the cluster.
Run "kubectl apply -f [podnetwork].yaml" with one of the options listed at:
  https://kubernetes.io/docs/concepts/cluster-administration/addons/

Then you can join any number of worker nodes by running the following on each as root:

kubeadm join 192.168.10.135:6443 --token ks1nk7.1oz30bhub68zrp8j \
	--discovery-token-ca-cert-hash sha256:d6f144a74d7bd7e24c123e301aba7ed877944fff7f6d13b4ba8784210c220c2f
```

输出里面的这块内容需要再执行下

```shell
To start using your cluster, you need to run the following as a regular user:

  mkdir -p $HOME/.kube
  sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
  sudo chown $(id -u):$(id -g) $HOME/.kube/config
```

## 安装flannel插件

参考源文档

## 查看节点是否ready

```shell
root@k8s-master-2:/home/seayang/Documents# kubectl get nodes
NAME           STATUS   ROLES                  AGE     VERSION
k8s-master-2   Ready    control-plane,master   7m29s   v1.23.3
```

由于本集群只有master一个节点，需要允许其可调度，需要移除一个污点

```shell
kubectl taint nodes k8s-master-2 node-role.kubernetes.io/master:NoSchedule-
```
