import Config

# Default runtime backend (:hailo8 or :hailo10). Both NIF backends can be built
# into the same firmware; this only selects which one calls route to, so it is a
# pure runtime choice (override with BodgeHailo.put_backend/1 or host-app config).
config :bodge_hailo, backend: String.to_atom(System.get_env("HAILO_BACKEND", "hailo8"))

# To actually build the NIF(s), the host app must point bodge_hailo at each
# backend's staged HailoRT SDK dirs (see mix.exs / project README), e.g.:
#
#     config :bodge_hailo,
#       hailo8_include_dir:  "...", hailo8_lib_dir:  "...",
#       hailo10_include_dir: "...", hailo10_lib_dir: "..."
