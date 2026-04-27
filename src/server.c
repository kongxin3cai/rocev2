/*
 * RXE / HW RDMA CM server: exposes a buffer for remote RDMA Write, then waits for client ACK.
 * Requires: rdma_rxe (or real RDMA NIC), libibverbs, librdmacm.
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
	const char *bind_host = (argc > 1) ? argv[1] : RDMA_DEFAULT_HOST;
	struct sockaddr_in sin;
	struct rdma_event_channel *ec;
	struct rdma_cm_id *listen = NULL;
	struct rdma_cm_id *conn = NULL;
	struct ibv_pd *pd = NULL;
	struct ibv_cq *cq = NULL;
	struct ibv_mr *mr = NULL;
	struct ibv_mr *ack_mr = NULL;
	struct ibv_qp_init_attr qp_attr;
	char *buf = NULL;
	struct ibv_recv_wr rr;
	struct ibv_sge rsge;
	struct rdma_conn_param cparam;
	struct rdma_write_priv priv;
	uint8_t ack;

	memset(&sin, 0, sizeof(sin));
	sin.sin_family = AF_INET;
	sin.sin_port = htons(RDMA_CM_PORT);
	if (inet_pton(AF_INET, bind_host, &sin.sin_addr) != 1) {
		fprintf(stderr, "bad bind address: %s\n", bind_host);
		return 1;
	}

	ec = rdma_create_event_channel();
	if (!ec)
		die("rdma_create_event_channel");

	if (rdma_create_id(ec, &listen, NULL, RDMA_PS_TCP))
		die("rdma_create_id");

	if (rdma_bind_addr(listen, (struct sockaddr *)&sin))
		die("rdma_bind_addr");

	if (rdma_listen(listen, 1))
		die("rdma_listen");

	printf("listening on %s:%d (RDMA Write server)\n", bind_host, RDMA_CM_PORT);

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

	buf = aligned_alloc(4096, RDMA_BUF_SIZE);
	if (!buf)
		die("aligned_alloc");
	memset(buf, 0, RDMA_BUF_SIZE);

	pd = ibv_alloc_pd(conn->verbs);
	if (!pd)
		die("ibv_alloc_pd");

	cq = ibv_create_cq(conn->verbs, 8, NULL, NULL, 0);
	if (!cq)
		die("ibv_create_cq");

	mr = ibv_reg_mr(pd, buf, RDMA_BUF_SIZE,
			 IBV_ACCESS_LOCAL_WRITE | IBV_ACCESS_REMOTE_WRITE);
	if (!mr)
		die("ibv_reg_mr");

	ack_mr = ibv_reg_mr(pd, &ack, sizeof(ack), IBV_ACCESS_LOCAL_WRITE);
	if (!ack_mr)
		die("ibv_reg_mr ack");

	memset(&qp_attr, 0, sizeof(qp_attr));
	qp_attr.qp_context = NULL;
	qp_attr.send_cq = cq;
	qp_attr.recv_cq = cq;
	qp_attr.srq = NULL;
	qp_attr.cap.max_send_wr = 4;
	qp_attr.cap.max_recv_wr = 4;
	qp_attr.cap.max_send_sge = 1;
	qp_attr.cap.max_recv_sge = 1;
	qp_attr.cap.max_inline_data = 0;
	qp_attr.qp_type = IBV_QPT_RC;
	qp_attr.sq_sig_all = 1;

	if (rdma_create_qp(conn, pd, &qp_attr))
		die("rdma_create_qp");

	rsge.addr = (uintptr_t)&ack;
	rsge.length = RDMA_ACK_LEN;
	rsge.lkey = ack_mr->lkey;

	memset(&rr, 0, sizeof(rr));
	rr.wr_id = 1;
	rr.sg_list = &rsge;
	rr.num_sge = 1;
	rr.next = NULL;

	{
		struct ibv_recv_wr *bad;
		if (ibv_post_recv(conn->qp, &rr, &bad))
			die("ibv_post_recv");
	}

	memset(&priv, 0, sizeof(priv));
	priv.rkey = mr->rkey;
	priv.vaddr = (uint64_t)(uintptr_t)buf;
	priv.size = RDMA_BUF_SIZE;

	memset(&cparam, 0, sizeof(cparam));
	cparam.private_data = &priv;
	cparam.private_data_len = RDMA_WRITE_PRIV_LEN;
	cparam.initiator_depth = 4;
	cparam.responder_resources = 4;
	cparam.retry_count = 7;
	cparam.rnr_retry_count = 7;

	if (rdma_accept(conn, &cparam))
		die("rdma_accept");

	wait_cm_event(ec, RDMA_CM_EVENT_ESTABLISHED);

	printf("connected; buffer rkey=0x%x va=%p -- waiting for RDMA Write + ACK...\n",
	       mr->rkey, (void *)buf);

	poll_one_wc(cq, IBV_WC_RECV);

	printf("got ACK; first %d bytes of buffer:\n", (int)strnlen(buf, RDMA_BUF_SIZE));
	fwrite(buf, 1, strnlen(buf, RDMA_BUF_SIZE), stdout);
	printf("\n");

	rdma_disconnect(conn);
	wait_cm_event_either(ec, RDMA_CM_EVENT_DISCONNECTED, RDMA_CM_EVENT_TIMEWAIT_EXIT);

	ibv_dereg_mr(ack_mr);
	ibv_dereg_mr(mr);
	ibv_destroy_qp(conn->qp);
	ibv_destroy_cq(cq);
	ibv_dealloc_pd(pd);
	free(buf);
	rdma_destroy_id(conn);
	rdma_destroy_id(listen);
	rdma_destroy_event_channel(ec);
	return 0;
}
