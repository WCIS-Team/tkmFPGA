# plnet_ctl -- PS-side control for the plnet_tx PL IP core.
#
# Host build (x86_64, for software-in-the-loop against a register model):
#   make
# Board build (aarch64, Zynq PS on the FMQL30TAI):
#   make CROSS=aarch64-none-linux-gnu-
# UIO back-end instead of /dev/mem:
#   make EXTRA=-DPLNET_USE_UIO
CC      ?= gcc
CROSS   ?= 
EXTRA   ?=
CFLAGS  ?= -O2 -Wall -Wextra -std=gnu11
BIN      = plnet_ctl

all: $(BIN)

$(BIN): plnet_ctl.c plnet_ctl.h
	$(CROSS)$(CC) $(CFLAGS) $(EXTRA) -DPLNET_CTL_MAIN -o $@ plnet_ctl.c

# Build the object only (link into a board application).
lib: plnet_ctl.o

plnet_ctl.o: plnet_ctl.c plnet_ctl.h
	$(CROSS)$(CC) $(CFLAGS) $(EXTRA) -c -o $@ plnet_ctl.c

clean:
	rm -f $(BIN) plnet_ctl.o

.PHONY: all lib clean
