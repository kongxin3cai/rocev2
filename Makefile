CC ?= gcc
CFLAGS ?= -Wall -Wextra -O2 -g
LDFLAGS = -lrdmacm -libverbs

SRC_DIR := src
BIN_DIR := bin
OUT_DIR := output
SERVER_BIN := $(BIN_DIR)/rdma_write_server
CLIENT_BIN := $(BIN_DIR)/rdma_write_client
FLOOD_CLIENT_BIN := $(BIN_DIR)/rdma_write_flood_client
FILE_SERVER_BIN := $(BIN_DIR)/rdma_file_server
FILE_CLIENT_BIN := $(BIN_DIR)/rdma_file_client

all: $(BIN_DIR) $(OUT_DIR) $(SERVER_BIN) $(CLIENT_BIN) $(FLOOD_CLIENT_BIN) $(FILE_SERVER_BIN) $(FILE_CLIENT_BIN)

$(BIN_DIR) $(OUT_DIR):
	mkdir -p $@

$(SERVER_BIN): $(SRC_DIR)/server.c $(SRC_DIR)/common.h $(SRC_DIR)/rdma_write.h
	$(CC) $(CFLAGS) -I$(SRC_DIR) -o $@ $(SRC_DIR)/server.c $(LDFLAGS)

$(CLIENT_BIN): $(SRC_DIR)/client.c $(SRC_DIR)/common.h $(SRC_DIR)/rdma_write.h
	$(CC) $(CFLAGS) -I$(SRC_DIR) -o $@ $(SRC_DIR)/client.c $(LDFLAGS)

$(FLOOD_CLIENT_BIN): $(SRC_DIR)/flood_client.c $(SRC_DIR)/common.h $(SRC_DIR)/rdma_write.h
	$(CC) $(CFLAGS) -I$(SRC_DIR) -o $@ $(SRC_DIR)/flood_client.c $(LDFLAGS)

$(FILE_SERVER_BIN): $(SRC_DIR)/file_server.c $(SRC_DIR)/common.h $(SRC_DIR)/rdma_write.h
	$(CC) $(CFLAGS) -I$(SRC_DIR) -o $@ $(SRC_DIR)/file_server.c $(LDFLAGS)

$(FILE_CLIENT_BIN): $(SRC_DIR)/file_client.c $(SRC_DIR)/common.h $(SRC_DIR)/rdma_write.h
	$(CC) $(CFLAGS) -I$(SRC_DIR) -o $@ $(SRC_DIR)/file_client.c $(LDFLAGS)

loop-test: all
	bash ./src/loop_test.sh $${LOOPS:-10}

transfer-1g: all
	sudo bash ./run_1g_transfer.sh

clean:
	rm -rf $(BIN_DIR) $(OUT_DIR)

.PHONY: all clean loop-test transfer-1g
