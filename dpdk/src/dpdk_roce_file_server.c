#include "common.h"

/*
 * Template server with the same CLI contract as the DPDK implementation.
 * Replace socket IO with your DPDK + software RoCE data path later.
 * This template uses UDP to align with RoCEv2 traffic shape.
 *
 * Usage:
 *   dpdk_roce_file_server <bind_ip> <output_file> <port> [-- <dpdk eal args>]
 */
int main(int argc, char **argv)
{
	const char *bind_ip;
	const char *out_path;
	int port;
	FILE *out;
	int sock = -1;
	struct sockaddr_in sin;
	char *buf = NULL;
	unsigned long long total = 0;

	if (argc < 4) {
		fprintf(stderr, "usage: %s <bind_ip> <output_file> <port> [-- <dpdk eal args>]\n", argv[0]);
		return 1;
	}

	bind_ip = argv[1];
	out_path = argv[2];
	port = atoi(argv[3]);
	if (port <= 0 || port > 65535) {
		fprintf(stderr, "invalid port: %s\n", argv[3]);
		return 1;
	}

	out = fopen(out_path, "wb");
	if (!out)
		die("fopen output");

	sock = socket(AF_INET, SOCK_DGRAM, 0);
	if (sock < 0)
		die("socket");

	{
		int one = 1;
		if (setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one)) < 0)
			die("setsockopt SO_REUSEADDR");
	}

	memset(&sin, 0, sizeof(sin));
	sin.sin_family = AF_INET;
	sin.sin_port = htons((uint16_t)port);
	if (inet_pton(AF_INET, bind_ip, &sin.sin_addr) != 1) {
		fprintf(stderr, "bad bind ip: %s\n", bind_ip);
		return 1;
	}

	if (bind(sock, (struct sockaddr *)&sin, sizeof(sin)) < 0)
		die("bind");

	printf("[template] server listening (udp) %s:%d output=%s\n", bind_ip, port, out_path);
	fflush(stdout);

	buf = malloc(DPDK_TEMPLATE_CHUNK_SIZE);
	if (!buf)
		die("malloc");

	for (;;) {
		uint32_t net_len = 0;
		uint32_t len = 0;
		ssize_t rr = recvfrom(sock, &net_len, sizeof(net_len), 0, NULL, NULL);
		if (rr < 0)
			die("recv frame len");
		if (rr != (ssize_t)sizeof(net_len)) {
			fprintf(stderr, "invalid frame len datagram size: %zd\n", rr);
			return 1;
		}

		len = ntohl(net_len);
		if (len == 0)
			break;
		if (len > DPDK_TEMPLATE_CHUNK_SIZE) {
			fprintf(stderr, "chunk too large: %u > %u\n", len, DPDK_TEMPLATE_CHUNK_SIZE);
			return 1;
		}
		rr = recvfrom(sock, buf, len, 0, NULL, NULL);
		if (rr < 0)
			die("recv payload");
		if (rr != (ssize_t)len) {
			fprintf(stderr, "payload size mismatch: expect %u got %zd\n", len, rr);
			return 1;
		}
		if (fwrite(buf, 1, len, out) != len)
			die("fwrite");
		total += len;
	}

	fflush(out);
	printf("[template] receive done: %llu bytes\n", total);

	free(buf);
	close(sock);
	fclose(out);
	return 0;
}
