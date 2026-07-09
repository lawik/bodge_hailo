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

Models are **not** shipped in firmware `priv/` — HEFs (especially LLMs) are large, and on a Nerves device `priv/` is read-only. Download them at runtime to a writable dir with `BodgeHailo.Models`:

```elixir
{:ok, hef} = BodgeHailo.Models.download("https://.../yolov8m.hef")
{:ok, model} = BodgeHailo.load(hef)
```

`download/2` streams to `<data>/bodge_hailo/models` (`/data` on Nerves, the system temp dir off-device; override with `config :bodge_hailo, model_dir: ...` or the `:dir` option), optionally verifies a `:sha256`, and skips the download if the file is already present. See also `Models.dir/0`, `path/1`, `list/0`, `delete/1`.

Compiled **vision** HEFs come from the public [Hailo Model Zoo](https://github.com/hailo-ai/hailo_model_zoo) S3 bucket, which offers stable per-version URLs:

```
https://hailo-model-zoo.s3.eu-west-2.amazonaws.com/ModelZoo/Compiled/<version>/<device>/<model>.hef
```

(match the version to `hailortcli --version`). **LLM / Speech2Text** HEFs for Hailo-10 are not in that bucket — get them from the Hailo Developer Zone or Hugging Face. For a runnable YOLOv8 example see [`livebooks/download_models.livemd`](livebooks/download_models.livemd).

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
