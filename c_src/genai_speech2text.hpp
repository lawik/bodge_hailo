// HailoRT GenAI Speech2Text (Whisper) bindings, shared by the hailo8 and
// hailo10 NIFs like genai_llm.hpp (see there for the include contract).
//
// Speech2Text is a HailoRT 5.x API (no 4.x equivalent), so everything is
// guarded on the header's presence; on the hailo8/4.x build the NIFs exist
// but return an error. The model shares the GenAI vdevice type with the LLM
// bindings (LLMVDevice alias) — on the single-accelerator Hailo-10H, LLM and
// Speech2Text co-reside by sharing ONE vdevice.
//
// Audio in: raw binary of PCM float32 samples, [-1.0, 1.0), mono, 16 kHz,
// little-endian. Callers convert (e.g. from PCM16 WAV) before the NIF.

#ifndef BODGE_HAILO_GENAI_SPEECH2TEXT_HPP_
#define BODGE_HAILO_GENAI_SPEECH2TEXT_HPP_

#if __has_include("hailo/genai/speech2text/speech2text.hpp")
#include "hailo/genai/speech2text/speech2text.hpp"
#define BODGE_HAILO_HAS_SPEECH2TEXT 1
#else
#define BODGE_HAILO_HAS_SPEECH2TEXT 0
#endif

#include <chrono>
#include <memory>
#include <string>
#include <tuple>
#include <vector>

// A loaded Speech2Text model. Holds the (possibly shared) vdevice alive.
// Speech2Text is move-only, hence unique_ptr. The struct must exist on both
// runtimes (the NIF signatures reference it); it only has members on 5.x.
struct Speech2TextResource {
#if BODGE_HAILO_HAS_SPEECH2TEXT
  std::shared_ptr<LLMVDevice> vdevice;
  std::unique_ptr<hailort::genai::Speech2Text> s2t;
#endif
};

FINE_RESOURCE(Speech2TextResource);

#if BODGE_HAILO_HAS_SPEECH2TEXT

// Builds generator params from the model's defaults plus the caller's
// overrides. task: 0 = transcribe, 1 = translate. language "" and
// repetition_penalty <= 0.0 keep the model defaults.
static hailort::Expected<hailort::genai::Speech2TextGeneratorParams>
s2t_build_params(hailort::genai::Speech2Text &s2t, uint64_t task,
                 const std::string &language, double repetition_penalty) {
  auto params_exp = s2t.create_generator_params();
  if (!params_exp) {
    return params_exp;
  }
  auto params = std::move(params_exp.value());
  using Task = hailort::genai::Speech2TextTask;
  (void)params.set_task(task == 1 ? Task::TRANSLATE : Task::TRANSCRIBE);
  if (!language.empty()) {
    (void)params.set_language(language);
  }
  if (repetition_penalty > 0.0) {
    (void)params.set_repetition_penalty(static_cast<float>(repetition_penalty));
  }
  return params;
}

#endif // BODGE_HAILO_HAS_SPEECH2TEXT

// Loads a Speech2Text model from a HEF onto the device, sharing the caller's
// GenAI vdevice (pass the one your LLM uses to co-reside both models).
fine::Term s2t_load(ErlNifEnv *env, fine::ResourcePtr<LLMVDeviceResource> vdevice_res,
                    std::string hef_path) {
#if BODGE_HAILO_HAS_SPEECH2TEXT
  if (!vdevice_res->vdevice) {
    return fine_error_string(env, "Invalid GenAI VDevice");
  }
  hailort::genai::Speech2TextParams params(hef_path);
  auto exp = hailort::genai::Speech2Text::create(vdevice_res->vdevice, params);
  if (!exp) {
    return fine_error_string(env, "Speech2Text::create failed: " + std::to_string(exp.status()));
  }
  auto res = fine::make_resource<Speech2TextResource>();
  res->vdevice = vdevice_res->vdevice;
  res->s2t = std::make_unique<hailort::genai::Speech2Text>(std::move(exp.value()));
  return fine_ok(env, res);
#else
  (void)vdevice_res;
  (void)hef_path;
  return fine_error_string(env, "Speech2Text requires HailoRT 5.x (Hailo-10H)");
#endif
}

// Transcribes/translates the audio and returns the full text.
fine::Term s2t_generate(ErlNifEnv *env, fine::ResourcePtr<Speech2TextResource> s2t_res,
                        std::string audio, uint64_t task, std::string language,
                        double repetition_penalty, uint64_t timeout_ms) {
#if BODGE_HAILO_HAS_SPEECH2TEXT
  if (!s2t_res->s2t) {
    return fine_error_string(env, "Invalid Speech2Text");
  }
  auto params_exp = s2t_build_params(*s2t_res->s2t, task, language, repetition_penalty);
  if (!params_exp) {
    return fine_error_string(env, "create_generator_params failed: " +
                                      std::to_string(params_exp.status()));
  }
  MemoryView view(const_cast<char *>(audio.data()), audio.size());
  auto exp = s2t_res->s2t->generate_all_text(view, params_exp.value(),
                                             std::chrono::milliseconds(timeout_ms));
  if (!exp) {
    return fine_error_string(env, "generate_all_text failed: " + std::to_string(exp.status()));
  }
  return fine_ok(env, exp.value());
#else
  (void)s2t_res; (void)audio; (void)task; (void)language;
  (void)repetition_penalty; (void)timeout_ms;
  return fine_error_string(env, "Speech2Text requires HailoRT 5.x (Hailo-10H)");
#endif
}

// Transcribes/translates the audio and returns timestamped segments as a list
// of {start_sec, end_sec, text} tuples.
fine::Term s2t_segments(ErlNifEnv *env, fine::ResourcePtr<Speech2TextResource> s2t_res,
                        std::string audio, uint64_t task, std::string language,
                        double repetition_penalty, uint64_t timeout_ms) {
#if BODGE_HAILO_HAS_SPEECH2TEXT
  if (!s2t_res->s2t) {
    return fine_error_string(env, "Invalid Speech2Text");
  }
  auto params_exp = s2t_build_params(*s2t_res->s2t, task, language, repetition_penalty);
  if (!params_exp) {
    return fine_error_string(env, "create_generator_params failed: " +
                                      std::to_string(params_exp.status()));
  }
  MemoryView view(const_cast<char *>(audio.data()), audio.size());
  auto exp = s2t_res->s2t->generate_all_segments(view, params_exp.value(),
                                                 std::chrono::milliseconds(timeout_ms));
  if (!exp) {
    return fine_error_string(env, "generate_all_segments failed: " + std::to_string(exp.status()));
  }
  std::vector<std::tuple<double, double, std::string>> segments;
  segments.reserve(exp.value().size());
  for (auto &seg : exp.value()) {
    segments.emplace_back(static_cast<double>(seg.start_sec),
                          static_cast<double>(seg.end_sec), std::move(seg.text));
  }
  return fine_ok(env, segments);
#else
  (void)s2t_res; (void)audio; (void)task; (void)language;
  (void)repetition_penalty; (void)timeout_ms;
  return fine_error_string(env, "Speech2Text requires HailoRT 5.x (Hailo-10H)");
#endif
}

// Explicitly releases the model's device handles (see llm_release for why).
// The shared vdevice stays alive for any other holder (e.g. a co-resident LLM).
fine::Term s2t_release(ErlNifEnv *env, fine::ResourcePtr<Speech2TextResource> s2t_res) {
#if BODGE_HAILO_HAS_SPEECH2TEXT
  s2t_res->s2t.reset();
  s2t_res->vdevice.reset();
  return fine::encode(env, fine::Atom("ok"));
#else
  (void)s2t_res;
  return fine::encode(env, fine::Atom("ok"));
#endif
}

// Long-blocking device calls — IO-bound dirty schedulers.
FINE_NIF(s2t_load, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(s2t_generate, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(s2t_segments, ERL_NIF_DIRTY_JOB_IO_BOUND);
FINE_NIF(s2t_release, ERL_NIF_DIRTY_JOB_IO_BOUND);

#endif // BODGE_HAILO_GENAI_SPEECH2TEXT_HPP_
