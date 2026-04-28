#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <rte_byteorder.h>
#include <rte_cycles.h>
#include <rte_eal.h>
#include <rte_ether.h>
#include <rte_ethdev.h>
#include <rte_ip.h>
#include <rte_mbuf.h>
#include <rte_udp.h>

#include "common.h"
#include "roce_proto.h"

#define ROCEV2_CHUNK_SIZE 1400
#define ROCEV2_WINDOW_SIZE 64
#define ROCEV2_RTO_US 2000

struct tx_slot {
	uint32_t seq;
	uint16_t len;
	uint16_t flags;
	uint8_t data[ROCEV2_CHUNK_SIZE];
	uint64_t last_tx_cycles;
	int in_use;
};

static void die(const char *msg)
{
	perror(msg);
	exit(1);
}

static int parse_mac(const char *s, struct rte_ether_addr *addr)
{
	unsigned int b[6];
	if (sscanf(s, "%x:%x:%x:%x:%x:%x", &b[0], &b[1], &b[2], &b[3], &b[4], &b[5]) != 6)
		return -1;
	for (int i = 0; i < 6; i++)
		addr->addr_bytes[i] = (uint8_t)b[i];
	return 0;
}

static int port_init(uint16_t port, struct rte_mempool *mp)
{
	struct rte_eth_conf conf;
	struct rte_eth_rxconf rxq_conf;
	struct rte_eth_txconf txq_conf;
	int ret;

	memset(&conf, 0, sizeof(conf));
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

static int send_slot_once(uint16_t port_id, struct rte_mempool *mp,
			  const struct rte_ether_addr *src_mac, const struct rte_ether_addr *dst_mac,
			  struct in_addr src_ip, struct in_addr dst_ip, uint16_t udp_port,
			  const struct tx_slot *slot)
{
	struct rte_mbuf *m;
	struct rte_ether_hdr *eth;
	struct rte_ipv4_hdr *ip;
	struct rte_udp_hdr *udp;
	struct rocev2_dpdk_hdr *hdr;
	uint16_t pkt_len;
	uint16_t sent = 0;
	char *pkt;

	m = rte_pktmbuf_alloc(mp);
	if (!m)
		return 0;
	pkt_len = sizeof(*eth) + sizeof(*ip) + sizeof(*udp) + sizeof(*hdr) + slot->len;
	pkt = rte_pktmbuf_append(m, pkt_len);
	if (!pkt) {
		rte_pktmbuf_free(m);
		return 0;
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
	ip->total_length = rte_cpu_to_be_16(sizeof(*ip) + sizeof(*udp) + sizeof(*hdr) + slot->len);
	ip->src_addr = src_ip.s_addr;
	ip->dst_addr = dst_ip.s_addr;
	ip->hdr_checksum = rte_ipv4_cksum(ip);

	udp = (struct rte_udp_hdr *)(ip + 1);
	udp->src_port = rte_cpu_to_be_16(udp_port);
	udp->dst_port = rte_cpu_to_be_16(udp_port);
	udp->dgram_len = rte_cpu_to_be_16(sizeof(*udp) + sizeof(*hdr) + slot->len);

	hdr = (struct rocev2_dpdk_hdr *)(udp + 1);
	hdr->magic = rte_cpu_to_be_32(ROCEV2_DPDK_MAGIC);
	hdr->seq = rte_cpu_to_be_32(slot->seq);
	hdr->payload_len = rte_cpu_to_be_16(slot->len);
	hdr->flags = rte_cpu_to_be_16(slot->flags);
	if (slot->len > 0)
		memcpy(hdr + 1, slot->data, slot->len);

	udp->dgram_cksum = rte_ipv4_udptcp_cksum(ip, udp);
	for (int i = 0; i < 200 && sent == 0; i++) {
		sent = rte_eth_tx_burst(port_id, 0, &m, 1);
		if (sent == 0)
			rte_delay_us_sleep(20);
	}
	if (sent == 0) {
		rte_pktmbuf_free(m);
		return 0;
	}
	return 1;
}

static int recv_cum_ack(uint16_t port_id, uint16_t udp_port, struct in_addr src_ip,
			struct in_addr dst_ip, uint32_t *ack_seq)
{
	struct rte_mbuf *pkts[ROCEV2_DPDK_MAX_BURST];
	uint16_t n = rte_eth_rx_burst(port_id, 0, pkts, ROCEV2_DPDK_MAX_BURST);
	int got = 0;
	for (uint16_t i = 0; i < n; i++) {
		struct rte_mbuf *m = pkts[i];
		struct rte_ether_hdr *eth;
		struct rte_ipv4_hdr *ip;
		struct rte_udp_hdr *udp;
		struct rocev2_dpdk_hdr *hdr;
		if (rte_pktmbuf_pkt_len(m) < sizeof(*eth) + sizeof(*ip) + sizeof(*udp) + sizeof(*hdr)) {
			rte_pktmbuf_free(m);
			continue;
		}
		eth = rte_pktmbuf_mtod(m, struct rte_ether_hdr *);
		if (rte_be_to_cpu_16(eth->ether_type) != RTE_ETHER_TYPE_IPV4) {
			rte_pktmbuf_free(m);
			continue;
		}
		ip = (struct rte_ipv4_hdr *)(eth + 1);
		if (ip->next_proto_id != IPPROTO_UDP || ip->src_addr != dst_ip.s_addr || ip->dst_addr != src_ip.s_addr) {
			rte_pktmbuf_free(m);
			continue;
		}
		udp = (struct rte_udp_hdr *)(ip + 1);
		if (rte_be_to_cpu_16(udp->src_port) != udp_port || rte_be_to_cpu_16(udp->dst_port) != udp_port) {
			rte_pktmbuf_free(m);
			continue;
		}
		hdr = (struct rocev2_dpdk_hdr *)(udp + 1);
		if (rte_be_to_cpu_32(hdr->magic) == ROCEV2_DPDK_MAGIC &&
		    (rte_be_to_cpu_16(hdr->flags) & ROCEV2_DPDK_FLAG_ACK)) {
			*ack_seq = rte_be_to_cpu_32(hdr->seq);
			got = 1;
		}
		rte_pktmbuf_free(m);
	}
	return got;
}

int main(int argc, char **argv)
{
	const char *server_ip;
	const char *in_path;
	uint16_t udp_port;
	const char *client_ip;
	uint32_t bandwidth_mbps;
	(void)bandwidth_mbps;
	uint16_t port_id;
	const char *dst_mac_s;
	int eal_argc;
	int cargc;
	char **cargv;
	int app_start = -1;
	struct rte_mempool *mp;
	struct rte_ether_addr src_mac, dst_mac;
	struct in_addr src_ip, dst_ip;
	FILE *in;
	struct tx_slot window[ROCEV2_WINDOW_SIZE];
	uint32_t base_seq = 0;
	uint32_t next_seq = 0;
	int eof_queued = 0;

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

	server_ip = (cargc > 0) ? cargv[0] : NULL;
	in_path = (cargc > 1) ? cargv[1] : "data/client/input.bin";
	udp_port = (cargc > 2) ? (uint16_t)atoi(cargv[2]) : ROCEV2_DPDK_DEFAULT_PORT;
	client_ip = (cargc > 3) ? cargv[3] : NULL;
	bandwidth_mbps = (cargc > 4) ? (uint32_t)strtoul(cargv[4], NULL, 10) : 0;
	port_id = (uint16_t)((cargc > 5) ? atoi(cargv[5]) : 0);
	dst_mac_s = (cargc > 6) ? cargv[6] : NULL;

	if (!server_ip || !client_ip || !dst_mac_s) {
		fprintf(stderr, "usage: dpdk_file_client <server_ip> [input_file] [port] <client_ip> [bw] [port_id] <dst_mac>\n");
		return 1;
	}
	if (inet_pton(AF_INET, client_ip, &src_ip) != 1 || inet_pton(AF_INET, server_ip, &dst_ip) != 1) {
		fprintf(stderr, "invalid ip: server_ip='%s' client_ip='%s'\n", server_ip, client_ip);
		return 1;
	}
	if (parse_mac(dst_mac_s, &dst_mac) != 0) {
		fprintf(stderr, "invalid dst mac: %s\n", dst_mac_s);
		return 1;
	}

	if (rte_eth_dev_count_avail() == 0 || port_id >= rte_eth_dev_count_avail()) {
		fprintf(stderr, "invalid port_id=%u\n", port_id);
		return 1;
	}

	mp = rte_pktmbuf_pool_create("roce_cli_mp", ROCEV2_DPDK_NB_MBUF,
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
	rte_eth_macaddr_get(port_id, &src_mac);

	in = fopen(in_path, "rb");
	if (!in)
		die("fopen");
	printf("[dpdk-client] port=%u udp=%u input=%s dst_mac=%s\n", port_id, udp_port, in_path, dst_mac_s);
	memset(window, 0, sizeof(window));
	while (!eof_queued || base_seq < next_seq) {
		uint64_t now = rte_get_timer_cycles();
		uint64_t rto_cycles = (rte_get_timer_hz() / 1000000) * ROCEV2_RTO_US;

		while (!eof_queued && next_seq < base_seq + ROCEV2_WINDOW_SIZE) {
			struct tx_slot *slot = &window[next_seq % ROCEV2_WINDOW_SIZE];
			size_t n = fread(slot->data, 1, ROCEV2_CHUNK_SIZE, in);
			int eof = 0;
			if (n < ROCEV2_CHUNK_SIZE && feof(in))
				eof = 1;
			else if (n == 0) {
				if (feof(in))
					eof = 1;
				else
					die("fread");
			}
			slot->seq = next_seq;
			slot->len = (uint16_t)n;
			slot->flags = eof ? ROCEV2_DPDK_FLAG_EOF : 0;
			slot->in_use = 1;
			if (!send_slot_once(port_id, mp, &src_mac, &dst_mac, src_ip, dst_ip, udp_port, slot)) {
				fprintf(stderr, "send failed seq=%u\n", slot->seq);
				return 1;
			}
			slot->last_tx_cycles = now;
			next_seq++;
			if (eof)
				eof_queued = 1;
		}

		{
			uint32_t ack_seq = 0;
			if (recv_cum_ack(port_id, udp_port, src_ip, dst_ip, &ack_seq) && ack_seq >= base_seq) {
				while (base_seq <= ack_seq && base_seq < next_seq) {
					window[base_seq % ROCEV2_WINDOW_SIZE].in_use = 0;
					base_seq++;
				}
			}
		}

		now = rte_get_timer_cycles();
		for (uint32_t s = base_seq; s < next_seq; s++) {
			struct tx_slot *slot = &window[s % ROCEV2_WINDOW_SIZE];
			if (!slot->in_use)
				continue;
			if (now - slot->last_tx_cycles >= rto_cycles) {
				if (!send_slot_once(port_id, mp, &src_mac, &dst_mac, src_ip, dst_ip, udp_port, slot)) {
					fprintf(stderr, "retransmit failed seq=%u\n", slot->seq);
					return 1;
				}
				slot->last_tx_cycles = now;
			}
		}
		rte_delay_us_sleep(30);
	}

	fclose(in);
	rte_delay_us_sleep(100000);
	rte_eth_dev_stop(port_id);
	rte_eth_dev_close(port_id);
	printf("[dpdk-client] done\n");
	return 0;
}
