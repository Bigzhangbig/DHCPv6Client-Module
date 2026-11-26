NDK_HOME ?= $(HOME)/Android/Sdk/ndk/28.2.13676358
TOOLCHAIN := $(NDK_HOME)/toolchains/llvm/prebuilt/linux-x86_64/bin
TARGET_CC ?= $(TOOLCHAIN)/aarch64-linux-android24-clang
STRIP ?= $(TOOLCHAIN)/llvm-strip

SHIM_CFLAGS = -shared -fPIC -O2 -Wall -Wextra
SHIM_LDFLAGS = -ldl
SHIM_OUT = ../dhcpv6/bin/libdhcp6c_shim.so

ODHCP6C_CFLAGS = -std=gnu11 -Os -D_GNU_SOURCE -Dindex=strchr -DODHCP6C_SCRIPT_SYNC_DELAY=0 \
	-Wall -Wextra -Wno-unused-parameter -Wno-c23-extensions \
	-Iodhcp6c/src -Icompat
ODHCP6C_SRCS = \
	odhcp6c/src/config.c \
	odhcp6c/src/dhcpv6.c \
	odhcp6c/src/odhcp6c.c \
	odhcp6c/src/ra.c \
	odhcp6c/src/script.c \
	compat/md5.c
ODHCP6C_OUT = ../dhcpv6/bin/odhcp6c

all: $(ODHCP6C_OUT) $(SHIM_OUT)

$(ODHCP6C_OUT): $(ODHCP6C_SRCS)
	$(TARGET_CC) $(ODHCP6C_CFLAGS) -o $@ $^
	$(STRIP) --strip-unneeded $@

$(SHIM_OUT): dhcp6c_shim.c
	$(TARGET_CC) $(SHIM_CFLAGS) $(SHIM_LDFLAGS) -o $@ $<
	$(STRIP) --strip-unneeded $@

clean:
	rm -f $(ODHCP6C_OUT) $(SHIM_OUT)

.PHONY: all clean
