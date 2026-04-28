# RoCEv2（单 QP 跑通版本）

本仓库为 **单 QP（`QP_COUNT=1`）** 端到端 RoCEv2 文件传输的可用快照：内核路径 **RXE + rdmacm** 与可选的 **`rocev2_dpdk/`** 用户态 DPDK 自定义载荷对照实现均在此目录下可构建、可脚本化运行。

主路径使用 **`server.sh` / `client.sh`** 启动 `rdma_file_server` / `rdma_file_client`，固定 **RoCEv2**（`RDMA_PS_UDP`，CM 端口 **4791**）。多 QP、多连接扩展不在本版本范围内。

## 架构说明

- **主路径**：内核 `rdmacm` + RXE，`src/file_*.c` 固定 RoCEv2。

## 目录约定

- 源文件目录：`data/client`
- 接收文件目录：`data/server`
- 抓包和日志目录：`output`
- 可执行文件目录：`bin`

## 方式 1：两机运行（推荐）

### 1) 服务端启动

```bash
cd /path/to/rdma
SERVER_IP=<server_ip> OUT_FILE=/tmp/recv.bin ./server.sh
```

可选配置 RoCEv2 MTU（字节）：

```bash
SERVER_IP=<server_ip> OUT_FILE=/tmp/recv.bin MTU=1500 ./server.sh
```

### 2) 客户端发送

```bash
cd /path/to/rdma
SERVER_IP=<server_ip> CLIENT_IP=<client_ip> IN_FILE=/tmp/send.bin ./client.sh
```

可选限速与 QP 参数（当前 `QP_COUNT` 仅支持 `1`）：

```bash
SERVER_IP=<server_ip> CLIENT_IP=<client_ip> IN_FILE=/tmp/send.bin BANDWIDTH_MBPS=500 QP_COUNT=1 ./client.sh
```

也支持位置参数：

```bash
./server.sh <server_ip> [output_file] [port] [mtu]
./client.sh <server_ip> [input_file] [port] <client_ip> [bandwidth_mbps] [qp_count]
```

## Make

```bash
make              # 构建 RoCEv2 主路径与附带示例程序
```

## 附录：`rdma_write_*` 小示例（非主路径）

`rdma_write_server` / `rdma_write_client` / `rdma_write_flood_client` 仍是独立演示程序，
用于基础 verbs/CM 行为验证，不参与 `server.sh` / `client.sh` 主流程。

- 默认使用 `common.h` 里的端口 `7471`
- 与 `rdma_file_*` 的 RoCEv2 文件传输路径相互独立
