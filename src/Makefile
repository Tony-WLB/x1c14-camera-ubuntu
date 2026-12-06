# Out-of-tree build of the imx471 sensor driver.
# (ipu-bridge already knows TBE20A0 in Ubuntu 26.04 kernels, so the
# bridge is not built here; on older kernels add the bridge source
# from the upstream series.)
obj-m += imx471.o
KVER ?= $(shell uname -r)
KDIR := /lib/modules/$(KVER)/build
PWD := $(shell pwd)
all:
	$(MAKE) -C $(KDIR) M=$(PWD) modules