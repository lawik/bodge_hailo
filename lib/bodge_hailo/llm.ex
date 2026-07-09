defmodule BodgeHailo.LLM do
  @moduledoc """
  Text generation with HailoRT GenAI large language models.

  This wraps the HailoRT GenAI LLM API: a HEF-packaged model is loaded onto the
  device, a prompt is submitted, and tokens are streamed back as they generate.

  > #### Hardware {: .info}
  >
  > LLM inference runs on a **Hailo-10H** (the HailoRT v5 / `:hailo10` backend).
  > The API is exposed on both backends for uniformity, but on a Hailo-8 the
  > calls fail at load time (no GenAI runtime). Select the backend with
  > `BodgeHailo.put_backend(:hailo10)` or `config :bodge_hailo, backend: :hailo10`.

  Models are not shipped in firmware — fetch a HEF onto the device's writable
  storage first with `BodgeHailo.Models` (e.g. `/data`), then load it:

      BodgeHailo.put_backend(:hailo10)
      {:ok, path} = BodgeHailo.Models.download("https://.../qwen2-1_5b.hef")
      {:ok, llm} = BodgeHailo.LLM.load(path)

      # Collect the whole completion:
      {:ok, text} = BodgeHailo.LLM.generate(llm, "Hello, who are you?")

      # Or stream tokens as they arrive:
      BodgeHailo.LLM.stream(llm, "Write a haiku about the sea")
      |> Stream.each(&IO.write/1)
      |> Stream.run()
  """

  alias BodgeHailo.NIF

  @enforce_keys [:vdevice, :ref]
  defstruct [:vdevice, :ref, :name]

  @type t :: %__MODULE__{}

  # Sampling defaults, applied when the caller passes `params:` but omits keys.
  @default_params %{
    temperature: 0.7,
    top_p: 0.9,
    top_k: 40,
    frequency_penalty: 0.0,
    max_generated_tokens: 512,
    do_sample: true,
    seed: 0
  }

  @default_read_timeout 10_000

  # hailo_log_type_t: which on-chip log buffer to fetch.
  @log_types %{runtime: 0, system_control: 1, nnc: 2}

  @doc """
  Loads an LLM model from a HEF file onto the device.

  Options:
    * `:lora` - name of a LoRA adapter to activate (default `""`, none)

  Returns `{:ok, %BodgeHailo.LLM{}}` or `{:error, reason}`.
  """
  @spec load(binary(), keyword()) :: {:ok, t()} | {:error, term()}
  def load(hef_path, opts \\ []) when is_binary(hef_path) do
    lora = Keyword.get(opts, :lora, "")

    with {:ok, vdevice} <- NIF.llm_create_vdevice() do
      case NIF.llm_load(vdevice, hef_path, lora) do
        {:ok, ref} ->
          {:ok, %__MODULE__{vdevice: vdevice, ref: ref, name: Path.basename(hef_path)}}

        {:error, _} = err ->
          # Release the vdevice now rather than when the ref happens to be
          # GC'd — a lingering handle keeps the single physical device
          # acquired and later creates fail with OUT_OF_PHYSICAL_DEVICES.
          _ = NIF.llm_release_vdevice(vdevice)
          err
      end
    end
  end

  @doc """
  Releases the model's device handles immediately.

  NIF resources are only freed when the BEAM garbage-collects the references,
  which in a long-lived owner process can be arbitrarily late — and while a
  handle lingers, the physical device stays acquired and any new `load/2`
  fails with OUT_OF_PHYSICAL_DEVICES. Whoever holds the `%BodgeHailo.LLM{}`
  (typically a GenServer keeping the model resident) should call this before
  loading a different model or dropping the struct. The struct must not be
  used afterwards. Safe to call more than once.
  """
  @spec unload(t()) :: :ok
  def unload(%__MODULE__{vdevice: vdevice, ref: ref}) do
    _ = NIF.llm_release(ref)
    _ = NIF.llm_release_vdevice(vdevice)
    :ok
  end

  @doc """
  Generates a completion for `prompt` and returns the full text.

  Options:
    * `:params` - a map/keyword of sampling parameters (see "Sampling
      parameters" below). When omitted, the model's own default generator
      parameters are used.
    * `:timeout` - per-token read timeout in milliseconds (default #{@default_read_timeout}).

  ## Sampling parameters

  `#{inspect(Map.keys(@default_params))}`. Any subset may be given; the rest
  fall back to #{inspect(@default_params)}.

  Returns `{:ok, text}` or `{:error, reason}`.
  """
  @spec generate(t(), binary(), keyword()) :: {:ok, binary()} | {:error, term()}
  def generate(%__MODULE__{} = llm, prompt, opts \\ []) when is_binary(prompt) do
    with {:ok, completion} <- start(llm, prompt, opts) do
      {:ok, read_all(completion, read_timeout(opts), [])}
    end
  end

  @doc """
  Streams the completion for `prompt` as a lazy `Stream` of token binaries.

  Accepts the same options as `generate/2`. The stream ends when the model
  signals completion (max tokens reached or logical end). Enumeration errors
  raise, so wrap in a task/try if you need to trap device failures.

      BodgeHailo.LLM.stream(llm, "Tell me a joke")
      |> Enum.each(&IO.write/1)
  """
  @spec stream(t(), binary(), keyword()) :: Enumerable.t()
  def stream(%__MODULE__{} = llm, prompt, opts \\ []) when is_binary(prompt) do
    timeout = read_timeout(opts)

    Stream.resource(
      fn ->
        case start(llm, prompt, opts) do
          {:ok, completion} -> completion
          {:error, reason} -> raise "BodgeHailo.LLM.stream failed to start: #{inspect(reason)}"
        end
      end,
      fn
        :done ->
          {:halt, :done}

        completion ->
          case NIF.llm_read_token(completion, timeout) do
            {:ok, token, :generating} -> {[token], completion}
            # Emit the final token, then halt on the next iteration.
            {:ok, token, _end_status} -> {[token], :done}
            {:error, reason} -> raise "BodgeHailo.LLM.stream read failed: #{inspect(reason)}"
          end
      end,
      fn _ -> :ok end
    )
  end

  @doc """
  Clears the model's on-device conversation context, so the next generation
  starts from a blank slate. HailoRT keeps context (prior prompts, tool calls)
  between generations; clearing makes each turn isolated. Must not be called
  while a generation is in progress.

  Returns `:ok` or `{:error, reason}`. Only supported on HailoRT 5.x
  (Hailo-10H); on the 4.x runtime it returns an error.
  """
  @spec clear_context(t()) :: :ok | {:error, term()}
  def clear_context(%__MODULE__{ref: ref}), do: NIF.llm_clear_context(ref)

  @doc """
  Tokenizes `text` with the model's own on-device tokenizer and returns the
  token ids. `length(ids)` is the text's exact token cost for this model —
  use it to keep a prompt inside the context budget before generating.
  Hailo-10H / HailoRT 5.x only.
  """
  @spec tokenize(t(), binary()) :: {:ok, [integer()]} | {:error, term()}
  def tokenize(%__MODULE__{ref: ref}, text) when is_binary(text),
    do: NIF.llm_tokenize(ref, text)

  @doc "Token count of `text` for this model (see `tokenize/2`)."
  @spec count_tokens(t(), binary()) :: {:ok, non_neg_integer()} | {:error, term()}
  def count_tokens(%__MODULE__{} = llm, text) when is_binary(text) do
    with {:ok, ids} <- tokenize(llm, text), do: {:ok, length(ids)}
  end

  @doc """
  The model's context budget: `capacity` (fixed at HEF compile time), `used`
  (tokens currently in the on-device context — inputs plus generated,
  accumulated until `clear_context/1`), and `remaining`.

      {:ok, %{used: 132, capacity: 2048, remaining: 1916}} = BodgeHailo.LLM.context(llm)
  """
  @spec context(t()) ::
          {:ok, %{used: non_neg_integer(), capacity: non_neg_integer(), remaining: integer()}}
          | {:error, term()}
  def context(%__MODULE__{ref: ref}) do
    with {:ok, used} <- NIF.llm_context_usage(ref),
         {:ok, capacity} <- NIF.llm_max_context(ref) do
      {:ok, %{used: used, capacity: capacity, remaining: capacity - used}}
    end
  end

  @doc """
  Fetches the Hailo device's on-chip firmware logs. When an `LLM::create` fails
  with a generic status, libhailort logs the real reason to the device's own
  log (it literally tells you to "check device logs"); this reads it back.

  `source` is a loaded `%BodgeHailo.LLM{}` or a raw GenAI vdevice reference (from
  `BodgeHailo.NIF.llm_create_vdevice/0`). `type` is `:runtime` (default),
  `:system_control`, or `:nnc`. Returns `{:ok, text}` or `{:error, reason}`.
  Hailo-10H / HailoRT 5.x only.
  """
  @spec fetch_logs(t() | reference(), :runtime | :system_control | :nnc) ::
          {:ok, binary()} | {:error, term()}
  def fetch_logs(source, type \\ :runtime)
  def fetch_logs(%__MODULE__{vdevice: vd}, type), do: fetch_logs(vd, type)

  def fetch_logs(vdevice, type) when is_reference(vdevice),
    do: NIF.llm_fetch_logs(vdevice, log_type_code(type))

  @doc """
  Attempts to load `hef_path` and, whatever the outcome, pulls all three
  on-device log buffers so a failed load can be explained. Reuses one vdevice
  for the attempt and the fetch. Options: `:lora` (default `""`).

      BodgeHailo.put_backend(:hailo10)
      BodgeHailo.LLM.diagnose_load("/data/bodge_hailo/models/Qwen3-1.7B-Instruct.hef")
  """
  @spec diagnose_load(binary(), keyword()) :: map()
  def diagnose_load(hef_path, opts \\ []) when is_binary(hef_path) do
    lora = Keyword.get(opts, :lora, "")

    case NIF.llm_create_vdevice() do
      {:ok, vd} ->
        result = %{
          load: NIF.llm_load(vd, hef_path, lora),
          runtime: fetch_logs(vd, :runtime),
          system_control: fetch_logs(vd, :system_control),
          nnc: fetch_logs(vd, :nnc)
        }

        # A successful load's LLM ref is discarded here (this is a diagnostic,
        # not a way to obtain a handle), so release the device either way.
        case result.load do
          {:ok, ref} -> _ = NIF.llm_release(ref)
          _ -> :ok
        end

        _ = NIF.llm_release_vdevice(vd)
        result

      {:error, _} = err ->
        %{load: err, runtime: err, system_control: err, nnc: err}
    end
  end

  defp log_type_code(type) do
    Map.get(@log_types, type) ||
      raise ArgumentError,
            "unknown log type #{inspect(type)} (use :runtime | :system_control | :nnc)"
  end

  @doc """
  Starts a generation and returns the raw completion reference for manual
  token pumping via `read_token/2`. Prefer `generate/3` or `stream/3`.

  By default the on-device context is cleared first so the generation is
  isolated (single-shot, blank context). Pass `clear: false` to keep the
  accumulated context for a multi-turn conversation.
  """
  @spec start(t(), binary(), keyword()) :: {:ok, reference()} | {:error, term()}
  def start(%__MODULE__{ref: ref}, prompt, opts \\ []) when is_binary(prompt) do
    with :ok <- maybe_clear(ref, opts) do
      case Keyword.get(opts, :params) do
        nil ->
          NIF.llm_generate_default(ref, prompt)

        params ->
          p = Map.merge(@default_params, Map.new(params))

          NIF.llm_generate(
            ref,
            prompt,
            p.temperature / 1,
            p.top_p / 1,
            p.top_k,
            p.frequency_penalty / 1,
            p.max_generated_tokens,
            p.do_sample,
            p.seed
          )
      end
    end
  end

  # Clear the context before generating unless the caller opts out. Keeps every
  # generation isolated by default.
  defp maybe_clear(ref, opts) do
    if Keyword.get(opts, :clear, true) do
      NIF.llm_clear_context(ref)
    else
      :ok
    end
  end

  @doc """
  Reads the next token from a completion started with `start/3`.

  Returns `{:ok, token, status}` where status is `:generating`,
  `:max_tokens_reached`, or `:logical_end`; or `{:error, reason}`.
  """
  @spec read_token(reference(), timeout()) ::
          {:ok, binary(), atom()} | {:error, term()}
  def read_token(completion, timeout \\ @default_read_timeout) do
    NIF.llm_read_token(completion, timeout)
  end

  defp read_all(completion, timeout, acc) do
    case NIF.llm_read_token(completion, timeout) do
      {:ok, token, :generating} ->
        read_all(completion, timeout, [token | acc])

      {:ok, token, _end_status} ->
        IO.iodata_to_binary(Enum.reverse([token | acc]))

      {:error, _reason} ->
        # Return what we have so far on a mid-stream error.
        IO.iodata_to_binary(Enum.reverse(acc))
    end
  end

  defp read_timeout(opts), do: Keyword.get(opts, :timeout, @default_read_timeout)
end
