CC ?= gcc
CFLAGS ?= -Wall -Wextra -O2 -g

SRC_DIR := src
BIN_DIR := bin
SERVER_BIN := $(BIN_DIR)/dpdk_roce_file_server
CLIENT_BIN := $(BIN_DIR)/dpdk_roce_file_client

all: $(BIN_DIR) $(SERVER_BIN) $(CLIENT_BIN)

$(BIN_DIR):
	mkdir -p $@

$(SERVER_BIN): $(SRC_DIR)/dpdk_roce_file_server.c $(SRC_DIR)/common.h
	$(CC) $(CFLAGS) -I$(SRC_DIR) -o $@ $(SRC_DIR)/dpdk_roce_file_server.c

$(CLIENT_BIN): $(SRC_DIR)/dpdk_roce_file_client.c $(SRC_DIR)/common.h
	$(CC) $(CFLAGS) -I$(SRC_DIR) -o $@ $(SRC_DIR)/dpdk_roce_file_client.c

clean:
	rm -rf $(BIN_DIR)

.PHONY: all clean
