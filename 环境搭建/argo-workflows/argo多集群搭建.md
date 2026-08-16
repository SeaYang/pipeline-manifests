# 多集群

## 前置操作

参考 [v3.4.8.md](./v3.4.8.md)

### 验证是否安装成功

```shell
root@k8s-master-2:/home/seayang/Documents# kubectl get pods -n argo
NAME                                   READY   STATUS    RESTARTS   AGE
argo-server-c7d4d7f8b-w8vxk            1/1     Running   0          5m8s
workflow-controller-8646cbc66f-gpbxp   1/1     Running   0          5m8s
```

### 获取页面访问token

```shell
kubectl get secret -n argo
NAME                      TYPE                                  DATA   AGE
argo-server-token-jhrcc   kubernetes.io/service-account-token   3      5m28s
argo-token-jrhx5          kubernetes.io/service-account-token   3      5m28s
default-token-sw8cs       kubernetes.io/service-account-token   3      6m20s
root@k8s-master-2:/home/seayang/Documents# ARGO_TOKEN="Bearer $(kubectl get secret argo-server-token-jhrcc -n argo  -o=jsonpath='{.data.token}' | base64 --decode)"
root@k8s-master-2:/home/seayang/Documents# echo $ARGO_TOKEN
Bearer eyJhbGciOiJSUzI1NiIsImtpZCI6ImgtZWZTd2M3TmE4bTUxaS14MVhPVEhBY0x1NnRtd2xObTJxU01CbFM5ZVkifQ.eyJpc3MiOiJrdWJlcm5ldGVzL3NlcnZpY2VhY2NvdW50Iiwia3ViZXJuZXRlcy5pby9zZXJ2aWNlYWNjb3VudC9uYW1lc3BhY2UiOiJhcmdvIiwia3ViZXJuZXRlcy5pby9zZXJ2aWNlYWNjb3VudC9zZWNyZXQubmFtZSI6ImFyZ28tc2VydmVyLXRva2VuLWpocmNjIiwia3ViZXJuZXRlcy5pby9zZXJ2aWNlYWNjb3VudC9zZXJ2aWNlLWFjY291bnQubmFtZSI6ImFyZ28tc2VydmVyIiwia3ViZXJuZXRlcy5pby9zZXJ2aWNlYWNjb3VudC9zZXJ2aWNlLWFjY291bnQudWlkIjoiYzgzNmY1MjQtMTY5Ny00M2Y1LWIwMWMtZDMwZTExMjMyNjU2Iiwic3ViIjoic3lzdGVtOnNlcnZpY2VhY2NvdW50OmFyZ286YXJnby1zZXJ2ZXIifQ.uqqXRBxPFapVOp15gSgMoG_0_xD39lOLhLxFmj3jX5b4vAFxRt6RyjwyojVF78w_b1bi0wsQP4I7tS0IVD-L4YdH3hr8w_CajSbsBaRPPSvdRyuRP5q-XGPcg0bzrrgbLN56ZAp496rNdO70NRilK6MFuhSGeQTlHxzl1ZrEmMnfGdNHTItci2ekD0UqRdDVuLErFwjufoKLKGlwJTYUqjE_QOotPro3IscY275tWonu-nQur28E03LR6FoxgSJGtGsd9JYFq0vDz3ITzvOdnTbByrqqQ7aANRzQKndvZHBnLh_e-AQKRdDn6e_taICr9wUs8ZW-qjr4UnQ8j0sELw
```

### 开启页面访问

```shell
root@k8s-master-2:/home/seayang/Documents# kubectl -n argo port-forward --address 0.0.0.0 deployment/argo-server 2746:2746
Forwarding from 0.0.0.0:2746 -> 2746
```

浏览器访问：https://192.168.10.135:2746

**注意**一定要https开头，而不能http开头，会进入argo的登录页面，如下所示

<img src="../images/argo页面登录.png" alt="argo页面登录" width="100%">

将前面的ARGO_TOKEN的值，复制粘贴到中间的白色框内，然后点LOGIN按钮，进入下面的页面

<img src="../images/argo登录后的页面.png" alt="argo登录后的页面" width="100%">
