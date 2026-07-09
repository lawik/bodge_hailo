// HailoRT GenAI LLM bindings, shared by the hailo8 and hailo10 NIFs.
//
// #included by both c_src/hailo8.cpp and c_src/hailo10.cpp near the bottom
// (after the fine_ok/fine_error_string helpers are defined). Each backend links
// its own libhailort, so the symbols resolve against the matching runtime at
// load time. The one API difference between HailoRT 4.x and 5.x — the GenAI
// VDevice type — is bridged by the LLMVDevice alias below.
//
// LLM inference realistically runs on a Hailo-10H (the 5.x / :hailo10 backend).
// The surface is kept symmetric so the Elixir dispatcher targets either backend
// uniformly; on a Hailo-8 the calls simply fail at load/create time.
//
// Requires (provided by the including translation unit, before this include):
//   - fine.hpp, hailo/hailort.hpp
//   - static fine::Term fine_error_string(ErlNifEnv*, const std::string&)
//   - template<typename T> static fine::Term fine_ok(ErlNifEnv*, T)

#ifndef BODGE_HAILO_GENAI_LLM_HPP_
#define BODGE_HAILO_GENAI_LLM_HPP_

#include "hailo/genai/llm/llm.hpp"
#include "hailo/genai/common.hpp"
#include "hailo/device.hpp"
#include <chrono>
#include <memory>
#include <string>
#include <tuple>
#include <vector>

// The GenAI VDevice type differs by HailoRT major version:
//   * 4.x (hailo8 branch) ships a dedicated hailort::genai::VDeviceGenAI.
//   * 5.x (hailo10) dropped vdevice_genai.hpp; genai::LLM::create() takes the
//     regular hailort::VDevice.
// Both expose create_shared() and both are what genai::LLM::create() accepts,
// so a single alias keeps this file version-agnostic.
#if __has_include("hailo/genai/vdevice_genai.hpp")
#include "hailo/genai/vdevice_genai.hpp"
using LLMVDevice = hailort::genai::VDeviceGenAI;
// LLM::clear_context() is a 5.x addition; the 4.x GenAI API doesn't have it.
#define BODGE_HAILO_HAS_CLEAR_CONTEXT 0
#else
#include "hailo/vdevice.hpp"
using LLMVDevice = hailort::VDevice;
#define BODGE_HAILO_HAS_CLEAR_CONTEXT 1
#endif

// GenAI VDevice (distinct from the vision VDevice resource used elsewhere).
struct LLMVDeviceResource {
  std::shared_ptr<LLMVDevice> vdevice;
};

// A loaded LLM model. Holds the vdevice alive alongside it.
struct LLMResource {
  std::shared_ptr<LLMVDevice> vdevice;
  std::shared_ptr<hailort::genai::LLM> llm;
};

// A single generation in flight. Keeps the LLM (and vdevice) alive for the
// duration of token streaming and owns the generator + completion.
struct LLMCompletionResource {
  std::shared_ptr<LLMVDevice> vdevice;
  std::shared_ptr<hailort::genai::LLM> llm;
  std::unique_ptr<hailort::genai::LLMGenerator> generator;
  std::unique_ptr<hailort::genai::LLMGeneratorCompletion> completion;
};

// fine destroys resources by running the struct's C++ destructor, so the
// shared_ptr / unique_ptr members clean themselves up — no explicit dtor needed.
FINE_RESOURCE(LLMVDeviceResource);
FINE_RESOURCE(LLMResource);
FINE_RESOURCE(LLMCompletionResource);

static fine::Atom llm_status_to_atom(hailort::genai::LLMGeneratorCompletion::Status status) {
  using Status = hailort::genai::LLMGeneratorCompletion::Status;
  switch (status) {
  case Status::GENERATING: return fine::Atom("generating");
  case Status::MAX_TOKENS_REACHED: return fine::Atom("max_tokens_reached");
  case Status::LOGICAL_END_OF_GENERATION: return fine::Atom("logical_end");
  default: return fine::Atom("unknown");
  }
}

// Creates the GenAI virtual device. Slow (talks to the device), so IO-bound.
fine::Term llm_create_vdevice(ErlNifEnv *env) {
  auto exp = LLMVDevice::create_shared();
  if (!exp) {
    return fine_error_string(env, "Failed to create GenAI VDevice: " +
                                      std::to_string(exp.status()));
  }
  auto res = fine::make_resource<LLMVDeviceResource>();
  res->vdevice = exp.value();
  return fine_ok(env, res);
}

// Loads an LLM model from a HEF onto the device. `lora_name` may be "".
fine::Term llm_load(ErlNifEnv *env, fine::ResourcePtr<LLMVDeviceResource> vdevice_res,
                    std::string hef_path, std::string lora_name) {
  if (!vdevice_res->vdevice) {
    return fine_error_string(env, "Invalid GenAI VDevice");
  }
  hailort::genai::LLMParams params;
  hailo_status st = params.set_model(hef_path, lora_name);
  if (st != HAILO_SUCCESS) {
    return fine_error_string(env, "set_model failed: " + std::to_string(st));
  }
  auto exp = hailort::genai::LLM::create(vdevice_res->vdevice, params);
  if (!exp) {
    return fine_error_string(env, "LLM::create failed: " + std::to_string(exp.status()));
  }
  auto res = fine::make_resource<LLMResource>();
  res->vdevice = vdevice_res->vdevice;
  res->llm = std::make_shared<hailort::genai::LLM>(std::move(exp.value()));
  return fine_ok(env, res);
}

// Internal: build a completion resource from a configured generator + prompt.
static fine::Term llm_start_generation(ErlNifEnv *env, fine::ResourcePtr<LLMResource> llm_res,
                                       const std::string &prompt,
                                       hailort::genai::LLMGenerator generator_in) {
  auto generator = std::make_unique<hailort::genai::LLMGenerator>(std::move(generator_in));
  hailo_status wst = generator->write(prompt);
  if (wst != HAILO_SUCCESS) {
    return fine_error_string(env, "generator write failed: " + std::to_string(wst));
  }
  auto comp_exp = generator->generate();
  if (!comp_exp) {
    return fine_error_string(env, "generate failed: " + std::to_string(comp_exp.status()));
  }
  auto res = fine::make_resource<LLMCompletionResource>();
  res->vdevice = llm_res->vdevice;
  res->llm = llm_res->llm;
  res->generator = std::move(generator);
  res->completion =
      std::make_unique<hailort::genai::LLMGeneratorCompletion>(std::move(comp_exp.value()));
  return fine_ok(env, res);
}

// Starts generation using the model's default generator parameters.
fine::Term llm_generate_default(ErlNifEnv *env, fine::ResourcePtr<LLMResource> llm_res,
                                std::string prompt) {
  if (!llm_res->llm) {
    return fine_error_string(env, "Invalid LLM");
  }
  auto gen_exp = llm_res->llm->create_generator();
  if (!gen_exp) {
    return fine_error_string(env, "create_generator failed: " + std::to_string(gen_exp.status()));
  }
  return llm_start_generation(env, llm_res, prompt, std::move(gen_exp.value()));
}

// Starts generation with explicit sampling parameters. Elixir always supplies
// all of them (floats as floats, ints as ints, do_sample as a boolean).
fine::Term llm_generate(ErlNifEnv *env, fine::ResourcePtr<LLMResource> llm_res,
                        std::string prompt, double temperature, double top_p,
                        uint64_t top_k, double frequency_penalty,
                        uint64_t max_generated_tokens, bool do_sample, uint64_t seed) {
  if (!llm_res->llm) {
    return fine_error_string(env, "Invalid LLM");
  }
  // Start from the model's own default generator params and override, rather
  // than constructing LLMGeneratorParams from scratch. HailoRT rejects a
  // from-scratch params object (create_generator returns HAILO_INVALID_ARGUMENT,
  // status 2), so sampling controls only take effect when derived this way.
  // Setter return values are best-effort: a value the model won't accept simply
  // keeps its default instead of failing the whole generation.
  auto params_exp = llm_res->llm->create_generator_params();
  if (!params_exp) {
    return fine_error_string(
        env, "create_generator_params failed: " + std::to_string(params_exp.status()));
  }
  auto params = params_exp.value();
  params.set_temperature(static_cast<float>(temperature));
  params.set_top_p(static_cast<float>(top_p));
  params.set_top_k(static_cast<uint32_t>(top_k));
  params.set_frequency_penalty(static_cast<float>(frequency_penalty));
  params.set_max_generated_tokens(static_cast<uint32_t>(max_generated_tokens));
  params.set_do_sample(do_sample);
  params.set_seed(static_cast<uint32_t>(seed));
  auto gen_exp = llm_res->llm->create_generator(params);
  if (!gen_exp) {
    return fine_error_string(env, "create_generator failed: " + std::to_string(gen_exp.status()));
  }
  return llm_start_generation(env, llm_res, prompt, std::move(gen_exp.value()));
}

// Reads the next token. Returns {:ok, token_binary, status_atom} where status is
// :generating | :max_tokens_reached | :logical_end. Blocks up to timeout_ms, so
// IO-bound. When status is not :generating, generation is complete.
fine::Term llm_read_token(ErlNifEnv *env, fine::ResourcePtr<LLMCompletionResource> comp_res,
                          uint64_t timeout_ms) {
  if (!comp_res->completion) {
    return fine_error_string(env, "generation already finished");
  }
  auto exp = comp_res->completion->read(std::chrono::milliseconds(timeout_ms));
  if (!exp) {
    return fine_error_string(env, "read failed: " + std::to_string(exp.status()));
  }
  std::string token = exp.value();
  fine::Atom status = llm_status_to_atom(comp_res->completion->generation_status());
  return fine::encode(env, std::make_tuple(fine::Atom("ok"), token, status));
}

// Clears the model's on-device conversation context so the next generation
// starts from a blank slate. Must not be called mid-generation. HailoRT 5.x
// only; on the 4.x GenAI API (Hailo-8) it returns an error (LLM doesn't run
// there anyway). Returns :ok or {:error, reason}.
fine::Term llm_clear_context(ErlNifEnv *env, fine::ResourcePtr<LLMResource> llm_res) {
  if (!llm_res->llm) {
    return fine_error_string(env, "Invalid LLM");
  }
#if BODGE_HAILO_HAS_CLEAR_CONTEXT
  hailo_status st = llm_res->llm->clear_context();
  if (st != HAILO_SUCCESS) {
    return fine_error_string(env, "clear_context failed: " + std::to_string(st));
  }
  return fine::encode(env, fine::Atom("ok"));
#else
  return fine_error_string(env, "clear_context is not supported by this HailoRT version");
#endif
}

// Tokenizes text with the model's own tokenizer (runs on the device) and
// returns the token ids. length(ids) is the prompt's exact token cost, which
// callers use to stay inside the model's context budget. 5.x-only.
fine::Term llm_tokenize(ErlNifEnv *env, fine::ResourcePtr<LLMResource> llm_res,
                        std::string text) {
  if (!llm_res->llm) {
    return fine_error_string(env, "Invalid LLM");
  }
#if BODGE_HAILO_HAS_CLEAR_CONTEXT
  auto exp = llm_res->llm->tokenize(text);
  if (!exp) {
    return fine_error_string(env, "tokenize failed: " + std::to_string(exp.status()));
  }
  std::vector<int64_t> ids(exp.value().begin(), exp.value().end());
  return fine_ok(env, ids);
#else
  return fine_error_string(env, "tokenize is not supported by this HailoRT version");
#endif
}

// Tokens currently held in the model's on-device context (inputs + generated,
// accumulated until clear_context). 5.x-only.
fine::Term llm_context_usage(ErlNifEnv *env, fine::ResourcePtr<LLMResource> llm_res) {
  if (!llm_res->llm) {
    return fine_error_string(env, "Invalid LLM");
  }
#if BODGE_HAILO_HAS_CLEAR_CONTEXT
  auto exp = llm_res->llm->get_context_usage_size();
  if (!exp) {
    return fine_error_string(env, "get_context_usage_size failed: " +
                                      std::to_string(exp.status()));
  }
  return fine_ok(env, static_cast<uint64_t>(exp.value()));
#else
  return fine_error_string(env, "context usage is not supported by this HailoRT version");
#endif
}

// Maximum tokens the model's context can hold (fixed at HEF compile time).
// 5.x-only.
fine::Term llm_max_context(ErlNifEnv *env, fine::ResourcePtr<LLMResource> llm_res) {
  if (!llm_res->llm) {
    return fine_error_string(env, "Invalid LLM");
  }
#if BODGE_HAILO_HAS_CLEAR_CONTEXT
  auto exp = llm_res->llm->max_context_capacity();
  if (!exp) {
    return fine_error_string(env, "max_context_capacity failed: " +
                                      std::to_string(exp.status()));
  }
  return fine_ok(env, static_cast<uint64_t>(exp.value()));
#else
  return fine_error_string(env, "max context is not supported by this HailoRT version");
#endif
}

// Explicitly releases an LLM's device handles instead of waiting for the BEAM
// to GC the resource. With a single physical accelerator, a dropped-but-not-yet
// collected handle keeps the device acquired and every subsequent create fails
// with HAILO_OUT_OF_PHYSICAL_DEVICES(74) — so owners (e.g. a GenServer holding
// the resident model) must release deterministically. Safe to call twice; the
// resource's eventual dtor then finds empty pointers. Any in-flight completion
// holds its own shared_ptr copies, so the device frees when the last ref drops.
fine::Term llm_release(ErlNifEnv *env, fine::ResourcePtr<LLMResource> llm_res) {
  llm_res->llm.reset();
  llm_res->vdevice.reset();
  return fine::encode(env, fine::Atom("ok"));
}

// Same, for a bare GenAI vdevice (e.g. one whose llm_load failed).
fine::Term llm_release_vdevice(ErlNifEnv *env,
                               fine::ResourcePtr<LLMVDeviceResource> vdevice_res) {
  vdevice_res->vdevice.reset();
  return fine::encode(env, fine::Atom("ok"));
}

// Fetches the on-device firmware logs (a persistent on-chip ring buffer) so a
// failed LLM/VLM create — which returns a generic status and tells you to
// "check device logs for more details" — can actually be diagnosed from Elixir.
// log_type: 0 = runtime, 1 = system_control, 2 = nnc. Returns {:ok, text}.
// HailoRT 5.x only: needs VDevice::get_physical_devices + Device::fetch_logs,
// neither of which the 4.x GenAI VDevice exposes.
fine::Term llm_fetch_logs(ErlNifEnv *env,
                          fine::ResourcePtr<LLMVDeviceResource> vdevice_res,
                          int64_t log_type_in) {
  if (!vdevice_res->vdevice) {
    return fine_error_string(env, "Invalid GenAI VDevice");
  }
#if BODGE_HAILO_HAS_CLEAR_CONTEXT
  auto log_type = static_cast<hailo_log_type_t>(log_type_in);
  auto phys = vdevice_res->vdevice->get_physical_devices();
  if (!phys) {
    return fine_error_string(env, "get_physical_devices failed: " +
                                      std::to_string(phys.status()));
  }
  std::string out;
  for (auto &dev_ref : phys.value()) {
    Device &dev = dev_ref.get();
    auto max_size = dev.get_max_logs_size(log_type);
    if (!max_size) {
      out += "[get_max_logs_size failed: " + std::to_string(max_size.status()) + "]\n";
      continue;
    }
    std::vector<uint8_t> buf(max_size.value());
    auto fetched = dev.fetch_logs(MemoryView(buf.data(), buf.size()), log_type);
    if (!fetched) {
      out += "[fetch_logs failed: " + std::to_string(fetched.status()) + "]\n";
      continue;
    }
    out.append(reinterpret_cast<const char *>(buf.data()), fetched.value());
  }
  return fine::encode(env, std::make_tuple(fine::Atom("ok"), out));
#else
  (void)log_type_in;
  return fine_error_string(env, "fetch_logs requires HailoRT 5.x (Hailo-10H)");
#endif
}

// IO-bound: these talk to the device / block on token generation.
FINE_NIF(llm_create_vdevice, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_load, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_generate_default, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_generate, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_read_token, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_clear_context, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_fetch_logs, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_tokenize, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_context_usage, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_max_context, ERL_NIF_DIRTY_JOB_IO_BOUND);
// Releasing tears down device state (talks to the device/server) — IO-bound.
FINE_NIF(llm_release, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(llm_release_vdevice, ERL_NIF_DIRTY_JOB_IO_BOUND);

#endif // BODGE_HAILO_GENAI_LLM_HPP_
