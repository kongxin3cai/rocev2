# RoCEv2 DPDK User-Space Transfer

This directory is a DPDK user-space variant of the main `rocev2_rxe` project. It matches the same **single-QP / single-flow** scope as the root tree (reliable custom UDP-style payload, not a full HW RDMA stack). For the “单 QP 跑通” release note, see the root `README.md`. Use `benchmark_compare.sh` and `benchmark_config.json` for kernel vs DPDK comparisons.

## Structure

- `server.sh` / `client.sh`: start scripts (same style as main project)
- `src/`: DPDK user-space client/server source
- `Makefile`: builds `bin/dpdk_roce_file_server` and `bin/dpdk_roce_file_client`
- `auth_config.json` / `run_config.json`: same config layout as main project
- `data/`, `output/`, `bin/`: runtime artifacts and binaries

## Requirements

- DPDK dev package with `pkg-config` metadata (`libdpdk`)
- NIC bound to a DPDK-compatible driver (e.g. `vfio-pci`)
- Hugepages configured

## Build

```bash
cd rocev2_dpdk
make
```

## Run Server

```bash
SERVER_IP=192.168.1.243 DPDK_PORT_ID=0 DPDK_EAL_ARGS="--in-memory -l 0-1 -n 4" ./server.sh
```

## Run Client

```bash
SERVER_IP=192.168.1.243 CLIENT_IP=192.168.1.24 DPDK_DST_MAC=00:11:22:33:44:55 DPDK_PORT_ID=0 ./client.sh
```

## Notes

- This implementation uses user-space UDP packet TX/RX through DPDK and a small custom RoCEv2-like payload header.
- Keep `udp port` consistent between client and server (default `4791`).
