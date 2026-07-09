defmodule BodgeHailo.NIF.Macro do
  @moduledoc false

  defmacro defnif(call) do
    {name, _, args} = call

    quote do
      def unquote(name)(unquote_splicing(args)) do
        :erlang.nif_error(:nif_not_loaded)
      end
    end
  end
end

defmodule BodgeHailo.NIF.Backend do
  @moduledoc false
  # Injects the full NIF surface (vision + LLM stubs and the load_nif/0 loader)
  # into a backend module. Each backend loads its own shared object, which is
  # linked against that chip's libhailort and registers a distinct Elixir
  # module (Elixir.BodgeHailo.NIF.Hailo8 / .Hailo10) via FINE_INIT.
  #
  # Deliberately NOT @on_load: the two shared objects link different libhailort
  # majors (.so.4 vs .so.5) whose C++ symbols collide, so only one may ever be
  # dlopen'd per VM. Loading is driven exclusively by BodgeHailo.backend_module/0,
  # which detects the present chip and refuses to load a second runtime.

  @doc false
  # Ensure libhailort has a writable directory for its `hailort.log` before the
  # shared object is loaded. No-op if HAILORT_LOGGER_PATH is already set.
  @spec ensure_hailort_log_dir() :: :ok
  def ensure_hailort_log_dir() do
    if System.get_env("HAILORT_LOGGER_PATH") in [nil, ""] do
      dir = Application.get_env(:bodge_hailo, :hailort_log_dir) || default_log_dir()

      if dir do
        _ = File.mkdir_p(dir)
        System.put_env("HAILORT_LOGGER_PATH", dir)
      end
    end

    :ok
  end

  defp default_log_dir() do
    if File.dir?("/data"), do: "/data", else: System.tmp_dir()
  end

  defmacro __using__(so_name) do
    quote bind_quoted: [so_name: so_name] do
      @so_name so_name

      import BodgeHailo.NIF.Macro

      def load_nif() do
        # libhailort's logger is a static initializer that runs when this .so is
        # dlopen'd, so HAILORT_LOGGER_PATH has to be in the environment *before*
        # load_nif. On Nerves the default log dirs are read-only, so without this
        # the client-side detail behind a failed create is lost. Point it at a
        # writable dir here (overridable via the env var or :bodge_hailo config).
        # credo:disable-for-next-line Credo.Check.Design.AliasUsage
        BodgeHailo.NIF.Backend.ensure_hailort_log_dir()
        :erlang.load_nif(:filename.join(:code.priv_dir(:bodge_hailo), ~c"#{@so_name}"), 0)
      end

      # --- Vision (Nx inference) ---
      defnif hailo_version()
      defnif device_architecture(_vdevice_ref)
      defnif create_vdevice()
      defnif configure_network_group(_vdevice_ref, _hef_path)
      defnif create_pipeline(_network_group_ref)
      defnif get_input_vstream_infos_from_ng(_network_group_ref)
      defnif get_output_vstream_infos_from_ng(_network_group_ref)
      defnif get_input_vstream_infos_from_pipeline(_pipeline_ref)
      defnif get_output_vstream_infos_from_pipeline(_pipeline_ref)
      defnif infer(_pipeline_ref, _input_data)

      # --- LLM (HailoRT GenAI; runs on Hailo-10H) ---
      defnif llm_create_vdevice()
      defnif llm_load(_vdevice_ref, _hef_path, _lora_name)
      defnif llm_generate_default(_llm_ref, _prompt)

      defnif llm_generate(
               _llm_ref,
               _prompt,
               _temperature,
               _top_p,
               _top_k,
               _frequency_penalty,
               _max_generated_tokens,
               _do_sample,
               _seed
             )

      defnif llm_read_token(_completion_ref, _timeout_ms)
      defnif llm_clear_context(_llm_ref)
      defnif llm_fetch_logs(_vdevice_ref, _log_type)
      defnif llm_release(_llm_ref)
      defnif llm_release_vdevice(_vdevice_ref)
      defnif llm_tokenize(_llm_ref, _text)
      defnif llm_context_usage(_llm_ref)
      defnif llm_max_context(_llm_ref)

      # --- Speech2Text / Whisper (HailoRT 5.x GenAI; runs on Hailo-10H) ---
      defnif s2t_load(_vdevice_ref, _hef_path)
      defnif s2t_generate(_s2t_ref, _audio, _task, _language, _repetition_penalty, _timeout_ms)
      defnif s2t_segments(_s2t_ref, _audio, _task, _language, _repetition_penalty, _timeout_ms)
      defnif s2t_release(_s2t_ref)
    end
  end
end

defmodule BodgeHailo.NIF.Hailo8 do
  @moduledoc false
  # HailoRT 4.x backend (Hailo-8/8L). Loaded from priv/libbodge_hailo8.so.
  use BodgeHailo.NIF.Backend, "libbodge_hailo8"
end

defmodule BodgeHailo.NIF.Hailo10 do
  @moduledoc false
  # HailoRT 5.x backend (Hailo-10H). Loaded from priv/libbodge_hailo10.so.
  use BodgeHailo.NIF.Backend, "libbodge_hailo10"
end

defmodule BodgeHailo.NIF do
  @moduledoc false
  # Runtime dispatcher. Forwards each NIF call to the active backend module
  # (chosen by `BodgeHailo.backend/0`) so existing call sites keep using
  # `BodgeHailo.NIF.fun/n` while the chip is selected at runtime.

  @funs [
    hailo_version: 0,
    device_architecture: 1,
    create_vdevice: 0,
    configure_network_group: 2,
    create_pipeline: 1,
    get_input_vstream_infos_from_ng: 1,
    get_output_vstream_infos_from_ng: 1,
    get_input_vstream_infos_from_pipeline: 1,
    get_output_vstream_infos_from_pipeline: 1,
    infer: 2,
    llm_create_vdevice: 0,
    llm_load: 3,
    llm_generate_default: 2,
    llm_generate: 9,
    llm_read_token: 2,
    llm_clear_context: 1,
    llm_fetch_logs: 2,
    llm_release: 1,
    llm_release_vdevice: 1,
    llm_tokenize: 2,
    llm_context_usage: 1,
    llm_max_context: 1,
    s2t_load: 2,
    s2t_generate: 6,
    s2t_segments: 6,
    s2t_release: 1
  ]

  for {name, arity} <- @funs do
    args = Macro.generate_arguments(arity, __MODULE__)

    # credo:disable-for-next-line Credo.Check.Readability.Specs
    def unquote(name)(unquote_splicing(args)) do
      apply(BodgeHailo.backend_module(), unquote(name), [unquote_splicing(args)])
    end
  end
end
