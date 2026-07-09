// Minimal dlopen NIF: a dependency-free shared object (links only libdl) that
// lets BodgeHailo pre-load a backend's libhailort — and its unversioned proto /
// spdlog helpers — from that backend's nbpr package priv dir, with RTLD_GLOBAL,
// BEFORE loading the backend NIF itself. The Hailo-8 and Hailo-10 runtimes ship
// their libs in separate priv dirs (never /usr/lib), so nothing for the wrong
// chip is ever on the loader path; this is how the right one gets picked at
// runtime. Because this .so has no Hailo dependencies, it always loads.

#include <erl_nif.h>
#include <dlfcn.h>
#include <cstring>

static ERL_NIF_TERM mk_error(ErlNifEnv *env, const char *msg) {
  ERL_NIF_TERM bin;
  size_t len = std::strlen(msg);
  unsigned char *buf = enif_make_new_binary(env, len, &bin);
  std::memcpy(buf, msg, len);
  return enif_make_tuple2(env, enif_make_atom(env, "error"), bin);
}

// dlopen(path :: binary) :: :ok | {:error, reason :: binary}
// RTLD_GLOBAL so the symbols satisfy a later-loaded backend NIF's DT_NEEDED;
// RTLD_NOW so a missing dependency fails here (with a clear message) rather than
// on first use.
static ERL_NIF_TERM dlopen_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
  (void)argc;
  ErlNifBinary path;
  if (!enif_inspect_binary(env, argv[0], &path)) {
    return enif_make_badarg(env);
  }

  char buf[4096];
  if (path.size >= sizeof(buf)) {
    return mk_error(env, "path too long");
  }
  std::memcpy(buf, path.data, path.size);
  buf[path.size] = '\0';

  dlerror();  // clear any stale error
  void *handle = dlopen(buf, RTLD_NOW | RTLD_GLOBAL);
  if (handle == nullptr) {
    const char *e = dlerror();
    return mk_error(env, e != nullptr ? e : "dlopen returned NULL");
  }
  return enif_make_atom(env, "ok");
}

static ErlNifFunc nif_funcs[] = {
    {"dlopen", 1, dlopen_nif, 0}};

ERL_NIF_INIT(Elixir.BodgeHailo.Loader, nif_funcs, nullptr, nullptr, nullptr, nullptr)
