# Environment variables passed via elixir_make (see bodge_hailo mix.exs make_env):
#   ERTS_INCLUDE_DIR, MIX_APP_PATH, FINE_INCLUDE_DIR, MIX_BUILD_EMBEDDED
#   HAILORT8_INCLUDE_DIR  / HAILORT8_LIB_DIR   -> builds libbodge_hailo8.so  (HailoRT 4.x, Hailo-8/8L)
#   HAILORT10_INCLUDE_DIR / HAILORT10_LIB_DIR  -> builds libbodge_hailo10.so (HailoRT 5.x, Hailo-10H)
#
# The chip is a build-time choice: set exactly one backend's include+lib dirs
# per firmware image (e.g. per MIX_TARGET) and only that NIF is built.
#
# HailoRT headers live under HAILORTx_INCLUDE_DIR (containing "hailo/"), and
# libhailort.so under HAILORTx_LIB_DIR. For Nerves these come from the matching
# nbpr_hailo8 / nbpr_hailo10 package's staged SDK.

BODGE_HAILO_DIR = c_src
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
TARGETS += $(PRIV_DIR)/libbodge_hailo8.so
endif
ifneq ($(and $(HAILORT10_INCLUDE_DIR),$(HAILORT10_LIB_DIR)),)
TARGETS += $(PRIV_DIR)/libbodge_hailo10.so
endif

# Backends NOT selected for this build. The source tree ships no priv/, so
# each MIX_TARGET gets its own real priv dir (Mix only symlinks priv across
# builds when the source has one — never reintroduce committed priv content).
# The sweep is defence-in-depth: at most one chip's NIF can ever be present.
ALL_BACKEND_SOS = $(PRIV_DIR)/libbodge_hailo8.so $(PRIV_DIR)/libbodge_hailo10.so
UNSELECTED = $(filter-out $(TARGETS),$(ALL_BACKEND_SOS))

.PHONY: all clean check
all: check $(TARGETS)
	@rm -f $(UNSELECTED)
ifeq ($(strip $(TARGETS)),)
	@echo "BodgeHailo: no Hailo backend configured, skipping NIF build (host build)."
else
	@echo "BodgeHailo NIFs ready:$(patsubst $(PRIV_DIR)/%,% ,$(TARGETS))"
endif

# With no backend configured we build nothing and succeed: this lets `mix
# compile` (and the linters/tests that trigger it) run on a plain host without
# the HailoRT SDK. The NIF stubs then raise :nif_not_loaded if actually called.
# A device build sets the HAILORTx dirs, so at least one backend is selected.
check:
ifeq ($(strip $(TARGETS)),)
	@echo "BodgeHailo: no Hailo backend configured (set HAILORT8_INCLUDE_DIR+HAILORT8_LIB_DIR and/or HAILORT10_INCLUDE_DIR+HAILORT10_LIB_DIR to build the NIFs)."
endif

$(PRIV_DIR)/libbodge_hailo8.so: $(BODGE_HAILO_DIR)/hailo8.cpp $(BODGE_HAILO_DIR)/genai_llm.hpp
	@mkdir -p $(PRIV_DIR) cache/hailo8
	$(CXX) $(CFLAGS) -I$(HAILORT8_INCLUDE_DIR) -c $(BODGE_HAILO_DIR)/hailo8.cpp -o cache/hailo8/hailo8.o
	$(CXX) cache/hailo8/hailo8.o -o $@ -L$(HAILORT8_LIB_DIR) $(LDFLAGS) -lhailort

$(PRIV_DIR)/libbodge_hailo10.so: $(BODGE_HAILO_DIR)/hailo10.cpp $(BODGE_HAILO_DIR)/genai_llm.hpp
	@mkdir -p $(PRIV_DIR) cache/hailo10
	$(CXX) $(CFLAGS) -I$(HAILORT10_INCLUDE_DIR) -c $(BODGE_HAILO_DIR)/hailo10.cpp -o cache/hailo10/hailo10.o
	$(CXX) cache/hailo10/hailo10.o -o $@ -L$(HAILORT10_LIB_DIR) $(LDFLAGS) -lhailort

clean:
	rm -rf cache
	rm -f $(PRIV_DIR)/libbodge_hailo8.so $(PRIV_DIR)/libbodge_hailo10.so
