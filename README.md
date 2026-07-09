# BodgeHailo

Elixir library for interfacing with [Hailo AI accelerators](https://hailo.ai/) via a NIF backed by the HailoRT C++ SDK. It builds one shared object per configured backend so the active chip (Hailo-8 / Hailo-10H) can be selected at runtime, and exposes vision inference (Nx), GenAI LLM, and Speech2Text (Whisper).

## Credit

**BodgeHailo is a fork of [`nx_hailo`](https://github.com/vittoriabitton/nx_hailo) by Paulo Valente and Vittoria Bitton**, which is the foundation this builds on. All of the hard HailoRT/NIF work originates there. `nx_hailo` is MIT licensed and that license and copyright are retained here (see [`LICENSE`](LICENSE)).

This fork ("bodge" = a rough-and-ready hack) adds runtime hailo8/hailo10 backend selection, GenAI LLM and Speech2Text support, and Nerves packaging tweaks. If you want the upstream, canonical library, use `nx_hailo`.

## Installation

```elixir
{:bodge_hailo, github: "lawik/bodge_hailo"}
```

## Requirements

HailoRT is needed both to **build** and to **run** the NIF.

**Build time** — the NIF compiles against `hailo/hailort.hpp` and links `-lhailort`:

- **Hailo-8 / 8L / 8R**: HailoRT 4.x (`hailo8` branch of the [hailort repo](https://github.com/hailo-ai/hailort)) builds `libbodge_hailo8.so`.
- **Hailo-10H / 15**: HailoRT 5.x (master) builds `libbodge_hailo10.so`.
- See <https://hailo.ai/developer-zone/software-downloads/> for official packages.

Point each backend at its staged SDK (set one or both; building both lets the chip be chosen at runtime):

```elixir
config :bodge_hailo,
  hailo8_include_dir:  ".../include",  hailo8_lib_dir:  ".../lib",
  hailo10_include_dir: ".../include",  hailo10_lib_dir: ".../lib"
```

**Runtime** — `libhailort.so` (matching major, 4.x or 5.x) must be loadable on the device. The NIF loads it via `dlopen` before loading itself, from the backend's runtime lib dir when set:

```elixir
config :bodge_hailo,
  # a path string, or {:priv, otp_app, subdir} resolved against that app's priv
  hailo8_runtime_lib_dir:  {:priv, :nbpr_hailo8, "runtime/lib"},
  hailo10_runtime_lib_dir: "/usr/lib"
```

With no runtime lib dir set, `libhailort.so` must already be on the default loader path.

**Host without the SDK** — the NIF build is skipped (a no-op) so the Elixir compiles and the linters/tests run; the stubs raise `:nif_not_loaded` if called.

Elixir `~> 1.18` / compatible OTP.

## Getting Models

Models are **not** shipped in firmware `priv/` — HEFs (especially LLMs) are large, and on a Nerves device `priv/` is read-only. Download them at runtime to a writable dir with `BodgeHailo.Models`, and let the library fetch the HEF that matches the attached chip:

```elixir
# Auto-detect Hailo-8 vs Hailo-8L (etc.) and fetch the matching vision HEF
{:ok, hef}   = BodgeHailo.Models.download_for_device("yolov8m")
{:ok, model} = BodgeHailo.load(hef)

# ...or resolve the variant yourself
{:ok, arch}  = BodgeHailo.device_architecture()      # => {:ok, :hailo8l}
url          = BodgeHailo.Models.zoo_url("yolov8m", arch)
{:ok, hef}   = BodgeHailo.Models.download(url)
```

`download/2` streams to `<data>/bodge_hailo/models` (`/data` on Nerves, the system temp dir off-device; override with `config :bodge_hailo, model_dir: ...` or the `:dir` option), optionally verifies a `:sha256`, and skips the download if the file is already present. See also `Models.dir/0`, `path/1`, `list/0`, `delete/1`.

### Picking the right variant

`hailo8` and `hailo8l` HEFs are **separate compilations** and are not interchangeable, but the two chips share the `hailo` PCI driver, so `detected_chips/0` can't tell them apart. `BodgeHailo.device_architecture/0` asks HailoRT directly and returns `:hailo8`, `:hailo8l`, `:hailo10h`, `:hailo15h`, etc. — use it (or `Models.download_for_device/2`, which calls it for you) to select the matching HEF.

### Official HEF URLs

**Vision** (detection, pose, segmentation, ...) — public [Hailo Model Zoo](https://github.com/hailo-ai/hailo_model_zoo) S3 bucket, one directory per device variant:

```
https://hailo-model-zoo.s3.eu-west-2.amazonaws.com/ModelZoo/Compiled/<version>/<device>/<model>.hef
```

| Chip | `<device>` | `<version>` (at time of writing) | HailoRT |
|---|---|---|---|
| Hailo-8 | `hailo8` | `v2.17.0` | 4.x |
| Hailo-8L | `hailo8l` | `v2.17.0` | 4.x |
| Hailo-10H | `hailo10h` | `v5.1.1` | 5.x |
| Hailo-15H / 15M | `hailo15h` / `hailo15m` | `v2.17.0` | 4.x |

Match `<version>` to your `hailortcli --version`; the per-device model lists live in the [model-zoo docs](https://github.com/hailo-ai/hailo_model_zoo/tree/master/docs/public_models). `BodgeHailo.Models.zoo_url/3` builds these (its defaults track the versions above; override with `:version`).

**GenAI** (LLM / VLM / Whisper, Hailo-10H) — published **separately** on `dev-public.hailo.ai`. Note the Hugging Face links in the GenAI repo point at the *source* models, **not** the compiled HEFs:

```
https://dev-public.hailo.ai/<version>/blob/<Model>.hef
```

e.g. `.../v5.3.0/blob/Qwen2.5-1.5B-Instruct.hef`, `Llama3.2-1B-Instruct.hef`, `DeepSeek-R1-Distill-Qwen-1.5B.hef`, `Whisper-Base.hef`. The full catalogue (exact names + versions) is the [`hailo_model_zoo_genai`](https://github.com/hailo-ai/hailo_model_zoo_genai/blob/main/docs/MODELS.rst) repo (which also ships Hailo-Ollama, an Ollama-compatible puller, and a Developer Zone `.deb`). `BodgeHailo.Models.genai_url/2` builds these.

For a runnable YOLOv8 example see [`livebooks/download_models.livemd`](livebooks/download_models.livemd).

## Livebooks

The livebooks in `livebooks/` run against an Elixir node on the device with the Hailo hardware (Livebook **Attached Node** runtime). Start the node with `./scripts/start_node.exs` (auto-detects the `eth0` IP; pass `--node-ip` otherwise), then connect Livebook to the printed node name and cookie.

- [`livebooks/download_models.livemd`](livebooks/download_models.livemd) — downloads a `.hef` model and generates the COCO labels (target dir via `DOWNLOAD_DIR`)
- [`livebooks/remote_device_inference.livemd`](livebooks/remote_device_inference.livemd) — runs YOLOv8 inference from the camera

## Usage

```elixir
# Select a backend (or let it auto-detect the present chip)
BodgeHailo.put_backend(:hailo8)

# Fetch a model to a writable dir, then load it and run inference through a parser
{:ok, hef} = BodgeHailo.Models.download("https://.../yolov8m.hef")
{:ok, model} = BodgeHailo.load(hef)

{:ok, results} =
  BodgeHailo.infer(model, %{"images" => input_tensor}, BodgeHailo.Parsers.YoloV8,
    key: "output_layer", classes: coco_classes)
```

See [`examples/nerves_example`](examples/nerves_example) for a full Nerves project.

## License

MIT, inherited from `nx_hailo`. See [`LICENSE`](LICENSE).
