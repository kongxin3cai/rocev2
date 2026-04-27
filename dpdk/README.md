# DPDK + Soft RoCE Path

该目录提供与 RDMA 路径等价的 1G 文件传输执行入口，但实现路线为：

- 数据面：DPDK 用户态应用
- RoCE 能力：软件 RoCE（RXE）

注意：不会修改现有 RDMA 路径下任何文件与脚本。

## 架构说明（与主路径对照）

对照关系如下：

- 主目录 `rdma/`：内核态 RDMA 路线（RXE/SIW）
- 当前目录 `dpdk/`：用户态数据面路线（DPDK + 软件 RoCE）

术语约定：

- “用户态”指主要收发与数据面逻辑在用户空间执行。
- 不要把“用户态数据面”直接等同于“天然零拷贝”；是否零拷贝取决于具体实现。

## 目录约定

- DPDK server 二进制：`dpdk/bin/dpdk_roce_file_server`
- DPDK client 二进制：`dpdk/bin/dpdk_roce_file_client`
- 启动脚本：`dpdk/run_1g_transfer_dpdk_softroce.sh`
- 模板源码目录：`dpdk/src`

## 构建模板二进制

```bash
cd /home/xugang/rdma/rdma/dpdk
make
```

说明：

- 当前 `make` 产物是“最小可运行模板”，用于打通脚本与参数接口。
- 你后续可以在 `dpdk/src/dpdk_roce_file_server.c` 与 `dpdk/src/dpdk_roce_file_client.c` 内替换为真实 DPDK + 软件 RoCE 数据面实现。

## 二进制参数约定

- server:
  `dpdk_roce_file_server <bind_ip> <output_file> <port> [-- <dpdk eal args>]`
- client:
  `dpdk_roce_file_client <server_ip> <input_file> <port> <source_ip> [-- <dpdk eal args>]`

## 执行方式

```bash
cd /home/xugang/rdma/rdma
sudo ./dpdk/run_1g_transfer_dpdk_softroce.sh
```

可选：传入 EAL 参数

```bash
cd /home/xugang/rdma/rdma
sudo DPDK_EAL_ARGS_SERVER="-l 0-1 -n 4 --in-memory" \
     DPDK_EAL_ARGS_CLIENT="-l 2-3 -n 4 --in-memory" \
     ./dpdk/run_1g_transfer_dpdk_softroce.sh
```

## 输出

- 接收文件：`data/server/movie_1g.dpdk.recv.bin`
- 抓包文件：`output/movie_1g_dpdk_softroce.pcap`
- 日志：
  - `output/movie_1g_dpdk_server.log`
  - `output/movie_1g_dpdk_client.log`
  - `output/movie_1g_dpdk_tcpdump.log`

脚本结束会输出：

- 发送/接收文件 MD5
- `udp/4791` 报文数量（RoCEv2 统计）
