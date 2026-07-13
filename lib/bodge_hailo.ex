defmodule BodgeHailo do
  @moduledoc """
  Top-level API for Hailo integration with Nx.

  This module provides high-level functions for loading models and running inference
  using Hailo AI accelerators through HailoRT.
  """

  alias BodgeHailo.API
  alias BodgeHailo.Model

  @backends %{hailo8: BodgeHailo.NIF.Hailo8, hailo10: BodgeHailo.NIF.Hailo10}

  # The PCI driver that claims each chip: hailo8's driver registers as "hailo"
  # (module hailo_pci, HailoRT 4.x), hailo10's as "hailo1x" (hailo1x_pci, 5.x).
  @pci_driver_backends %{"hailo" => :hailo8, "hailo1x" => :hailo10}

  @doc """
  Returns the active Hailo backend (`:hailo8` or `:hailo10`).

  The chip is a build-time choice: a firmware image builds exactly one backend
  NIF (whichever SDK dirs were set — see the Makefile). Resolution order:

  1. `Application.get_env(:bodge_hailo, :backend)` — config override.
  2. The single backend built into this image (`available_backends/0`).
  3. `:hailo8`.

  Compare against `detected_chips/0` at boot if you want to alarm on a
  firmware/hardware mismatch.
  """
  @spec backend() :: :hailo8 | :hailo10
  def backend() do
    Application.get_env(:bodge_hailo, :backend) || built_backend() || :hailo8
  end

  defp built_backend() do
    case available_backends() do
      [backend] -> backend
      _ -> nil
    end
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

  @doc false
  # Resolves the active backend to its NIF module and makes sure that module's
  # NIF is loaded. Used by BodgeHailo.NIF to route each call. The NIF's
  # libhailort resolves from the loader's default path (/usr/lib on Nerves,
  # routed there by the nbpr hailo package).
  @spec backend_module() :: module()
  def backend_module() do
    backend = backend()

    case Map.fetch(@backends, backend) do
      {:ok, module} ->
        ensure_nif_loaded!(module)
        module

      :error ->
        raise ArgumentError,
              "unknown :bodge_hailo backend #{inspect(backend)}; expected :hailo8 or :hailo10"
    end
  end

  @nif_loaded_key {:bodge_hailo, :nif_loaded}

  # Loads the backend's NIF on first use. One backend ships per firmware image,
  # so there is no runtime to switch to; a wrong :backend config surfaces here
  # as a load error (the other chip's .so isn't in priv).
  defp ensure_nif_loaded!(module) do
    unless :persistent_term.get(@nif_loaded_key, nil) == module do
      case module.load_nif() do
        :ok -> :persistent_term.put(@nif_loaded_key, module)
        {:error, {:reload, _}} -> :persistent_term.put(@nif_loaded_key, module)
        {:error, {_reason, text}} -> raise "failed to load #{inspect(module)}: #{text}"
      end
    end

    :ok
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
