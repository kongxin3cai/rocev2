/*
 * RDMA file receiver (server).
 *
 * RoCEv2/RXE with stable CM flow (RDMA_PS_TCP, CM port 4791).
 *
 * Usage:
 *   rdma_file_server [bind_ip] [output_file] [port] [mtu]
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

#define RDMA_FILE_CM_DEFAULT_PORT 4791

#define FILE_BUF_SIZE_DEFAULT (1u << 20)

static void die(const char *msg)
{
	perror(msg);
	exit(1);
}

static void wait_cm_event_either(struct rdma_event_channel *ch,
				 enum rdma_cm_event_type want_a,
				 enum rdma_cm_event_type want_b)
{
	struct rdma_cm_event *ev;
	if (rdma_get_cm_event(ch, &ev))
		die("rdma_get_cm_event");
	if (ev->event != want_a && ev->event != want_b) {
		fprintf(stderr, "unexpected CM event %d (want %d or %d)\n",
			ev->event, want_a, want_b);
		exit(1);
	}
	if (rdma_ack_cm_event(ev))
		die("rdma_ack_cm_event");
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

static void post_ctrl_recv(struct ibv_qp *qp, struct ibv_mr *ctrl_mr, struct rdma_file_ctrl *ctrl)
{
	struct ibv_sge sge;
	struct ibv_recv_wr rr;
	struct ibv_recv_wr *bad = NULL;

	memset(&sge, 0, sizeof(sge));
	sge.addr = (uintptr_t)ctrl;
	sge.length = RDMA_FILE_CTRL_LEN;
	sge.lkey = ctrl_mr->lkey;

	memset(&rr, 0, sizeof(rr));
	rr.wr_id = 1;
	rr.sg_list = &sge;
	rr.num_sge = 1;

	if (ibv_post_recv(qp, &rr, &bad))
		die("ibv_post_recv");
}

static void poll_recv_wc(struct ibv_cq *cq)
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
	if (wc.opcode != IBV_WC_RECV) {
		fprintf(stderr, "unexpected WC opcode %d (want RECV)\n", wc.opcode);
		exit(1);
	}
}

int main(int argc, char **argv)
{
	const char *bind_host = (argc > 1) ? argv[1] : RDMA_DEFAULT_HOST;
	const char *out_path = (argc > 2) ? argv[2] : "data/server/received.bin";
	int port = (argc > 3) ? atoi(argv[3]) : RDMA_FILE_CM_DEFAULT_PORT;
	size_t mtu = (argc > 4) ? (size_t)strtoull(argv[4], NULL, 10) : FILE_BUF_SIZE_DEFAULT;
	FILE *out = NULL;

	struct sockaddr_in sin;
	struct rdma_event_channel *ec;
	struct rdma_cm_id *listen = NULL;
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

	if (mtu == 0 || mtu > UINT32_MAX) {
		fprintf(stderr, "invalid mtu: %zu (must be in 1..%u)\n", mtu, UINT32_MAX);
		return 1;
	}

	memset(&sin, 0, sizeof(sin));
	sin.sin_family = AF_INET;
	sin.sin_port = htons(port);
	if (inet_pton(AF_INET, bind_host, &sin.sin_addr) != 1) {
		fprintf(stderr, "bad bind address: %s\n", bind_host);
		return 1;
	}

	out = fopen(out_path, "wb");
	if (!out)
		die("fopen output");

	ec = rdma_create_event_channel();
	if (!ec)
		die("rdma_create_event_channel");
	if (rdma_create_id(ec, &listen, NULL, RDMA_PS_TCP))
		die("rdma_create_id");
	if (rdma_bind_addr(listen, (struct sockaddr *)&sin))
		die("rdma_bind_addr");
	if (rdma_listen(listen, 1))
		die("rdma_listen");

	printf("file server listening on %s:%d, output=%s\n", bind_host, port, out_path);

	{
		struct rdma_cm_event *ev;
		if (rdma_get_cm_event(ec, &ev))
			die("rdma_get_cm_event");
		if (ev->event != RDMA_CM_EVENT_CONNECT_REQUEST) {
			fprintf(stderr, "expected CONNECT_REQUEST, got %d\n", ev->event);
			exit(1);
		}
		conn = ev->id;
		if (rdma_ack_cm_event(ev))
			die("rdma_ack_cm_event");
	}

	buf = aligned_alloc(4096, mtu);
	if (!buf)
		die("aligned_alloc");
	memset(buf, 0, mtu);
	memset(&ctrl, 0, sizeof(ctrl));

	pd = ibv_alloc_pd(conn->verbs);
	if (!pd)
		die("ibv_alloc_pd");
	cq = ibv_create_cq(conn->verbs, 64, NULL, NULL, 0);
	if (!cq)
		die("ibv_create_cq");

	data_mr = ibv_reg_mr(pd, buf, mtu,
			     IBV_ACCESS_LOCAL_WRITE | IBV_ACCESS_REMOTE_WRITE);
	if (!data_mr)
		die("ibv_reg_mr data");
	ctrl_mr = ibv_reg_mr(pd, &ctrl, sizeof(ctrl), IBV_ACCESS_LOCAL_WRITE);
	if (!ctrl_mr)
		die("ibv_reg_mr ctrl");

	memset(&qp_attr, 0, sizeof(qp_attr));
	qp_attr.send_cq = cq;
	qp_attr.recv_cq = cq;
	qp_attr.cap.max_send_wr = 8;
	qp_attr.cap.max_recv_wr = 64;
	qp_attr.cap.max_send_sge = 1;
	qp_attr.cap.max_recv_sge = 1;
	qp_attr.qp_type = IBV_QPT_RC;
	qp_attr.sq_sig_all = 1;
	if (rdma_create_qp(conn, pd, &qp_attr))
		die("rdma_create_qp");
	qp = conn->qp;

	post_ctrl_recv(qp, ctrl_mr, &ctrl);

	memset(&priv, 0, sizeof(priv));
	priv.rkey = data_mr->rkey;
	priv.vaddr = (uint64_t)(uintptr_t)buf;
	priv.size = (uint32_t)mtu;

	memset(&cparam, 0, sizeof(cparam));
	cparam.private_data = &priv;
	cparam.private_data_len = RDMA_WRITE_PRIV_LEN;
	cparam.initiator_depth = 4;
	cparam.responder_resources = 4;
	cparam.retry_count = 7;
	cparam.rnr_retry_count = 7;
	cparam.qp_num = qp->qp_num;
	if (rdma_accept(conn, &cparam))
		die("rdma_accept");

	wait_cm_event(ec, RDMA_CM_EVENT_ESTABLISHED);

	for (;;) {
		poll_recv_wc(cq);

		if (ctrl.len > mtu) {
			fprintf(stderr, "chunk too large: %u > %zu\n", ctrl.len, mtu);
			exit(1);
		}
		if (ctrl.len > 0) {
			if (fwrite(buf, 1, ctrl.len, out) != ctrl.len)
				die("fwrite");
			total += ctrl.len;
		}

		if (ctrl.flags & RDMA_FILE_FLAG_EOF)
			break;

		post_ctrl_recv(qp, ctrl_mr, &ctrl);
	}

	fflush(out);
	printf("file receive done: %llu bytes\n", total);

	rdma_disconnect(conn);
	wait_cm_event_either(ec, RDMA_CM_EVENT_DISCONNECTED, RDMA_CM_EVENT_TIMEWAIT_EXIT);

	fclose(out);
	ibv_dereg_mr(ctrl_mr);
	ibv_dereg_mr(data_mr);
	ibv_destroy_qp(qp);
	ibv_destroy_cq(cq);
	ibv_dealloc_pd(pd);
	free(buf);
	rdma_destroy_id(conn);
	rdma_destroy_id(listen);
	rdma_destroy_event_channel(ec);
	return 0;
}
