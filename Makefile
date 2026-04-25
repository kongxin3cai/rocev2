CC ?= gcc
CFLAGS ?= -Wall -Wextra -O2 -g
LDFLAGS = -lrdmacm -libverbs

all: rdma_write_server rdma_write_client

rdma_write_server: server.c common.h rdma_write.h
	$(CC) $(CFLAGS) -o $@ server.c $(LDFLAGS)

rdma_write_client: client.c common.h rdma_write.h
	$(CC) $(CFLAGS) -o $@ client.c $(LDFLAGS)

clean:
	rm -f rdma_write_server rdma_write_client

.PHONY: all clean
