#ifndef RDMA_WRITE_H
#define RDMA_WRITE_H

#include <stdint.h>
#include <netinet/in.h>
#include <arpa/inet.h>

/* Default peer for single-host loopback testing */
#define RDMA_DEFAULT_HOST "127.0.0.1"

/* Server passes remote write target metadata in accept private data */
struct rdma_write_priv {
	uint32_t rkey;
	uint64_t vaddr; /* remote buffer VA */
	uint32_t size;  /* bytes client may write */
} __attribute__((packed));

#define RDMA_WRITE_PRIV_LEN (sizeof(struct rdma_write_priv))

/* Client sends this after RDMA Write so server can sync (inbound write has no WC here) */
#define RDMA_ACK_LEN 1

/* Control message for chunked file transfer over SEND. */
struct rdma_file_ctrl {
	uint32_t len;   /* bytes written by the latest RDMA Write */
	uint32_t flags; /* RDMA_FILE_FLAG_* */
} __attribute__((packed));

#define RDMA_FILE_CTRL_LEN (sizeof(struct rdma_file_ctrl))
#define RDMA_FILE_FLAG_EOF 0x1u

#endif
