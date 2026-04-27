/*
 * RDMA flood client: send many RDMA Write operations in one connection.
 *
 * Usage:
 *   rdma_write_flood_client [server_ip] [port] [source_ip] [count] [delay_us]
 *
 * Example:
 *   rdma_write_flood_client 10.10.1.1 7471 10.10.1.2 10000 0
 */

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <infiniband/verbs.h>
#include <rdma/rdma_cma.h>

#include "common.h"
#include "rdma_write.h"

static void die(const char *msg)
{
	perror(msg);
	exit(1);
}

static void wait_cm_event(struct rdma_event_channel *ch, enum rdma_cm_event_type want)
{
	struct rdma_cm_event *ev;
	if (rdma_get_cm_event(ch, &ev))
		die("rdma_get_cm_event");
	if (ev->event != want) {
		fprintf(stderr, "unexpected CM event %d (want %d)\n", ev->event, want);
		exit(1);
	}
	if (rdma_ack_cm_event(ev))
		die("rdma_ack_cm_event");
}

static void wait_established_with_priv(struct rdma_event_channel *ch, struct rdma_write_priv *out)
{
	struct rdma_cm_event *ev;
	if (rdma_get_cm_event(ch, &ev))
		die("rdma_get_cm_event");
	if (ev->event != RDMA_CM_EVENT_ESTABLISHED) {
		fprintf(stderr, "unexpected CM event %d (want ESTABLISHED)\n", ev->event);
		exit(1);
	}
	if (!ev->param.conn.private_data ||
	    ev->param.conn.private_data_len < sizeof(struct rdma_write_priv)) {
		fprintf(stderr, "missing or short private data from server\n");
		exit(1);
	}
	memcpy(out, ev->param.conn.private_data, sizeof(struct rdma_write_priv));
	if (rdma_ack_cm_event(ev))
		die("rdma_ack_cm_event");
}

static void poll_one_wc(struct ibv_cq *cq, enum ibv_wc_opcode want_op)
{
	struct ibv_wc wc;
	int n;

	do {
		n = ibv_poll_cq(cq, 1, &wc);
		if (n < 0)
			die("ibv_poll_cq");
	} while (n == 0);

	if (wc.status != IBV_WC_SUCCESS) {
		fprintf(stderr, "WC error: status=%d vendor_err=%u\n", wc.status, wc.vendor_err);
		exit(1);
	}
	if (wc.opcode != want_op) {
		fprintf(stderr, "unexpected WC opcode %d (want %d)\n", wc.opcode, want_op);
		exit(1);
	}
}

int main(int argc, char **argv)
{
	const char *host = (argc > 1) ? argv[1] : RDMA_DEFAULT_HOST;
	int port = (argc > 2) ? atoi(argv[2]) : RDMA_CM_PORT;
	const char *src_host = (argc > 3) ? argv[3] : NULL;
	long count = (argc > 4) ? atol(argv[4]) : 10000;
	long delay_us = (argc > 5) ? atol(argv[5]) : 0;

	struct sockaddr_in sin;
	struct sockaddr_in src_sin;
	struct sockaddr *src_addr = NULL;
	struct rdma_event_channel *ec = NULL;
	struct rdma_cm_id *conn = NULL;
	struct ibv_pd *pd = NULL;
	struct ibv_cq *cq = NULL;
	struct ibv_mr *payload_mr = NULL;
	struct ibv_mr *ack_mr = NULL;
	struct ibv_qp_init_attr qp_attr;
	char *payload = NULL;
	uint8_t ack = 0x41;
	struct rdma_conn_param cparam;
	struct rdma_write_priv priv;
	struct ibv_send_wr wr;
	struct ibv_send_wr wr_ack;
	struct ibv_sge sge;
	struct ibv_sge sge_ack;
	struct ibv_send_wr *bad_wr;

	if (count < 1) {
		fprintf(stderr, "count must be >= 1\n");
		return 1;
	}
	if (delay_us < 0) {
		fprintf(stderr, "delay_us must be >= 0\n");
		return 1;
	}

	memset(&sin, 0, sizeof(sin));
	sin.sin_family = AF_INET;
	sin.sin_port = htons(port);
	if (inet_pton(AF_INET, host, &sin.sin_addr) != 1) {
		fprintf(stderr, "bad address: %s\n", host);
		return 1;
	}
	if (src_host) {
		memset(&src_sin, 0, sizeof(src_sin));
		src_sin.sin_family = AF_INET;
		src_sin.sin_port = 0;
		if (inet_pton(AF_INET, src_host, &src_sin.sin_addr) != 1) {
			fprintf(stderr, "bad source address: %s\n", src_host);
			return 1;
		}
		src_addr = (struct sockaddr *)&src_sin;
	}

	ec = rdma_create_event_channel();
	if (!ec)
		die("rdma_create_event_channel");

	if (rdma_create_id(ec, &conn, NULL, RDMA_PS_TCP))
		die("rdma_create_id");

	if (rdma_resolve_addr(conn, src_addr, (struct sockaddr *)&sin, 2000))
		die("rdma_resolve_addr");
	wait_cm_event(ec, RDMA_CM_EVENT_ADDR_RESOLVED);

	if (rdma_resolve_route(conn, 2000))
		die("rdma_resolve_route");
	wait_cm_event(ec, RDMA_CM_EVENT_ROUTE_RESOLVED);

	pd = ibv_alloc_pd(conn->verbs);
	if (!pd)
		die("ibv_alloc_pd");

	cq = ibv_create_cq(conn->verbs, 64, NULL, NULL, 0);
	if (!cq)
		die("ibv_create_cq");

	payload = aligned_alloc(4096, RDMA_BUF_SIZE);
	if (!payload)
		die("aligned_alloc");
	memset(payload, 0, RDMA_BUF_SIZE);

	payload_mr = ibv_reg_mr(pd, payload, RDMA_BUF_SIZE, IBV_ACCESS_LOCAL_WRITE);
	if (!payload_mr)
		die("ibv_reg_mr payload");

	ack_mr = ibv_reg_mr(pd, &ack, sizeof(ack), IBV_ACCESS_LOCAL_WRITE);
	if (!ack_mr)
		die("ibv_reg_mr ack");

	memset(&qp_attr, 0, sizeof(qp_attr));
	qp_attr.send_cq = cq;
	qp_attr.recv_cq = cq;
	qp_attr.cap.max_send_wr = 64;
	qp_attr.cap.max_recv_wr = 8;
	qp_attr.cap.max_send_sge = 1;
	qp_attr.cap.max_recv_sge = 1;
	qp_attr.qp_type = IBV_QPT_RC;
	qp_attr.sq_sig_all = 1;

	if (rdma_create_qp(conn, pd, &qp_attr))
		die("rdma_create_qp");

	memset(&cparam, 0, sizeof(cparam));
	cparam.initiator_depth = 4;
	cparam.responder_resources = 4;
	cparam.retry_count = 7;
	cparam.rnr_retry_count = 7;

	if (rdma_connect(conn, &cparam))
		die("rdma_connect");

	wait_established_with_priv(ec, &priv);

	printf("flood start: count=%ld delay_us=%ld remote=0x%lx rkey=0x%x\n",
	       count, delay_us, (unsigned long)priv.vaddr, priv.rkey);

	memset(&wr, 0, sizeof(wr));
	wr.wr_id = 2;
	wr.opcode = IBV_WR_RDMA_WRITE;
	wr.sg_list = &sge;
	wr.num_sge = 1;
	wr.send_flags = IBV_SEND_SIGNALED;
	wr.wr.rdma.remote_addr = priv.vaddr;
	wr.wr.rdma.rkey = priv.rkey;
	wr.next = NULL;

	sge.addr = (uintptr_t)payload;
	sge.lkey = payload_mr->lkey;

	for (long i = 0; i < count; i++) {
		int len = snprintf(payload, RDMA_BUF_SIZE, "RDMA flood seq=%ld\n", i);
		if (len < 0 || len >= RDMA_BUF_SIZE)
			die("snprintf");
		sge.length = (uint32_t)len + 1;

		if (ibv_post_send(conn->qp, &wr, &bad_wr))
			die("ibv_post_send RDMA_WRITE");
		poll_one_wc(cq, IBV_WC_RDMA_WRITE);

		if (delay_us > 0)
			usleep((useconds_t)delay_us);
	}

	memset(&wr_ack, 0, sizeof(wr_ack));
	wr_ack.wr_id = 3;
	wr_ack.opcode = IBV_WR_SEND;
	wr_ack.sg_list = &sge_ack;
	wr_ack.num_sge = 1;
	wr_ack.send_flags = IBV_SEND_SIGNALED;
	wr_ack.next = NULL;

	sge_ack.addr = (uintptr_t)&ack;
	sge_ack.length = RDMA_ACK_LEN;
	sge_ack.lkey = ack_mr->lkey;

	if (ibv_post_send(conn->qp, &wr_ack, &bad_wr))
		die("ibv_post_send SEND");
	poll_one_wc(cq, IBV_WC_SEND);

	printf("flood done: %ld writes sent.\n", count);

	rdma_disconnect(conn);
	wait_cm_event(ec, RDMA_CM_EVENT_DISCONNECTED);

	ibv_dereg_mr(ack_mr);
	ibv_dereg_mr(payload_mr);
	ibv_destroy_qp(conn->qp);
	ibv_destroy_cq(cq);
	ibv_dealloc_pd(pd);
	free(payload);
	rdma_destroy_id(conn);
	rdma_destroy_event_channel(ec);
	return 0;
}
