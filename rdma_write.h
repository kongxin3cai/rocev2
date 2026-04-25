#ifndef RDMA_WRITE_H
#define RDMA_WRITE_H

#include <stdint.h>
#include <netinet/in.h>
#include <arpa/inet.h>

/* Default peer for client (link-local RXE over Ethernet) */
#define RDMA_DEFAULT_HOST "169.254.217.107"

/* Server passes remote write target metadata in accept private data */
struct rdma_write_priv {
	uint32_t rkey;
	uint64_t vaddr; /* remote buffer VA */
	uint32_t size;  /* bytes client may write */
} __attribute__((packed));

#define RDMA_WRITE_PRIV_LEN (sizeof(struct rdma_write_priv))

/* Client sends this after RDMA Write so server can sync (inbound write has no WC here) */
#define RDMA_ACK_LEN 1

#endif
