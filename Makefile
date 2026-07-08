# Environment variables passed via elixir_make (see nx_hailo mix.exs make_env):
#   ERTS_INCLUDE_DIR, MIX_APP_PATH, FINE_INCLUDE_DIR, MIX_BUILD_EMBEDDED
#   HAILORT8_INCLUDE_DIR  / HAILORT8_LIB_DIR   -> builds libnx_hailo8.so  (HailoRT 4.x, Hailo-8/8L)
#   HAILORT10_INCLUDE_DIR / HAILORT10_LIB_DIR  -> builds libnx_hailo10.so (HailoRT 5.x, Hailo-10H)
#
# At least one backend's include+lib dirs must be set. Set both to build both
# NIFs into priv so the active backend can be chosen at runtime (see NxHailo).
#
# HailoRT headers live under HAILORTx_INCLUDE_DIR (containing "hailo/"), and
# libhailort.so under HAILORTx_LIB_DIR. For Nerves these come from the matching
# nbpr_hailo8 / nbpr_hailo10 package's staged SDK.

NX_HAILO_DIR = c_src
PRIV_DIR = $(MIX_APP_PATH)/priv

# Build flags (shared)
CFLAGS += -fPIC -I$(FINE_INCLUDE_DIR) -fvisibility=hidden -I$(ERTS_INCLUDE_DIR) -Wall -std=c++17
CFLAGS += -Wno-deprecated-declarations

ifdef DEBUG
CFLAGS += -g
else
CFLAGS += -O3
endif

# -L must precede -lhailort so each backend links its own libhailort.
LDFLAGS += -fPIC -shared

# Select backends whose include+lib dirs are both provided.
TARGETS =
ifneq ($(and $(HAILORT8_INCLUDE_DIR),$(HAILORT8_LIB_DIR)),)
TARGETS += $(PRIV_DIR)/libnx_hailo8.so
endif
ifneq ($(and $(HAILORT10_INCLUDE_DIR),$(HAILORT10_LIB_DIR)),)
TARGETS += $(PRIV_DIR)/libnx_hailo10.so
endif

# The dlopen loader NIF is needed whenever a backend is built: NxHailo uses it to
# pre-load the backend's libhailort from its nbpr package priv before load_nif.
ifneq ($(strip $(TARGETS)),)
TARGETS += $(PRIV_DIR)/libnx_hailo_loader.so
endif

.PHONY: all clean check
all: check $(TARGETS)
	@echo "NxHailo NIFs ready:$(patsubst $(PRIV_DIR)/%,% ,$(TARGETS))"

check:
ifeq ($(strip $(TARGETS)),)
	@echo "ERROR: no Hailo backend configured." >&2
	@echo "Set HAILORT8_INCLUDE_DIR+HAILORT8_LIB_DIR and/or HAILORT10_INCLUDE_DIR+HAILORT10_LIB_DIR." >&2
	@exit 1
endif

$(PRIV_DIR)/libnx_hailo8.so: $(NX_HAILO_DIR)/hailo8.cpp $(NX_HAILO_DIR)/genai_llm.hpp
	@mkdir -p $(PRIV_DIR) cache/hailo8
	$(CXX) $(CFLAGS) -I$(HAILORT8_INCLUDE_DIR) -c $(NX_HAILO_DIR)/hailo8.cpp -o cache/hailo8/hailo8.o
	$(CXX) cache/hailo8/hailo8.o -o $@ -L$(HAILORT8_LIB_DIR) $(LDFLAGS) -lhailort

$(PRIV_DIR)/libnx_hailo10.so: $(NX_HAILO_DIR)/hailo10.cpp $(NX_HAILO_DIR)/genai_llm.hpp
	@mkdir -p $(PRIV_DIR) cache/hailo10
	$(CXX) $(CFLAGS) -I$(HAILORT10_INCLUDE_DIR) -c $(NX_HAILO_DIR)/hailo10.cpp -o cache/hailo10/hailo10.o
	$(CXX) cache/hailo10/hailo10.o -o $@ -L$(HAILORT10_LIB_DIR) $(LDFLAGS) -lhailort

# Loader NIF: no Hailo includes/libs — only ERTS headers and libdl.
$(PRIV_DIR)/libnx_hailo_loader.so: $(NX_HAILO_DIR)/loader.cpp
	@mkdir -p $(PRIV_DIR) cache
	$(CXX) -fPIC -I$(ERTS_INCLUDE_DIR) -Wall -std=c++17 -O2 -c $(NX_HAILO_DIR)/loader.cpp -o cache/loader.o
	$(CXX) cache/loader.o -o $@ -fPIC -shared -ldl

clean:
	rm -rf cache
	rm -f $(PRIV_DIR)/libnx_hailo8.so $(PRIV_DIR)/libnx_hailo10.so $(PRIV_DIR)/libnx_hailo_loader.so
