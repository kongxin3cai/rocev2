#include "common.h"

/*
 * Template client with the same CLI contract as the DPDK implementation.
 * Replace socket IO with your DPDK + software RoCE data path later.
 * This template uses UDP to align with RoCEv2 traffic shape.
 *
 * Usage:
 *   dpdk_roce_file_client <server_ip> <input_file> <port> <source_ip> [-- <dpdk eal args>]
 */
int main(int argc, char **argv)
{
	const char *server_ip;
	const char *in_path;
	int port;
	const char *source_ip;
	FILE *in;
	int sock = -1;
	struct sockaddr_in dst;
	struct sockaddr_in src;
	char *buf = NULL;
	unsigned long long total = 0;

	if (argc < 5) {
		fprintf(stderr, "usage: %s <server_ip> <input_file> <port> <source_ip> [-- <dpdk eal args>]\n", argv[0]);
		return 1;
	}

	server_ip = argv[1];
	in_path = argv[2];
	port = atoi(argv[3]);
	source_ip = argv[4];
	if (port <= 0 || port > 65535) {
		fprintf(stderr, "invalid port: %s\n", argv[3]);
		return 1;
	}

	in = fopen(in_path, "rb");
	if (!in)
		die("fopen input");

	sock = socket(AF_INET, SOCK_DGRAM, 0);
	if (sock < 0)
		die("socket");

	memset(&src, 0, sizeof(src));
	src.sin_family = AF_INET;
	src.sin_port = 0;
	if (inet_pton(AF_INET, source_ip, &src.sin_addr) != 1) {
		fprintf(stderr, "bad source ip: %s\n", source_ip);
		return 1;
	}
	if (bind(sock, (struct sockaddr *)&src, sizeof(src)) < 0)
		die("bind source");

	memset(&dst, 0, sizeof(dst));
	dst.sin_family = AF_INET;
	dst.sin_port = htons((uint16_t)port);
	if (inet_pton(AF_INET, server_ip, &dst.sin_addr) != 1) {
		fprintf(stderr, "bad server ip: %s\n", server_ip);
		return 1;
	}

	buf = malloc(DPDK_TEMPLATE_CHUNK_SIZE);
	if (!buf)
		die("malloc");

	printf("[template] client send start: file=%s dst=%s:%d src=%s\n",
	       in_path, server_ip, port, source_ip);
	fflush(stdout);

	for (;;) {
		size_t n = fread(buf, 1, DPDK_TEMPLATE_CHUNK_SIZE, in);
		uint32_t net_len;

		if (n == 0) {
			if (!feof(in))
				die("fread");
			net_len = htonl(0);
			if (sendto(sock, &net_len, sizeof(net_len), 0, (struct sockaddr *)&dst, sizeof(dst)) < 0)
				die("send eof frame");
			break;
		}

		net_len = htonl((uint32_t)n);
		if (sendto(sock, &net_len, sizeof(net_len), 0, (struct sockaddr *)&dst, sizeof(dst)) < 0)
			die("send frame len");
		if (sendto(sock, buf, n, 0, (struct sockaddr *)&dst, sizeof(dst)) < 0)
			die("send payload");
		total += n;
	}

	printf("[template] client send done: %llu bytes\n", total);

	free(buf);
	close(sock);
	fclose(in);
	return 0;
}
