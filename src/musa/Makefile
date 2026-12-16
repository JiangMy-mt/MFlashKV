ROOT := ../..
MUSA ?= /usr/local/musa
ARCH ?= mp_31
ifneq ($(ARCH),mp_31)
$(error Native MUSA doorbell posting supports mp_31 only)
endif
# Maximum NVMe queue depth per link. Each link uses its endpoint's depth.
DEPTH ?= 2048
BUILD ?= $(ROOT)/build/musa/$(ARCH)/d$(DEPTH)
LOCAL_BUILD ?= $(ROOT)/build/musa-local/$(ARCH)/d$(DEPTH)
override CPPFLAGS += -I$(ROOT)/include -I$(MUSA)/include -DMFLASHKV_IO_DEPTH=$(DEPTH)
CXXFLAGS += -std=c++17 -O2 -Wall -Wextra -fPIC -MMD -MP
MCCFLAGS += -std=c++17 -O2 -fPIC -MMD -MP --offload-arch=$(ARCH)
MUSA_LIBS := -L$(MUSA)/lib -Wl,-rpath,$(MUSA)/lib -lmusart -lmusa -libverbs -lmlx5
LOCAL_LIBS := -L$(MUSA)/lib -Wl,-rpath,$(MUSA)/lib -lmusart -lmusa -lpthread
OBJECTS := $(addprefix $(BUILD)/,host.o batch_kernels.o)
EXAMPLES := $(addprefix $(BUILD)/,read write)
LOCAL_LIB := $(LOCAL_BUILD)/libmflashkv_musa_local.a
LOCAL_TESTS := $(LOCAL_BUILD)/test_local_device_ut $(LOCAL_BUILD)/test_ce_graph_check $(LOCAL_BUILD)/bench_4x4_local $(LOCAL_BUILD)/test_hbm_p2p_256b_repro

.PHONY: all local clean
all: $(BUILD)/libmflashkv_musa.a $(EXAMPLES)
local: $(LOCAL_LIB) $(LOCAL_TESTS)
$(BUILD) $(LOCAL_BUILD):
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
$(LOCAL_BUILD)/local_host.o: local_host.cc local_internal.hpp $(ROOT)/include/mflashkv/musa_local.hpp $(ROOT)/include/mflashkv/musa.hpp Makefile | $(LOCAL_BUILD)
	$(CXX) $(CPPFLAGS) -I. $(CXXFLAGS) -c $< -o $@
$(LOCAL_BUILD)/local_kernels.o: local_kernels.mu local_internal.hpp musa_arch.muh $(ROOT)/include/mflashkv/musa_local.hpp $(ROOT)/include/mflashkv/musa.hpp Makefile | $(LOCAL_BUILD)
	$(MUSA)/bin/mcc $(MCCFLAGS) $(CPPFLAGS) -I. -c $< -o $@
$(LOCAL_LIB): $(LOCAL_BUILD)/local_host.o $(LOCAL_BUILD)/local_kernels.o
	$(RM) $@
	$(AR) rcs $@ $^
$(LOCAL_BUILD)/test_local_device_ut: $(ROOT)/tests/musa/test_local_device_ut.mu $(LOCAL_LIB)
	$(MUSA)/bin/mcc $(MCCFLAGS) $(CPPFLAGS) -I. $< $(LOCAL_LIB) $(LDFLAGS) $(LOCAL_LIBS) $(LDLIBS) -o $@
$(LOCAL_BUILD)/test_ce_graph_check: $(ROOT)/tests/musa/test_ce_graph_check.mu | $(LOCAL_BUILD)
	$(MUSA)/bin/mcc $(MCCFLAGS) $(CPPFLAGS) -I. $< $(LDFLAGS) -L$(MUSA)/lib -Wl,-rpath,$(MUSA)/lib -lmusart $(LDLIBS) -o $@
$(LOCAL_BUILD)/bench_4x4_local: $(ROOT)/tests/musa/bench_4x4_local.mu $(LOCAL_LIB)
	$(MUSA)/bin/mcc $(MCCFLAGS) $(CPPFLAGS) -I. $< $(LOCAL_LIB) $(LDFLAGS) $(LOCAL_LIBS) $(LDLIBS) -o $@
$(LOCAL_BUILD)/test_hbm_p2p_256b_repro: $(ROOT)/tests/musa/test_hbm_p2p_256b_repro.mu $(LOCAL_LIB)
	$(MUSA)/bin/mcc $(MCCFLAGS) $(CPPFLAGS) -I. $< $(LOCAL_LIB) $(LDFLAGS) $(LOCAL_LIBS) $(LDLIBS) -o $@
clean:
	rm -rf $(BUILD) $(LOCAL_BUILD)
-include $(wildcard $(BUILD)/*.d $(LOCAL_BUILD)/*.d)
