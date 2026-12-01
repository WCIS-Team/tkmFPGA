# plnet_ctl -- PS-side control for the plnet_tx PL IP core.
#
# Host build (x86_64, for software-in-the-loop against a register model):
#   make
# Software-in-the-loop self test (no board, register window = heap array):
#   make selftest && ./plnet_ctl_selftest
# Board build (aarch64, Zynq PS on the FMQL30TAI):
#   make CROSS=aarch64-none-linux-gnu-
# UIO back-end instead of /dev/mem:
#   make EXTRA=-DPLNET_USE_UIO
CC      ?= gcc
CROSS   ?=
EXTRA   ?=
CFLAGS  ?= -O2 -Wall -Wextra -std=gnu11
BIN      = plnet_ctl
SELFTEST = plnet_ctl_selftest

all: $(BIN)

$(BIN): plnet_ctl.c plnet_ctl.h
	$(CROSS)$(CC) $(CFLAGS) $(EXTRA) -DPLNET_CTL_MAIN -o $@ plnet_ctl.c

# Build the object only (link into a board application).
lib: plnet_ctl.o

plnet_ctl.o: plnet_ctl.c plnet_ctl.h
	$(CROSS)$(CC) $(CFLAGS) $(EXTRA) -c -o $@ plnet_ctl.c

# Software-in-the-loop: the fake-register back-end replaces the MMIO with a
# heap array, so the PS-side logic runs on a host with no board.
$(SELFTEST): plnet_ctl.c plnet_ctl.h plnet_ctl_selftest.c
	$(CROSS)$(CC) $(CFLAGS) -DPLNET_FAKE_REGS -o $@ plnet_ctl.c plnet_ctl_selftest.c

selftest: $(SELFTEST)
	./$(SELFTEST)

clean:
	rm -f $(BIN) $(SELFTEST) plnet_ctl.o

.PHONY: all lib clean selftest
