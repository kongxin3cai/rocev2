#ifndef DPDK_SOFTROCE_COMMON_H
#define DPDK_SOFTROCE_COMMON_H

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>

#define DPDK_TEMPLATE_CHUNK_SIZE (1u << 20)

static inline void die(const char *msg)
{
	perror(msg);
	exit(1);
}

#endif
