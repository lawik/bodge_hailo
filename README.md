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

- **HailoRT** must be available at build time (the NIF links `-lhailort` and includes `hailo/hailort.hpp`):
  - **Hailo-8 / 8L / 8R**: HailoRT 4.x (`hailo8` branch of the [hailort repo](https://github.com/hailo-ai/hailort)) builds `libbodge_hailo8.so`.
  - **Hailo-10H / 15**: HailoRT 5.x (master) builds `libbodge_hailo10.so`.
  - See <https://hailo.ai/developer-zone/software-downloads/> for official packages.
- Point each backend at its staged SDK via config (set one or both; both lets the chip be chosen at runtime):

  ```elixir
  config :bodge_hailo,
    hailo8_include_dir:  ".../include",  hailo8_lib_dir:  ".../lib",
    hailo10_include_dir: ".../include",  hailo10_lib_dir: ".../lib"
  ```

  The legacy single-backend config (`:target` + `:hailort_include_dir` / `:hailort_lib_dir`) still works and maps onto the matching backend.
- **On a plain host without the SDK the NIF build is skipped** (a no-op) so the Elixir compiles and the linters/tests run; the NIF stubs raise `:nif_not_loaded` if actually called. A device build sets the `HAILORTx` dirs and compiles the backends.
- Elixir `~> 1.18` / compatible OTP.

## Getting Models

You need a compiled `.hef` file in `priv/` before running inference. Pre-compiled HEFs live in the [Hailo Model Zoo](https://github.com/hailo-ai/hailo_model_zoo):

```
https://hailo-model-zoo.s3.eu-west-2.amazonaws.com/ModelZoo/Compiled/<version>/<device>/<model>.hef
```

Use the model-zoo version matching your HailoRT version (`hailortcli --version`). For a runnable example that downloads YOLOv8m and the COCO labels, see [`livebooks/download_models.livemd`](livebooks/download_models.livemd).

## Livebooks

The livebooks in `livebooks/` run against an Elixir node on the device with the Hailo hardware (Livebook **Attached Node** runtime). Start the node with `./scripts/start_node.exs` (auto-detects the `eth0` IP; pass `--node-ip` otherwise), then connect Livebook to the printed node name and cookie.

- [`livebooks/download_models.livemd`](livebooks/download_models.livemd) — downloads a `.hef` model and COCO labels to `priv/`
- [`livebooks/remote_device_inference.livemd`](livebooks/remote_device_inference.livemd) — runs YOLOv8 inference from the camera

## Usage

```elixir
# Select a backend (or let it auto-detect the present chip)
BodgeHailo.put_backend(:hailo8)

# Load a model and run inference through an output parser
{:ok, model} = BodgeHailo.load("priv/yolov8m.hef")

{:ok, results} =
  BodgeHailo.infer(model, %{"images" => input_tensor}, BodgeHailo.Parsers.YoloV8,
    key: "output_layer", classes: coco_classes)
```

See [`examples/nerves_example`](examples/nerves_example) for a full Nerves project.

## License

MIT, inherited from `nx_hailo`. See [`LICENSE`](LICENSE).
