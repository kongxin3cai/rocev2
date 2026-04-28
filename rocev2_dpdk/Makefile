CC ?= gcc
CFLAGS ?= -Wall -Wextra -O2 -g

SRC_DIR := src
BIN_DIR := bin
OUT_DIR := output
SERVER_BIN := $(BIN_DIR)/dpdk_roce_file_server
CLIENT_BIN := $(BIN_DIR)/dpdk_roce_file_client

DPDK_CFLAGS := $(shell pkg-config --cflags libdpdk 2>/dev/null)
DPDK_LIBS := $(shell pkg-config --libs libdpdk 2>/dev/null)

ifeq ($(strip $(DPDK_LIBS)),)
$(error libdpdk not found via pkg-config. Please install DPDK dev package and pkg-config metadata)
endif

all: $(BIN_DIR) $(OUT_DIR) $(SERVER_BIN) $(CLIENT_BIN)

$(BIN_DIR) $(OUT_DIR):
	mkdir -p $@

$(SERVER_BIN): $(SRC_DIR)/dpdk_file_server.c $(SRC_DIR)/common.h $(SRC_DIR)/roce_proto.h
	$(CC) $(CFLAGS) $(DPDK_CFLAGS) -I$(SRC_DIR) -o $@ $(SRC_DIR)/dpdk_file_server.c $(DPDK_LIBS)

$(CLIENT_BIN): $(SRC_DIR)/dpdk_file_client.c $(SRC_DIR)/common.h $(SRC_DIR)/roce_proto.h
	$(CC) $(CFLAGS) $(DPDK_CFLAGS) -I$(SRC_DIR) -o $@ $(SRC_DIR)/dpdk_file_client.c $(DPDK_LIBS)

clean:
	rm -rf $(BIN_DIR) $(OUT_DIR)

.PHONY: all clean
