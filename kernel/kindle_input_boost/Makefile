obj-m := kindle_input_boost.o

KDIR ?= $(CURDIR)/.cache/linux-4.1.15
ARCH ?= arm
CROSS_COMPILE ?= $(CURDIR)/.cache/gcc-linaro-4.9.4-2017.01-x86_64_arm-linux-gnueabihf/bin/arm-linux-gnueabihf-

all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) ARCH=$(ARCH) CROSS_COMPILE=$(CROSS_COMPILE) HOSTCFLAGS="-fcommon" modules

clean:
	rm -f $(CURDIR)/kindle_input_boost.o $(CURDIR)/kindle_input_boost.ko \
	      $(CURDIR)/kindle_input_boost.mod.c $(CURDIR)/kindle_input_boost.mod.o \
	      $(CURDIR)/.*.cmd $(CURDIR)/modules.order $(CURDIR)/Module.symvers
	rm -rf $(CURDIR)/.tmp_versions
