import Config

# Backend override (:hailo8 or :hailo10). Normally unnecessary: a firmware
# image builds exactly one backend NIF and BodgeHailo.backend/0 defaults to
# whichever is present in priv.
config :bodge_hailo, backend: String.to_atom(System.get_env("HAILO_BACKEND", "hailo8"))

# To actually build the NIF(s), the host app must point bodge_hailo at each
# backend's staged HailoRT SDK dirs (see mix.exs / project README), e.g.:
#
#     config :bodge_hailo,
#       hailo8_include_dir:  "...", hailo8_lib_dir:  "...",
#       hailo10_include_dir: "...", hailo10_lib_dir: "..."
