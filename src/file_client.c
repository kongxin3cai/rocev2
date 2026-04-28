/*
 * RDMA file sender (client).
 *
 * RoCEv2/RXE file sender with stable CM flow (RDMA_PS_TCP, CM port 4791).
 *
 * Usage:
 *   rdma_file_client [server_ip] [input_file] [port] [source_ip] [bandwidth_mbps] [qp_count]
 */

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <infiniband/verbs.h>
#include <rdma/rdma_cma.h>

#include "common.h"
#include "rdma_write.h"

#define RDMA_FILE_CM_DEFAULT_PORT 4791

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

static void wait_established_with_priv(struct rdma_event_channel *ch, struct rdma_cm_id *conn,
				       struct rdma_write_priv *out)
{
	struct rdma_cm_event *ev;
	if (rdma_get_cm_event(ch, &ev))
		die("rdma_get_cm_event");
	if (ev->event == RDMA_CM_EVENT_CONNECT_RESPONSE) {
		if (!ev->param.conn.private_data ||
		    ev->param.conn.private_data_len < sizeof(struct rdma_write_priv)) {
			fprintf(stderr, "missing or short private data from CONNECT_RESPONSE\n");
			exit(1);
		}
		memcpy(out, ev->param.conn.private_data, sizeof(struct rdma_write_priv));
		if (rdma_ack_cm_event(ev))
			die("rdma_ack_cm_event");
		if (rdma_establish(conn))
			die("rdma_establish");
		wait_cm_event(ch, RDMA_CM_EVENT_ESTABLISHED);
		return;
	}
	if (ev->event == RDMA_CM_EVENT_ESTABLISHED) {
		if (!ev->param.conn.private_data ||
		    ev->param.conn.private_data_len < sizeof(struct rdma_write_priv)) {
			fprintf(stderr, "missing or short private data from ESTABLISHED\n");
			exit(1);
		}
		memcpy(out, ev->param.conn.private_data, sizeof(struct rdma_write_priv));
		if (rdma_ack_cm_event(ev))
			die("rdma_ack_cm_event");
		return;
	}
	fprintf(stderr, "unexpected CM event %d (want CONNECT_RESPONSE/ESTABLISHED)\n", ev->event);
	exit(1);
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
	const char *in_path = (argc > 2) ? argv[2] : "data/client/input.bin";
	int port = (argc > 3) ? atoi(argv[3]) : RDMA_FILE_CM_DEFAULT_PORT;
	const char *src_host = (argc > 4) ? argv[4] : NULL;
	double bandwidth_mbps = (argc > 5) ? atof(argv[5]) : 0.0;
	int qp_count = (argc > 6) ? atoi(argv[6]) : 1;
	FILE *in = NULL;

	struct sockaddr_in sin;
	struct sockaddr_in src_sin;
	struct sockaddr *src_addr = NULL;
	struct rdma_event_channel *ec = NULL;
	struct rdma_cm_id *conn = NULL;
	struct ibv_qp *qp = NULL;
	struct ibv_pd *pd = NULL;
	struct ibv_cq *cq = NULL;
	struct ibv_mr *data_mr = NULL;
	struct ibv_mr *ctrl_mr = NULL;
	struct ibv_qp_init_attr qp_attr;
	struct rdma_conn_param cparam;
	struct rdma_write_priv priv;
	struct rdma_file_ctrl ctrl;
	char *buf = NULL;
	unsigned long long total = 0;

	struct ibv_send_wr wr;
	struct ibv_send_wr wr_ctrl;
	struct ibv_sge sge;
	struct ibv_sge sge_ctrl;
	struct ibv_send_wr *bad_wr = NULL;
	struct timespec t0;
	double target_bytes_per_sec = 0.0;

	if (qp_count < 1) {
		fprintf(stderr, "invalid qp_count: %d\n", qp_count);
		return 1;
	}
	if (qp_count != 1) {
		fprintf(stderr, "qp_count=%d is not supported yet, only qp_count=1 is supported\n",
			qp_count);
		return 1;
	}
	if (bandwidth_mbps < 0.0) {
		fprintf(stderr, "invalid bandwidth_mbps: %.3f\n", bandwidth_mbps);
		return 1;
	}
	if (bandwidth_mbps > 0.0)
		target_bytes_per_sec = bandwidth_mbps * 1000.0 * 1000.0 / 8.0;

	in = fopen(in_path, "rb");
	if (!in)
		die("fopen input");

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
	qp = conn->qp;

	memset(&cparam, 0, sizeof(cparam));
	cparam.initiator_depth = 4;
	cparam.responder_resources = 4;
	cparam.retry_count = 7;
	cparam.rnr_retry_count = 7;
	if (rdma_connect(conn, &cparam))
		die("rdma_connect");

	wait_established_with_priv(ec, conn, &priv);

	buf = aligned_alloc(4096, priv.size);
	if (!buf)
		die("aligned_alloc");
	memset(buf, 0, priv.size);
	memset(&ctrl, 0, sizeof(ctrl));

	data_mr = ibv_reg_mr(pd, buf, priv.size, IBV_ACCESS_LOCAL_WRITE);
	if (!data_mr)
		die("ibv_reg_mr data");
	ctrl_mr = ibv_reg_mr(pd, &ctrl, sizeof(ctrl), IBV_ACCESS_LOCAL_WRITE);
	if (!ctrl_mr)
		die("ibv_reg_mr ctrl");

	memset(&wr, 0, sizeof(wr));
	wr.wr_id = 2;
	wr.opcode = IBV_WR_RDMA_WRITE;
	wr.sg_list = &sge;
	wr.num_sge = 1;
	wr.send_flags = IBV_SEND_SIGNALED;
	wr.wr.rdma.remote_addr = priv.vaddr;
	wr.wr.rdma.rkey = priv.rkey;

	memset(&sge, 0, sizeof(sge));
	sge.addr = (uintptr_t)buf;
	sge.lkey = data_mr->lkey;

	memset(&wr_ctrl, 0, sizeof(wr_ctrl));
	wr_ctrl.wr_id = 3;
	wr_ctrl.opcode = IBV_WR_SEND;
	wr_ctrl.sg_list = &sge_ctrl;
	wr_ctrl.num_sge = 1;
	wr_ctrl.send_flags = IBV_SEND_SIGNALED;

	memset(&sge_ctrl, 0, sizeof(sge_ctrl));
	sge_ctrl.addr = (uintptr_t)&ctrl;
	sge_ctrl.length = RDMA_FILE_CTRL_LEN;
	sge_ctrl.lkey = ctrl_mr->lkey;

	printf("file send start: file=%s chunk_size=%u remote=0x%lx\n",
	       in_path, priv.size, (unsigned long)priv.vaddr);
	if (target_bytes_per_sec > 0.0)
		printf("bandwidth limit enabled: %.3f Mbps\n", bandwidth_mbps);
	clock_gettime(CLOCK_MONOTONIC, &t0);

	for (;;) {
		size_t n = fread(buf, 1, priv.size, in);
		if (n > 0) {
			sge.length = (uint32_t)n;
			if (ibv_post_send(qp, &wr, &bad_wr))
				die("ibv_post_send RDMA_WRITE");
			poll_one_wc(cq, IBV_WC_RDMA_WRITE);
			total += n;
		}

		ctrl.len = (uint32_t)n;
		ctrl.flags = 0;
		if (n == 0) {
			if (!feof(in))
				die("fread");
			ctrl.flags |= RDMA_FILE_FLAG_EOF;
		} else if (n < priv.size && feof(in)) {
			ctrl.flags |= RDMA_FILE_FLAG_EOF;
		}

		if (ibv_post_send(qp, &wr_ctrl, &bad_wr))
			die("ibv_post_send SEND");
		poll_one_wc(cq, IBV_WC_SEND);

		if (ctrl.flags & RDMA_FILE_FLAG_EOF)
			break;

		if (target_bytes_per_sec > 0.0) {
			struct timespec now;
			double elapsed_sec;
			double target_sec;
			double sleep_sec;
			struct timespec ts_sleep;

			clock_gettime(CLOCK_MONOTONIC, &now);
			elapsed_sec = (double)(now.tv_sec - t0.tv_sec) +
				      (double)(now.tv_nsec - t0.tv_nsec) / 1000000000.0;
			target_sec = (double)total / target_bytes_per_sec;
			sleep_sec = target_sec - elapsed_sec;
			if (sleep_sec > 0.0) {
				ts_sleep.tv_sec = (time_t)sleep_sec;
				ts_sleep.tv_nsec =
					(long)((sleep_sec - (double)ts_sleep.tv_sec) * 1000000000.0);
				nanosleep(&ts_sleep, NULL);
			}
		}
	}

	printf("file send done: %llu bytes\n", total);

	rdma_disconnect(conn);
	wait_cm_event(ec, RDMA_CM_EVENT_DISCONNECTED);

	fclose(in);
	ibv_dereg_mr(ctrl_mr);
	ibv_dereg_mr(data_mr);
	ibv_destroy_qp(qp);
	ibv_destroy_cq(cq);
	ibv_dealloc_pd(pd);
	free(buf);
	rdma_destroy_id(conn);
	rdma_destroy_event_channel(ec);
	return 0;
}
