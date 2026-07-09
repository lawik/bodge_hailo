defmodule BodgeHailo.Speech2Text do
  @moduledoc """
  Speech-to-text (Whisper) with HailoRT GenAI, on the Hailo-10H.

  A Whisper HEF is loaded onto the device; audio goes in, text (or
  timestamped segments) comes out. The whole pipeline — tokenization, pre and
  post-processing — runs on the accelerator.

  ## Audio format

  Raw binary of **PCM float32** samples, normalized to `[-1.0, 1.0)`, **mono,
  16 kHz, little-endian**. Convert PCM16 with something like:

      f32 = for <<s::signed-16-little <- pcm16>>, into: <<>>, do: <<s / 32768 :: float-32-little>>

  ## Co-residency with an LLM

  The Hailo-10H can host an LLM and a Speech2Text model at the same time —
  they must share one GenAI vdevice (creating a second one fails with
  OUT_OF_PHYSICAL_DEVICES):

      {:ok, llm} = BodgeHailo.LLM.load(llm_hef)
      {:ok, s2t} = BodgeHailo.Speech2Text.load(whisper_hef, share: llm)
      {:ok, text} = BodgeHailo.Speech2Text.transcribe(s2t, audio)

  Standalone use (no LLM) just omits `:share` and gets its own vdevice.
  """

  alias BodgeHailo.NIF

  @enforce_keys [:vdevice, :ref]
  defstruct [:vdevice, :ref, :name]

  @type t :: %__MODULE__{}

  @tasks %{transcribe: 0, translate: 1}

  # Matches the C++ header's DEFAULT_GENERATE_ALL_TIMEOUT (10 minutes).
  @default_timeout 600_000

  @doc """
  Loads a Speech2Text (Whisper) model from a HEF file onto the device.

  Options:
    * `:share` - a `%BodgeHailo.LLM{}` (or raw GenAI vdevice reference) whose
      vdevice this model should share. Required to co-reside with an LLM;
      omit for standalone use (a fresh vdevice is created).

  Returns `{:ok, %BodgeHailo.Speech2Text{}}` or `{:error, reason}`.
  """
  @spec load(binary(), keyword()) :: {:ok, t()} | {:error, term()}
  def load(hef_path, opts \\ []) when is_binary(hef_path) do
    case Keyword.get(opts, :share) do
      nil -> load_standalone(hef_path)
      share -> load_shared(hef_path, shared_vdevice(share))
    end
  end

  # Standalone: create a fresh vdevice, and release it if the model fails to
  # load rather than holding the device until GC.
  defp load_standalone(hef_path) do
    with {:ok, vdevice} <- NIF.llm_create_vdevice() do
      case NIF.s2t_load(vdevice, hef_path) do
        {:ok, ref} ->
          {:ok, %__MODULE__{vdevice: vdevice, ref: ref, name: Path.basename(hef_path)}}

        {:error, _} = err ->
          _ = NIF.llm_release_vdevice(vdevice)
          err
      end
    end
  end

  # Shared: reuse a caller-owned vdevice (e.g. an LLM's) and never release it.
  defp load_shared(hef_path, vdevice) do
    with {:ok, ref} <- NIF.s2t_load(vdevice, hef_path) do
      {:ok, %__MODULE__{vdevice: vdevice, ref: ref, name: Path.basename(hef_path)}}
    end
  end

  defp shared_vdevice(%BodgeHailo.LLM{vdevice: vd}), do: vd
  defp shared_vdevice(vd) when is_reference(vd), do: vd

  @doc """
  Transcribes `audio` (see the module doc for the format) and returns the full
  text.

  Options:
    * `:language` - ISO-639-1 code (e.g. `"en"`, `"sv"`); omit to auto-detect
    * `:repetition_penalty` - float; omit for the model default
    * `:timeout` - overall timeout in ms (default #{@default_timeout})

  Returns `{:ok, text}` or `{:error, reason}`.
  """
  @spec transcribe(t(), binary(), keyword()) :: {:ok, binary()} | {:error, term()}
  def transcribe(%__MODULE__{} = s2t, audio, opts \\ []) when is_binary(audio),
    do: generate(s2t, audio, :transcribe, opts)

  @doc "Like `transcribe/3` but translates the speech to English."
  @spec translate(t(), binary(), keyword()) :: {:ok, binary()} | {:error, term()}
  def translate(%__MODULE__{} = s2t, audio, opts \\ []) when is_binary(audio),
    do: generate(s2t, audio, :translate, opts)

  @doc """
  Transcribes `audio` into timestamped segments. Accepts `transcribe/3`
  options plus `:task` (`:transcribe` | `:translate`).

  Returns `{:ok, [%{start_sec: float, end_sec: float, text: binary}]}`.
  """
  @spec segments(t(), binary(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def segments(%__MODULE__{ref: ref}, audio, opts \\ []) when is_binary(audio) do
    with {:ok, segs} <-
           NIF.s2t_segments(
             ref,
             audio,
             task_code(Keyword.get(opts, :task, :transcribe)),
             Keyword.get(opts, :language, ""),
             Keyword.get(opts, :repetition_penalty, 0.0) / 1,
             Keyword.get(opts, :timeout, @default_timeout)
           ) do
      {:ok,
       Enum.map(segs, fn {start_sec, end_sec, text} ->
         %{start_sec: start_sec, end_sec: end_sec, text: text}
       end)}
    end
  end

  @doc """
  Releases the model's device handles immediately (see `BodgeHailo.LLM.unload/1`
  for why explicit release matters). A vdevice shared with an LLM stays alive
  for the LLM. The struct must not be used afterwards.
  """
  @spec unload(t()) :: :ok
  def unload(%__MODULE__{ref: ref}) do
    _ = NIF.s2t_release(ref)
    :ok
  end

  defp generate(%__MODULE__{ref: ref}, audio, task, opts) do
    NIF.s2t_generate(
      ref,
      audio,
      task_code(task),
      Keyword.get(opts, :language, ""),
      Keyword.get(opts, :repetition_penalty, 0.0) / 1,
      Keyword.get(opts, :timeout, @default_timeout)
    )
  end

  defp task_code(task) do
    Map.get(@tasks, task) ||
      raise ArgumentError, "unknown task #{inspect(task)} (use :transcribe | :translate)"
  end
end
