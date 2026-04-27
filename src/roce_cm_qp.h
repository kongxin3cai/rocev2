/*
 * External RC QP setup for RoCEv2 + RXE: avoids rdma_create_qp(), which can hit
 * rxe_modify_qp EINVAL on some kernels when ucma drives QP state internally.
 * Same pattern as rdma-core rping -q (ibv_create_qp + rdma_init_qp_attr).
 */
#ifndef ROCE_CM_QP_H
#define ROCE_CM_QP_H

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <infiniband/verbs.h>
#include <rdma/rdma_cma.h>

/* Must match packed struct rdma_write_priv in rdma_write.h (rkey, vaddr, size). */
#define ROCE_CM_RDMA_WRITE_PRIV_LEN 16u

/*
 * rdma_connect / rdma_accept end with ucma_complete(), which may leave the next
 * CM event in id->event without acking. Waiting again on the channel deadlocks.
 */
/*
 * Server private data is delivered on the active side in CONNECT_RESPONSE
 * (not necessarily duplicated on ESTABLISHED). Pass out_priv != NULL to copy.
 */
static inline void roce_cm_ack_connect_response(struct rdma_cm_id *id, void *out_priv,
						size_t out_priv_len)
{
	struct rdma_cm_event *e;

	e = id->event;
	if (e)
		id->event = NULL;
	else if (rdma_get_cm_event(id->channel, &e)) {
		perror("rdma_get_cm_event");
		exit(1);
	}
	if (e->event != RDMA_CM_EVENT_CONNECT_RESPONSE) {
		fprintf(stderr, "unexpected CM event %d (want CONNECT_RESPONSE)\n", e->event);
		exit(1);
	}
	if (e->status) {
		fprintf(stderr, "CONNECT_RESPONSE status %d\n", e->status);
		exit(1);
	}
	if (out_priv) {
		if (!e->param.conn.private_data ||
		    e->param.conn.private_data_len < ROCE_CM_RDMA_WRITE_PRIV_LEN ||
		    out_priv_len < ROCE_CM_RDMA_WRITE_PRIV_LEN) {
			fprintf(stderr,
				"missing or short private data in CONNECT_RESPONSE (got len %u)\n",
				e->param.conn.private_data_len);
			exit(1);
		}
		memcpy(out_priv, e->param.conn.private_data, ROCE_CM_RDMA_WRITE_PRIV_LEN);
	}
	if (rdma_ack_cm_event(e)) {
		perror("rdma_ack_cm_event");
		exit(1);
	}
}

static inline void roce_cm_ack_established(struct rdma_cm_id *id)
{
	struct rdma_cm_event *e;

	e = id->event;
	if (e)
		id->event = NULL;
	else if (rdma_get_cm_event(id->channel, &e)) {
		perror("rdma_get_cm_event");
		exit(1);
	}
	if (e->event != RDMA_CM_EVENT_ESTABLISHED) {
		fprintf(stderr, "unexpected CM event %d (want ESTABLISHED)\n", e->event);
		exit(1);
	}
	if (e->status) {
		fprintf(stderr, "ESTABLISHED status %d\n", e->status);
		exit(1);
	}
	if (rdma_ack_cm_event(e)) {
		perror("rdma_ack_cm_event");
		exit(1);
	}
}

static inline int roce_cm_qp_reset_to_init(struct rdma_cm_id *id, struct ibv_qp *qp)
{
	struct ibv_qp_attr attr = {
		.qp_state = IBV_QPS_INIT,
		.pkey_index = 0,
		.port_num = id->port_num,
		.qp_access_flags = 0,
	};

	return ibv_modify_qp(qp, &attr,
			     IBV_QP_STATE | IBV_QP_PKEY_INDEX | IBV_QP_PORT |
				     IBV_QP_ACCESS_FLAGS);
}

static inline int roce_cm_qp_cm_init_rtr_rts(struct rdma_cm_id *id, struct ibv_qp *qp)
{
	struct ibv_qp_attr qp_attr;
	int qp_attr_mask;
	int ret;

	memset(&qp_attr, 0, sizeof(qp_attr));
	qp_attr.qp_state = IBV_QPS_INIT;
	ret = rdma_init_qp_attr(id, &qp_attr, &qp_attr_mask);
	if (ret)
		return ret;
	ret = ibv_modify_qp(qp, &qp_attr, qp_attr_mask);
	if (ret)
		return ret;

	qp_attr.qp_state = IBV_QPS_RTR;
	ret = rdma_init_qp_attr(id, &qp_attr, &qp_attr_mask);
	if (ret)
		return ret;
	ret = ibv_modify_qp(qp, &qp_attr, qp_attr_mask);
	if (ret)
		return ret;

	qp_attr.qp_state = IBV_QPS_RTS;
	ret = rdma_init_qp_attr(id, &qp_attr, &qp_attr_mask);
	if (ret)
		return ret;
	return ibv_modify_qp(qp, &qp_attr, qp_attr_mask);
}

#endif
