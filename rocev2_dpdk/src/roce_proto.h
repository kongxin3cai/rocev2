#ifndef ROCEV2_DPDK_PROTO_H
#define ROCEV2_DPDK_PROTO_H

#include <stdint.h>

#define ROCEV2_DPDK_MAGIC 0x524f4345u /* "ROCE" */

struct __attribute__((packed)) rocev2_dpdk_hdr {
	uint32_t magic;
	uint32_t seq;
	uint16_t payload_len;
	uint16_t flags;
};

#define ROCEV2_DPDK_FLAG_EOF 0x1u
#define ROCEV2_DPDK_FLAG_ACK 0x2u

#endif
