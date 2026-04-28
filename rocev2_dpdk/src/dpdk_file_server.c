#include <arpa/inet.h>
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <rte_byteorder.h>
#include <rte_eal.h>
#include <rte_ether.h>
#include <rte_ethdev.h>
#include <rte_ip.h>
#include <rte_mbuf.h>
#include <rte_udp.h>

#include "common.h"
#include "roce_proto.h"

static volatile sig_atomic_t g_stop = 0;

static void on_sigint(int sig)
{
	(void)sig;
	g_stop = 1;
}

static void die(const char *msg)
{
	perror(msg);
	exit(1);
}

static int port_init(uint16_t port, struct rte_mempool *mp)
{
	struct rte_eth_conf conf;
	struct rte_eth_rxconf rxq_conf;
	struct rte_eth_txconf txq_conf;
	int ret;

	memset(&conf, 0, sizeof(conf));
	conf.rxmode.mq_mode = RTE_ETH_MQ_RX_NONE;
	conf.txmode.mq_mode = RTE_ETH_MQ_TX_NONE;

	ret = rte_eth_dev_configure(port, 1, 1, &conf);
	if (ret < 0)
		return ret;

	rxq_conf = (struct rte_eth_rxconf){0};
	ret = rte_eth_rx_queue_setup(port, 0, 1024, rte_eth_dev_socket_id(port), &rxq_conf, mp);
	if (ret < 0)
		return ret;

	txq_conf = (struct rte_eth_txconf){0};
	ret = rte_eth_tx_queue_setup(port, 0, 1024, rte_eth_dev_socket_id(port), &txq_conf);
	if (ret < 0)
		return ret;

	ret = rte_eth_dev_start(port);
	if (ret < 0)
		return ret;

	rte_eth_promiscuous_enable(port);
	return 0;
}

static void send_ack(uint16_t port_id, struct rte_mempool *mp,
		     const struct rte_ether_addr *dst_mac, const struct rte_ether_addr *src_mac,
		     uint32_t dst_ip, uint32_t src_ip, uint16_t udp_port, uint32_t seq, uint16_t flags)
{
	struct rte_mbuf *m = rte_pktmbuf_alloc(mp);
	struct rte_ether_hdr *eth;
	struct rte_ipv4_hdr *ip;
	struct rte_udp_hdr *udp;
	struct rocev2_dpdk_hdr *hdr;
	char *pkt;
	uint16_t sent = 0;
	uint16_t pkt_len = sizeof(*eth) + sizeof(*ip) + sizeof(*udp) + sizeof(*hdr);
	if (!m)
		return;
	pkt = rte_pktmbuf_append(m, pkt_len);
	if (!pkt) {
		rte_pktmbuf_free(m);
		return;
	}
	eth = (struct rte_ether_hdr *)pkt;
	rte_ether_addr_copy(dst_mac, &eth->dst_addr);
	rte_ether_addr_copy(src_mac, &eth->src_addr);
	eth->ether_type = rte_cpu_to_be_16(RTE_ETHER_TYPE_IPV4);
	ip = (struct rte_ipv4_hdr *)(eth + 1);
	memset(ip, 0, sizeof(*ip));
	ip->version_ihl = RTE_IPV4_VHL_DEF;
	ip->time_to_live = 64;
	ip->next_proto_id = IPPROTO_UDP;
	ip->total_length = rte_cpu_to_be_16(sizeof(*ip) + sizeof(*udp) + sizeof(*hdr));
	ip->src_addr = src_ip;
	ip->dst_addr = dst_ip;
	ip->hdr_checksum = rte_ipv4_cksum(ip);
	udp = (struct rte_udp_hdr *)(ip + 1);
	udp->src_port = rte_cpu_to_be_16(udp_port);
	udp->dst_port = rte_cpu_to_be_16(udp_port);
	udp->dgram_len = rte_cpu_to_be_16(sizeof(*udp) + sizeof(*hdr));
	hdr = (struct rocev2_dpdk_hdr *)(udp + 1);
	hdr->magic = rte_cpu_to_be_32(ROCEV2_DPDK_MAGIC);
	hdr->seq = rte_cpu_to_be_32(seq);
	hdr->payload_len = 0;
	hdr->flags = rte_cpu_to_be_16(ROCEV2_DPDK_FLAG_ACK | flags);
	udp->dgram_cksum = rte_ipv4_udptcp_cksum(ip, udp);
	for (int i = 0; i < 200 && sent == 0; i++) {
		sent = rte_eth_tx_burst(port_id, 0, &m, 1);
		if (sent == 0)
			rte_delay_us_sleep(50);
	}
	if (sent == 0)
		rte_pktmbuf_free(m);
}

int main(int argc, char **argv)
{
	const char *bind_ip;
	const char *out_path;
	uint16_t udp_port;
	uint32_t mtu;
	uint16_t port_id;
	int eal_argc;
	int cargc;
	char **cargv;
	int app_start = -1;
	struct rte_mempool *mp;
	FILE *out;
	struct in_addr bind_addr;
	uint32_t total = 0;
	uint32_t expected_seq = 0;
	uint32_t idle_loops = 0;

	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "--") == 0) {
			app_start = i + 1;
			break;
		}
	}

	eal_argc = rte_eal_init(argc, argv);
	if (eal_argc < 0) {
		fprintf(stderr, "rte_eal_init failed\n");
		return 1;
	}
	if (app_start > 0 && app_start <= argc) {
		cargc = argc - app_start;
		cargv = &argv[app_start];
	} else {
		cargc = argc - eal_argc;
		cargv = &argv[eal_argc];
		if (cargc > 0 && strcmp(cargv[0], "--") == 0) {
			cargv++;
			cargc--;
		}
	}

	bind_ip = (cargc > 0) ? cargv[0] : "0.0.0.0";
	out_path = (cargc > 1) ? cargv[1] : "data/server/received.bin";
	udp_port = (cargc > 2) ? (uint16_t)atoi(cargv[2]) : ROCEV2_DPDK_DEFAULT_PORT;
	mtu = (cargc > 3) ? (uint32_t)strtoul(cargv[3], NULL, 10) : 1500;
	port_id = (uint16_t)((cargc > 4) ? atoi(cargv[4]) : 0);

	(void)mtu;
	if (inet_pton(AF_INET, bind_ip, &bind_addr) != 1) {
		fprintf(stderr, "invalid bind_ip: %s\n", bind_ip);
		return 1;
	}

	if (rte_eth_dev_count_avail() == 0) {
		fprintf(stderr, "no DPDK ethernet devices available\n");
		return 1;
	}
	if (port_id >= rte_eth_dev_count_avail()) {
		fprintf(stderr, "invalid port id %u\n", port_id);
		return 1;
	}

	mp = rte_pktmbuf_pool_create("roce_svr_mp", ROCEV2_DPDK_NB_MBUF,
				     ROCEV2_DPDK_MEMPOOL_CACHE, 0, RTE_MBUF_DEFAULT_BUF_SIZE,
				     rte_socket_id());
	if (!mp) {
		fprintf(stderr, "mempool create failed\n");
		return 1;
	}
	if (port_init(port_id, mp) < 0) {
		fprintf(stderr, "port init failed\n");
		return 1;
	}

	out = fopen(out_path, "wb");
	if (!out)
		die("fopen");

	signal(SIGINT, on_sigint);
	signal(SIGTERM, on_sigint);

	printf("[dpdk-server] port=%u udp=%u output=%s\n", port_id, udp_port, out_path);

	while (!g_stop) {
		struct rte_mbuf *pkts[ROCEV2_DPDK_MAX_BURST];
		uint16_t n = rte_eth_rx_burst(port_id, 0, pkts, ROCEV2_DPDK_MAX_BURST);
		uint16_t i;
		if (n == 0) {
			idle_loops++;
			if (idle_loops > 50000) /* ~5s with 100us sleep */
				break;
			rte_delay_us_sleep(100);
			continue;
		}
		idle_loops = 0;

		for (i = 0; i < n; i++) {
			struct rte_mbuf *m = pkts[i];
			struct rte_ether_hdr *eth;
			struct rte_ether_addr src_mac;
			struct rte_ether_addr dst_mac;
			struct rte_ipv4_hdr *ip;
			struct rte_udp_hdr *udp;
			struct rocev2_dpdk_hdr *hdr;
			uint8_t *payload;
			uint16_t payload_len;
			uint32_t seq;

			if (rte_pktmbuf_pkt_len(m) < sizeof(*eth) + sizeof(*ip) + sizeof(*udp) + sizeof(*hdr)) {
				rte_pktmbuf_free(m);
				continue;
			}
			eth = rte_pktmbuf_mtod(m, struct rte_ether_hdr *);
			rte_ether_addr_copy(&eth->src_addr, &src_mac);
			rte_ether_addr_copy(&eth->dst_addr, &dst_mac);
			if (rte_be_to_cpu_16(eth->ether_type) != RTE_ETHER_TYPE_IPV4) {
				rte_pktmbuf_free(m);
				continue;
			}
			ip = (struct rte_ipv4_hdr *)(eth + 1);
			if (ip->next_proto_id != IPPROTO_UDP ||
			    ip->dst_addr != bind_addr.s_addr) {
				rte_pktmbuf_free(m);
				continue;
			}
			udp = (struct rte_udp_hdr *)(ip + 1);
			if (rte_be_to_cpu_16(udp->dst_port) != udp_port) {
				rte_pktmbuf_free(m);
				continue;
			}
			hdr = (struct rocev2_dpdk_hdr *)(udp + 1);
			if (rte_be_to_cpu_32(hdr->magic) != ROCEV2_DPDK_MAGIC) {
				rte_pktmbuf_free(m);
				continue;
			}
			seq = rte_be_to_cpu_32(hdr->seq);
			if (seq < expected_seq) {
				send_ack(port_id, mp, &src_mac, &dst_mac, ip->src_addr, ip->dst_addr, udp_port, expected_seq - 1,
					 (rte_be_to_cpu_16(hdr->flags) & ROCEV2_DPDK_FLAG_EOF) ? ROCEV2_DPDK_FLAG_EOF : 0);
				rte_pktmbuf_free(m);
				continue;
			}
			if (seq > expected_seq) {
				if (expected_seq > 0) {
					send_ack(port_id, mp, &src_mac, &dst_mac, ip->src_addr, ip->dst_addr, udp_port, expected_seq - 1, 0);
				}
				rte_pktmbuf_free(m);
				continue;
			}
			payload = (uint8_t *)(hdr + 1);
			payload_len = rte_be_to_cpu_16(hdr->payload_len);
			if (payload_len > 0) {
				fwrite(payload, 1, payload_len, out);
				total += payload_len;
			}
			expected_seq++;
			send_ack(port_id, mp, &src_mac, &dst_mac, ip->src_addr, ip->dst_addr, udp_port, expected_seq - 1,
				 (rte_be_to_cpu_16(hdr->flags) & ROCEV2_DPDK_FLAG_EOF) ? ROCEV2_DPDK_FLAG_EOF : 0);
			if (rte_be_to_cpu_16(hdr->flags) & ROCEV2_DPDK_FLAG_EOF)
				g_stop = 1;
			rte_pktmbuf_free(m);
		}
	}

	fflush(out);
	fclose(out);
	rte_eth_dev_stop(port_id);
	rte_eth_dev_close(port_id);
	printf("[dpdk-server] done, bytes=%" PRIu32 "\n", total);
	return 0;
}
