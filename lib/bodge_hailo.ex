defmodule BodgeHailo do
  @moduledoc """
  Top-level API for Hailo integration with Nx.

  This module provides high-level functions for loading models and running inference
  using Hailo AI accelerators through HailoRT.
  """

  alias BodgeHailo.API
  alias BodgeHailo.Model
  alias BodgeHailo.NIF.Backend

  @backends %{hailo8: BodgeHailo.NIF.Hailo8, hailo10: BodgeHailo.NIF.Hailo10}

  # The PCI driver that claims each chip: hailo8's driver registers as "hailo"
  # (module hailo_pci, HailoRT 4.x), hailo10's as "hailo1x" (hailo1x_pci, 5.x).
  @pci_driver_backends %{"hailo" => :hailo8, "hailo1x" => :hailo10}

  # Which libhailort runtime is dlopen'd in this VM. Set once by
  # ensure_nif_loaded!/2 and never changed: .so.4 and .so.5 export colliding
  # C++ symbols, so a second runtime in the same process must be refused.
  @runtime_key {:bodge_hailo, :nif_runtime}

  @doc """
  Returns the active Hailo backend (`:hailo8` or `:hailo10`).

  Resolution order:

  1. `Application.get_env(:bodge_hailo, :backend)` — set via config or
     `put_backend/1`.
  2. `detected_backend/0` — the chip actually present (exactly one claimed by
     its PCIe driver).
  3. `:hailo8`.

  Both NIF backends can be built into the same firmware, but only one runtime
  is ever loaded per VM (their libhailort versions can't coexist in a process);
  the first call through `BodgeHailo.NIF` locks the choice in.
  """
  @spec backend() :: :hailo8 | :hailo10
  def backend() do
    Application.get_env(:bodge_hailo, :backend) || detected_backend() || :hailo8
  end

  @doc """
  Sets the active backend at runtime. `backend` must be `:hailo8` or `:hailo10`.

  Only effective before the first NIF call: once a backend's runtime is loaded,
  routing to the other one raises (see `backend/0`). A VM restart (reboot on
  Nerves) is required to switch chips.
  """
  @spec put_backend(:hailo8 | :hailo10) :: :ok
  def put_backend(backend) when backend in [:hailo8, :hailo10] do
    Application.put_env(:bodge_hailo, :backend, backend)
  end

  @doc """
  Backends whose chip is physically present, judged by a PCI device being
  claimed by that chip's kernel driver (`hailo` for Hailo-8, `hailo1x` for
  Hailo-10H). A chip whose driver isn't loaded is not usable and not listed.
  Returns `[]` off-target.
  """
  @spec detected_chips() :: [:hailo8 | :hailo10]
  def detected_chips() do
    for dev <- Path.wildcard("/sys/bus/pci/devices/*"),
        {:ok, driver} <- [File.read_link(Path.join(dev, "driver"))],
        backend = @pci_driver_backends[Path.basename(driver)],
        uniq: true,
        do: backend
  end

  @doc """
  The backend for the one chip present, or nil when none or several are
  detected (then config decides).
  """
  @spec detected_backend() :: :hailo8 | :hailo10 | nil
  def detected_backend() do
    case detected_chips() do
      [backend] -> backend
      _ -> nil
    end
  end

  @doc """
  The concrete device architecture HailoRT reports for the present chip, e.g.
  `:hailo8`, `:hailo8l`, or `:hailo10h`.

  Unlike `detected_chips/0` (which reads the PCI driver and so cannot tell a
  Hailo-8 from a Hailo-8L — they share the `hailo` driver), this asks the device
  itself, so it distinguishes the 8-series variants. Use it to pick the matching
  compiled HEF (see `BodgeHailo.Models.zoo_url/2`).

  Opens a short-lived VDevice on the active backend and releases it immediately,
  so it never holds the chip (holding it would block a later inference / GenAI
  VDevice). Needs the backend NIF loadable and the chip present; returns
  `{:error, reason}` otherwise.
  """
  @spec device_architecture() :: {:ok, atom()} | {:error, term()}
  def device_architecture() do
    BodgeHailo.NIF.device_architecture()
  end

  @doc """
  The backend whose libhailort runtime is loaded in this VM, or nil if none
  has been loaded yet.
  """
  @spec loaded_runtime() :: :hailo8 | :hailo10 | nil
  def loaded_runtime(), do: :persistent_term.get(@runtime_key, nil)

  @doc false
  # Resolves the active backend to its NIF module and makes sure that module's
  # NIF is loaded. Used by BodgeHailo.NIF to route each call. Raises on an unknown
  # backend value or when a different runtime is already loaded in this VM.
  @spec backend_module() :: module()
  def backend_module() do
    backend = backend()

    case Map.fetch(@backends, backend) do
      {:ok, module} ->
        ensure_nif_loaded!(backend, module)
        module

      :error ->
        raise ArgumentError,
              "unknown :bodge_hailo backend #{inspect(backend)}; expected :hailo8 or :hailo10"
    end
  end

  # Loads the backend's NIF on first use and records it as THE runtime of this
  # VM. The backend modules have no @on_load, so this is the only place a
  # libhailort ever gets dlopen'd — guaranteeing .so.4 and .so.5 never coexist.
  defp ensure_nif_loaded!(backend, module) do
    case loaded_runtime() do
      ^backend ->
        :ok

      nil ->
        preload_backend_libs!(backend)

        case module.load_nif() do
          :ok ->
            :persistent_term.put(@runtime_key, backend)
            :ok

          {:error, {:reload, _}} ->
            :persistent_term.put(@runtime_key, backend)
            :ok

          {:error, {_reason, text}} ->
            raise "failed to load #{backend} NIF: #{text}"
        end

      other ->
        raise "refusing to load the #{backend} NIF: the #{other} runtime (libhailort) " <>
                "is already loaded in this VM and the two versions' symbols collide. " <>
                "Restart the VM (reboot on Nerves) to switch chips."
    end
  end

  # Before loading a backend NIF, pre-load its libhailort (and unversioned
  # proto/spdlog helpers) from the backend's configured lib dir with RTLD_GLOBAL,
  # so the NIF's DT_NEEDED resolve against them. The libs live in that backend's
  # nbpr package priv (never a shared /usr/lib), so the wrong chip's runtime is
  # never on the loader path. With no lib dir configured we assume libhailort is
  # already on the default loader path (legacy /usr/lib packaging) and skip.
  defp preload_backend_libs!(backend) do
    case lib_dir(backend) do
      nil ->
        :ok

      dir ->
        # libhailort's static init (spdlog) needs a writable log dir; set it
        # before the first dlopen, as load_nif/0 does before loading the NIF.
        Backend.ensure_hailort_log_dir()
        ensure_loader!()
        preload_dir!(backend, dir)
    end
  end

  # `config :bodge_hailo, hailo8_runtime_lib_dir: ..., hailo10_runtime_lib_dir: ...`
  # (distinct from the build-time `hailo*_lib_dir` that points at the staged SDK
  # on the host). A path string, or `{:priv, otp_app, subdir}` resolved against
  # that app's priv at runtime so a versioned package path is never hard-coded.
  defp lib_dir(backend) do
    case Application.get_env(:bodge_hailo, :"#{backend}_runtime_lib_dir") do
      nil -> nil
      dir when is_binary(dir) -> dir
      {:priv, app, sub} -> Path.join(to_string(:code.priv_dir(app)), to_string(sub))
    end
  end

  defp ensure_loader!() do
    case BodgeHailo.Loader.load_nif() do
      :ok ->
        :ok

      {:error, {:reload, _}} ->
        :ok

      {:error, reason} ->
        raise "BodgeHailo: could not load the dlopen loader NIF: #{inspect(reason)}"
    end
  end

  defp preload_dir!(backend, dir) do
    case Path.wildcard(Path.join(dir, "*.so*")) do
      [] -> raise "BodgeHailo: no shared libraries in #{backend}_lib_dir #{inspect(dir)}"
      libs -> preload_pass!(backend, dir, libs)
    end
  end

  # dlopen every shared object in `dir`, retrying failures so inter-library
  # dependency order doesn't matter (a lib whose dep isn't loaded yet succeeds on
  # a later pass once the dep is in). Raises if a full pass makes no progress.
  defp preload_pass!(_backend, _dir, []), do: :ok

  defp preload_pass!(backend, dir, remaining) do
    {loaded, failed} =
      Enum.split_with(remaining, fn lib -> BodgeHailo.Loader.dlopen(lib) == :ok end)

    cond do
      failed == [] ->
        :ok

      loaded == [] ->
        errors =
          Enum.map(failed, fn lib -> {Path.basename(lib), BodgeHailo.Loader.dlopen(lib)} end)

        raise "BodgeHailo: failed to pre-load #{backend} libhailort from #{dir}: #{inspect(errors)}"

      true ->
        preload_pass!(backend, dir, failed)
    end
  end

  @doc """
  Lists the backends whose NIF shared object is actually present in `priv/`
  (i.e. was built into this firmware). Useful for a boot-time sanity check.
  """
  @spec available_backends() :: [:hailo8 | :hailo10]
  def available_backends() do
    priv = :code.priv_dir(:bodge_hailo)

    for {backend, so} <- [{:hailo8, ~c"libbodge_hailo8.so"}, {:hailo10, ~c"libbodge_hailo10.so"}],
        File.exists?(:filename.join(priv, so)),
        do: backend
  end

  @doc """
  Loads a Hailo model from a HEF file and prepares it for inference.

  This function handles VDevice creation, network configuration, and pipeline setup.

  Parameters:
    - `hef_path`: The path to the .hef model file.
    - `model_name` (optional): A name to associate with the loaded model.

  Returns `{:ok, %BodgeHailo.Model{}}` or `{:error, reason}`.
  """
  @spec load(binary()) :: {:ok, Model.t()} | {:error, term()}
  def load(hef_path) when is_binary(hef_path) do
    with {:ok, vdevice} <- API.create_vdevice(),
         {:ok, ng} <- API.configure_network_group(vdevice, hef_path),
         {:ok, pipeline_struct} <- API.create_pipeline(ng) do
      model = %BodgeHailo.Model{
        pipeline: pipeline_struct,
        name: Path.basename(hef_path)
      }

      {:ok, model}
    end
  end

  @doc """
  Runs inference on a previously loaded Hailo model.

  Parameters:
    - `model`: The `%BodgeHailo.Model{}` struct obtained from `load/1`.
    - `inputs`: A map where keys correspond to the input vstream names, and the values are `Nx.Tensor`s.
      Example: `%{ "input_layer_name" => #Nx.Tensor<...> }`
    - `output_parser`: The module that implements the `BodgeHailo.OutputParser` behaviour
    - `output_parser_opts`: A keyword list of options to pass to the output parser.

  Returns `{:ok, output_data_map}` or `{:error, reason}`.
  The `output_data_map` will have string keys for output vstream names.
  """
  @spec infer(Model.t(), map(), module(), keyword()) :: {:ok, term()} | {:error, term()}
  def infer(
        %Model{
          pipeline:
            %API.Pipeline{
              input_vstream_infos: input_vstream_infos
            } = pipeline
        },
        inputs,
        output_parser,
        output_parser_opts \\ []
      )
      when is_map(inputs) and is_atom(output_parser) do
    # The API.infer function expects string keys for input map.
    # We can be flexible and convert atom keys here if necessary,
    # or enforce string keys in the doc/spec for this top-level infer.
    # For now, assume API.infer's validation handles it or user provides string keys.
    with {:ok, inputs} <- encode_inputs(input_vstream_infos, inputs),
         {:ok, results} <- API.infer(pipeline, inputs) do
      output_parser.parse(results, output_parser_opts)
    end
  end

  defp encode_inputs(input_vstream_infos, inputs) do
    if length(input_vstream_infos) != map_size(inputs) do
      {:error, "Number of input vstream infos does not match number of inputs"}
    else
      input_vstream_infos
      |> Enum.reduce_while({[], 0}, &encode_input(&1, inputs, &2))
      |> case do
        {:error, reason} -> {:error, reason}
        {encoded, _} -> {:ok, Map.new(encoded)}
      end
    end
  end

  defp encode_input(vstream_info, inputs, {acc, index}) do
    key = vstream_info.name
    input = Map.get(inputs, key)
    shape_size = vstream_info.shape |> Map.values() |> Enum.product()

    cond do
      is_nil(input) ->
        {:halt, {:error, "Input #{key} not found in inputs"}}

      shape_size != Nx.size(input) ->
        {:halt,
         {:error,
          "Size for input #{index} does not match vstream info shape size. Expected #{inspect(vstream_info.shape)}, got #{inspect(Nx.shape(input))}"}}

      true ->
        {:cont, {[{key, Nx.to_binary(input)} | acc], index + 1}}
    end
  end
end
