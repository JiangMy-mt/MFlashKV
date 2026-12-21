ROOT := ../..
MUSA ?= /usr/local/musa
ARCH ?= mp_31
ifneq ($(ARCH),mp_31)
$(error Native MUSA doorbell posting supports mp_31 only)
endif
# Maximum NVMe queue depth per link. Each link uses its endpoint's depth.
DEPTH ?= 2048
ifeq ($(origin BUILD),undefined)
BUILD := $(ROOT)/build/$(if $(filter 1,$(LOCAL_ONLY)),musa-local,musa)/$(ARCH)/d$(DEPTH)
else ifeq ($(LOCAL_ONLY),1)
override BUILD := $(BUILD)/musa-local
endif
override CPPFLAGS += -I$(ROOT)/include -I$(MUSA)/include -DMFLASHKV_IO_DEPTH=$(DEPTH)
CXXFLAGS += -std=c++17 -O2 -Wall -Wextra -fPIC -MMD -MP
MCCFLAGS += -std=c++17 -O2 -fPIC -MMD -MP --offload-arch=$(ARCH)
MUSA_LDFLAGS := -L$(MUSA)/lib -Wl,-rpath,$(MUSA)/lib
MUSA_LIBS := $(MUSA_LDFLAGS) -lmusart -lmusa
OBJECTS := $(BUILD)/local_host.o $(BUILD)/batch_kernels.o
ifeq ($(LOCAL_ONLY),1)
override CPPFLAGS += -DMFLASHKV_MUSA_LOCAL_ONLY
TESTS := $(BUILD)/test_local_device_ut
else
MUSA_LIBS += -libverbs -lmlx5
OBJECTS += $(BUILD)/host.o
TESTS := $(BUILD)/test_local_device_ut $(BUILD)/test_roce_read
endif
EXAMPLES := $(addprefix $(BUILD)/,read write)

.PHONY: all tests clean
all: $(BUILD)/libmflashkv_musa.a $(EXAMPLES)
tests: $(TESTS)
$(BUILD):
	mkdir -p $@
$(BUILD)/%.o: %.cc Makefile | $(BUILD)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c $< -o $@
$(BUILD)/%.o: %.mu Makefile | $(BUILD)
	$(MUSA)/bin/mcc $(MCCFLAGS) $(CPPFLAGS) -c $< -o $@
$(BUILD)/libmflashkv_musa.a: $(OBJECTS)
	$(RM) $@
	$(AR) rcs $@ $^
$(EXAMPLES): $(BUILD)/%: $(ROOT)/examples/musa/%.cc $(BUILD)/libmflashkv_musa.a
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $< $(BUILD)/libmflashkv_musa.a $(LDFLAGS) $(MUSA_LIBS) $(LDLIBS) -o $@
$(BUILD)/test_roce_read: $(ROOT)/tests/musa/test_roce_read.cc $(BUILD)/libmflashkv_musa.a
	$(CXX) $(CPPFLAGS) -I$(ROOT)/examples/musa $(CXXFLAGS) $< $(BUILD)/libmflashkv_musa.a $(LDFLAGS) $(MUSA_LIBS) $(LDLIBS) -o $@
$(BUILD)/batch_kernels_mock.o: batch_kernels.mu local.muh musa_arch.muh Makefile | $(BUILD)
	$(MUSA)/bin/mcc $(MCCFLAGS) $(CPPFLAGS) -DMFLASHKV_MUSA_LOCAL_ONLY -DMFLASHKV_MUSA_LOCAL_MOCK -c $< -o $@
$(BUILD)/test_local_device_ut: $(ROOT)/tests/musa/test_local_device_ut.mu $(BUILD)/batch_kernels_mock.o | $(BUILD)
	$(MUSA)/bin/mcc $(MCCFLAGS) $(CPPFLAGS) -I. -DMFLASHKV_MUSA_LOCAL_ONLY -DMFLASHKV_MUSA_LOCAL_MOCK $< $(BUILD)/batch_kernels_mock.o $(LDFLAGS) $(MUSA_LDFLAGS) -lmusart -lmusa $(LDLIBS) -o $@
clean:
	rm -rf $(BUILD)
-include $(wildcard $(BUILD)/*.d)
