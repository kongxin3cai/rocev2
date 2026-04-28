#ifndef ROCEV2_DPDK_COMMON_H
#define ROCEV2_DPDK_COMMON_H

#include <stdint.h>

#define ROCEV2_DPDK_DEFAULT_PORT 4791
#define ROCEV2_DPDK_MAX_BURST 32
#define ROCEV2_DPDK_MEMPOOL_CACHE 256
#define ROCEV2_DPDK_NB_MBUF 8192

struct rocev2_dpdk_cfg {
	const char *server_ip;
	const char *client_ip;
	const char *out_file;
	const char *in_file;
	const char *dst_mac;
	uint16_t udp_port;
	uint32_t mtu;
	uint16_t port_id;
	uint32_t bandwidth_mbps;
};

#endif
