defmodule BodgeHailo.MixProject do
  use Mix.Project

  @app :bodge_hailo
  @version "0.1.0"

  def project do
    [
      app: @app,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      compilers: [:elixir_make] ++ Mix.compilers(),
      make_env: &make_env/0
    ]
  end

  # bodge_hailo builds one shared object per configured backend so the active chip
  # can be selected at runtime (see BodgeHailo). Configure the staged HailoRT SDK
  # dirs per backend:
  #
  #     config :bodge_hailo,
  #       hailo8_include_dir:  ".../nbpr_hailo8/.../staging/usr/include",
  #       hailo8_lib_dir:      ".../nbpr_hailo8/.../staging/usr/lib",
  #       hailo10_include_dir: ".../nbpr_hailo10/.../staging/usr/include",
  #       hailo10_lib_dir:     ".../nbpr_hailo10/.../staging/usr/lib"
  #
  # The legacy single-backend config (`:target` + `:hailort_include_dir` /
  # `:hailort_lib_dir`) still works and maps onto the matching backend.
  defp make_env do
    get = &Application.get_env(:bodge_hailo, &1)
    legacy_target = get.(:target)
    legacy_inc = get.(:hailort_include_dir)
    legacy_lib = get.(:hailort_lib_dir)

    legacy = fn chip, dir -> if legacy_target == chip, do: dir, else: nil end

    %{
      "MIX_BUILD_EMBEDDED" => "#{Mix.Project.config()[:build_embedded]}",
      "FINE_INCLUDE_DIR" => Fine.include_dir()
    }
    |> maybe_put("HAILORT8_INCLUDE_DIR", get.(:hailo8_include_dir) || legacy.("hailo8", legacy_inc))
    |> maybe_put("HAILORT8_LIB_DIR", get.(:hailo8_lib_dir) || legacy.("hailo8", legacy_lib))
    |> maybe_put("HAILORT10_INCLUDE_DIR", get.(:hailo10_include_dir) || legacy.("hailo10", legacy_inc))
    |> maybe_put("HAILORT10_LIB_DIR", get.(:hailo10_lib_dir) || legacy.("hailo10", legacy_lib))
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      # :inets/:ssl/:public_key power BodgeHailo.Models HEF downloads over HTTPS.
      extra_applications: [:logger, :runtime_tools, :inets, :ssl, :public_key]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:nx, "~> 0.11"},
      {:elixir_make, "~> 0.6", runtime: false},
      {:fine, "~> 0.1.0", runtime: false}
    ]
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value) when is_binary(value), do: Map.put(map, key, value)
  defp maybe_put(map, key, value) when is_list(value), do: Map.put(map, key, to_string(value))

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get"]
    ]
  end
end
