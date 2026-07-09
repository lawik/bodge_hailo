defmodule BodgeHailo.Models do
  @moduledoc """
  Acquire HEF model files by downloading them to the device's writable storage.

  Models (especially LLM HEFs) are large and are **not** shipped in firmware.
  Download them at runtime onto a writable partition (`/data` on Nerves) and
  point `BodgeHailo.load/1` or `BodgeHailo.LLM.load/1` at the returned path.

      {:ok, path} = BodgeHailo.Models.download("https://hailo.../qwen2-1_5b.hef")
      {:ok, llm}  = BodgeHailo.LLM.load(path)

  The download directory defaults to `<data>/bodge_hailo/models` where `<data>` is
  `/data` on a Nerves device (falling back to the system temp dir off-device).
  Override with:

      config :bodge_hailo, model_dir: "/data/models"
  """

  require Logger

  @model_zoo_base "https://hailo-model-zoo.s3.eu-west-2.amazonaws.com/ModelZoo/Compiled"
  @genai_base "https://dev-public.hailo.ai"

  # Default model-zoo versions (bump as Hailo publishes newer ones). 8-series
  # vision HEFs live under the v2.x model zoo; Hailo-10H vision under v5.x.
  @zoo_version_8 "v2.17.0"
  @zoo_version_10h "v5.1.1"
  # GenAI (LLM / VLM / Whisper) HEFs are versioned separately on dev-public.
  @genai_version "v5.3.0"

  @doc """
  Returns the directory where models are stored, creating it if needed.
  """
  @spec dir() :: binary()
  def dir() do
    d = Application.get_env(:bodge_hailo, :model_dir, default_dir())
    File.mkdir_p!(d)
    d
  end

  @doc "Absolute path a model of the given `name` would live at (no download)."
  @spec path(binary()) :: binary()
  def path(name) when is_binary(name), do: Path.join(dir(), name)

  @doc "Lists downloaded model files (basenames) in the model dir."
  @spec list() :: [binary()]
  def list() do
    dir()
    |> File.ls!()
    |> Enum.reject(&String.ends_with?(&1, ".download"))
    |> Enum.sort()
  end

  @doc "Deletes a downloaded model by basename."
  @spec delete(binary()) :: :ok | {:error, term()}
  def delete(name) when is_binary(name), do: File.rm(path(name))

  @doc """
  Downloads a HEF (or any file) from `url` into the model directory.

  Options:
    * `:filename` - target basename (default: the URL's basename)
    * `:dir` - override the destination directory
    * `:force` - re-download even if the file already exists (default `false`)
    * `:sha256` - lowercase hex digest to verify the download against
    * `:timeout` - total request timeout in ms (default `3_600_000`, i.e. 1h)
    * `:insecure` - skip TLS certificate verification (default `false`)

  Streams straight to disk (via a `.download` temp file, atomically renamed on
  success), so multi-GB models don't sit in memory. Returns `{:ok, path}` or
  `{:error, reason}`. If the file already exists and `:force` is not set, it is
  returned as-is without re-downloading.
  """
  @spec download(binary(), keyword()) :: {:ok, binary()} | {:error, term()}
  def download(url, opts \\ []) when is_binary(url) do
    dest_dir = Keyword.get(opts, :dir, dir())
    File.mkdir_p!(dest_dir)

    filename = Keyword.get(opts, :filename) || url_basename(url)
    final = Path.join(dest_dir, filename)
    tmp = final <> ".download"

    if File.exists?(final) and not Keyword.get(opts, :force, false) do
      Logger.info("bodge_hailo: model already present at #{final}")
      {:ok, final}
    else
      _ = File.rm(tmp)
      Logger.info("bodge_hailo: downloading #{url} -> #{final}")

      with :ok <- fetch_to_file(url, tmp, opts),
           :ok <- verify_checksum(tmp, Keyword.get(opts, :sha256)) do
        File.rename!(tmp, final)
        Logger.info("bodge_hailo: downloaded #{final} (#{byte_size_h(final)})")
        {:ok, final}
      else
        {:error, reason} = err ->
          _ = File.rm(tmp)
          Logger.error("bodge_hailo: download failed: #{inspect(reason)}")
          err
      end
    end
  end

  @doc """
  URL of a compiled **vision** HEF in the public Hailo Model Zoo, for a specific
  device architecture (`:hailo8`, `:hailo8l`, `:hailo10h`, `:hailo15h`, ...).

  Pass `arch` from `BodgeHailo.device_architecture/0` to fetch the variant that
  matches the attached chip. `opts[:version]` overrides the model-zoo version.

      iex> BodgeHailo.Models.zoo_url("yolov8m", :hailo8l)
      "https://hailo-model-zoo.s3.eu-west-2.amazonaws.com/ModelZoo/Compiled/v2.17.0/hailo8l/yolov8m.hef"
  """
  @spec zoo_url(binary(), atom(), keyword()) :: binary()
  def zoo_url(model_name, arch, opts \\ []) when is_binary(model_name) and is_atom(arch) do
    version = opts[:version] || default_zoo_version(arch)
    "#{@model_zoo_base}/#{version}/#{device_slug(arch)}/#{ensure_hef(model_name)}"
  end

  @doc """
  URL of a compiled **GenAI** HEF (LLM / VLM / Whisper) for Hailo-10H. These are
  published separately from the vision model zoo, on `dev-public.hailo.ai` (not
  Hugging Face, which only hosts the source models). `opts[:version]` overrides.

      iex> BodgeHailo.Models.genai_url("Qwen2.5-1.5B-Instruct")
      "https://dev-public.hailo.ai/v5.3.0/blob/Qwen2.5-1.5B-Instruct.hef"
  """
  @spec genai_url(binary(), keyword()) :: binary()
  def genai_url(model_name, opts \\ []) when is_binary(model_name) do
    version = opts[:version] || @genai_version
    "#{@genai_base}/#{version}/blob/#{ensure_hef(model_name)}"
  end

  @doc """
  Detects the attached chip's architecture and downloads the matching vision HEF
  from the model zoo (combines `BodgeHailo.device_architecture/0`, `zoo_url/3`
  and `download/2`). Returns `{:ok, path}` or `{:error, reason}`.
  """
  @spec download_for_device(binary(), keyword()) :: {:ok, binary()} | {:error, term()}
  def download_for_device(model_name, opts \\ []) when is_binary(model_name) do
    with {:ok, arch} <- BodgeHailo.device_architecture() do
      model_name
      |> zoo_url(arch, opts)
      |> download(opts)
    end
  end

  @doc "Model-zoo device slug for an architecture atom (e.g. `:hailo8l` -> `\"hailo8l\"`)."
  @spec device_slug(atom()) :: binary()
  def device_slug(arch) when is_atom(arch), do: Atom.to_string(arch)

  # --- internals ---------------------------------------------------------

  defp default_zoo_version(:hailo10h), do: @zoo_version_10h
  defp default_zoo_version(_arch), do: @zoo_version_8

  defp ensure_hef(name) do
    if String.ends_with?(name, ".hef"), do: name, else: name <> ".hef"
  end

  defp fetch_to_file(url, tmp, opts) do
    _ = Application.ensure_all_started(:inets)
    _ = Application.ensure_all_started(:ssl)

    timeout = Keyword.get(opts, :timeout, 3_600_000)

    http_opts =
      [timeout: timeout, connect_timeout: 30_000, autoredirect: true] ++
        tls_http_opts(url, opts)

    request = {String.to_charlist(url), [{~c"user-agent", ~c"bodge_hailo"}]}

    case :httpc.request(:get, request, http_opts, stream: String.to_charlist(tmp)) do
      {:ok, :saved_to_file} ->
        :ok

      {:ok, {{_v, status, _reason}, _headers, _body}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # https URLs get peer verification against the system CA store unless
  # :insecure is set. http URLs need no TLS options.
  defp tls_http_opts(url, opts) do
    if String.starts_with?(url, "https://") do
      ssl =
        if Keyword.get(opts, :insecure, false) do
          [verify: :verify_none]
        else
          [
            verify: :verify_peer,
            cacerts: :public_key.cacerts_get(),
            depth: 4,
            customize_hostname_check: [
              match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
            ]
          ]
        end

      [ssl: ssl]
    else
      []
    end
  end

  defp verify_checksum(_path, nil), do: :ok

  defp verify_checksum(path, expected) when is_binary(expected) do
    actual =
      path
      |> File.stream!(2 * 1024 * 1024)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    if actual == String.downcase(expected) do
      :ok
    else
      {:error, {:checksum_mismatch, expected: expected, actual: actual}}
    end
  end

  defp url_basename(url) do
    url
    |> URI.parse()
    |> Map.get(:path, "")
    |> to_string()
    |> Path.basename()
    |> case do
      "" -> "model.hef"
      name -> name
    end
  end

  defp default_dir() do
    base = if File.dir?("/data"), do: "/data", else: System.tmp_dir!()
    Path.join([base, "bodge_hailo", "models"])
  end

  defp byte_size_h(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> "#{Float.round(size / 1_048_576, 1)} MiB"
      _ -> "?"
    end
  end
end
