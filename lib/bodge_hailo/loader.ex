defmodule BodgeHailo.Loader do
  @moduledoc false
  # Thin wrapper over the dependency-free `libbodge_hailo_loader` NIF (a `dlopen`
  # shim). `BodgeHailo` uses it to pre-load a backend's libhailort — and its
  # unversioned proto/spdlog helpers — from that backend's nbpr package priv,
  # with RTLD_GLOBAL, before loading the backend NIF. Loaded explicitly (no
  # `@on_load`) so a host build without the `.so` never fails at module load.

  @doc "Loads the loader NIF into this module. Idempotent."
  @spec load_nif() :: :ok | {:error, term()}
  def load_nif() do
    :erlang.load_nif(:filename.join(:code.priv_dir(:bodge_hailo), ~c"libbodge_hailo_loader"), 0)
  end

  @doc "dlopen(path) with RTLD_NOW | RTLD_GLOBAL. `:ok` or `{:error, reason}`."
  @spec dlopen(binary()) :: :ok | {:error, binary()}
  def dlopen(_path), do: :erlang.nif_error(:nif_not_loaded)
end
