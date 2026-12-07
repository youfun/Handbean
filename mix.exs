defmodule Handbean.MixProject do
  use Mix.Project

  @version_file Path.expand("version.properties", __DIR__)
  @external_resource @version_file
  @version @version_file
           |> File.read!()
           |> String.split("\n", trim: true)
           |> Map.new(fn line ->
             [key, value] = String.split(line, "=", parts: 2)
             {key, String.trim(value)}
           end)
           |> Map.fetch!("version")

  def project do
    [
      app: :handbean,
      version: @version,
      elixir: ">= 1.20.0-rc.5 and < 1.21.0",
      source_url: "https://github.com/youfun/Handbean",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      releases: releases(),
      compilers: [:elixir_make, :phoenix_live_view] ++ Mix.compilers(),
      make_clean: ["clean"],
      listeners: [Phoenix.CodeReloader],
      package: [
        # Hex and other source packages stay FSL. An iOS binary that
        # statically links iSH is a separate GPLv3 distribution; see LICENSE.iOS.
        licenses: ["FSL-1.1-ALv2"],
        links: %{"GitHub" => "https://github.com/youfun/Handbean"}
      ]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Handbean.Application, []},
      extra_applications: [:logger, :runtime_tools, :castore],
      # Mob flattens Hex apps onto `-pa`; `:castore` then is not an OTP lib
      # and `ensure_all_started(:handbean)` must not abort boot. Probe loads the
      # Mozilla bundle from `priv/cacerts.pem` instead. `:ghostty` and
      # `:whisper_cpp` are optional library apps loaded on demand.
      optional_applications: [:castore, :ghostty, :whisper_cpp]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test, "test.quality": :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:phoenix, "~> 1.8.9"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.14"},
      {:ecto_sqlite3, ">= 0.0.0"},
      {:error_tracker, "~> 0.9"},
      {:tz, "~> 0.28"},
      {:phoenix_html, "~> 4.1"},
      {:file_system, "~> 1.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:phoenix_live_view, "~> 1.2.0"},
      {:lazy_html, "~> 0.1.13", only: :test},
      {:phoenix_test, "~> 0.12.0", only: :test, runtime: false},
      {:req, "~> 0.7.4"},
      {:mint, "~> 1.11"},
      {:castore, "~> 1.0"},
      {:floki, "~> 0.38.4"},
      {:earmark_parser, "~> 1.4.46"},
      {:saxy, "~> 1.6.0"},
      {:handbean_pdf_parser, path: "vendor/handbean_pdf_parser"},
      {:llm_db, "~> 2026.10.5"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:websockex, "~> 0.5.1"},
      {:dns_cluster, "~> 0.3.1"},
      {:bandit, "~> 1.14"},
      {:rustler_precompiled, "~> 0.10", override: true, optional: true, runtime: false},

      # 程序依赖图 / 发布安全检查
      {:reach, "~> 2.6", only: [:dev, :test], runtime: false},

      # 代码质量分析
      {:credence, "~> 0.8.1", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.4.1", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},

      # ETS-based fuzzy file search engine
      {:ex_fff, path: "ex_fff"},

      # i18n / 多语言支持
      {:gettext, "~> 1.0"},
      {:elixir_make, "~> 0.9", runtime: false}
    ] ++ maybe_ghostty() ++ maybe_whisper_cpp()
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "test"],
      "test.quality": ["run test/support/credence_check.exs"],
      "assets.setup": ["cmd npm ci", "esbuild.install --if-missing"],
      "assets.build": ["esbuild handbean"],
      "assets.deploy": ["phx.digest.clean --all", "esbuild handbean --minify", "phx.digest"]
    ]
  end

  defp maybe_whisper_cpp do
    architecture = List.to_string(:erlang.system_info(:system_architecture))

    supported? =
      String.starts_with?(architecture, "aarch64-apple-darwin") or
        ((String.starts_with?(architecture, "aarch64-") or
            String.starts_with?(architecture, "x86_64-")) and
           String.ends_with?(architecture, "-linux-gnu"))

    if supported?,
      do: [{:whisper_cpp, "~> 0.5.0", optional: true, runtime: false, targets: :host}],
      else: []
  end

  # The upgrade branch has no precompiled release; build its pinned engine.
  defp maybe_ghostty do
    [
      {:ghostty,
       git: "https://github.com/youfun/ghostty_ex.git",
       branch: "upgrade/ghostty-22fa134",
       compile: ghostty_compile_command(),
       optional: true,
       runtime: false,
       targets: :host},
      {:zigler, "~> 0.16.0", runtime: false, optional: true, targets: :host}
    ]
  end

  defp ghostty_compile_command do
    if match?({:win32, _}, :os.type()) do
      ~s(powershell -NoProfile -ExecutionPolicy Bypass -File "#{__DIR__}/scripts/compile_ghostty.ps1")
    else
      ~s(bash "#{__DIR__}/scripts/compile_ghostty.sh")
    end
  end

  # Phoenix release 配置（常规 OTP release，含 ERTS）。
  # Unix 包用 tar.gz，Windows 包用 zip；两边的启动脚本都打进 release。
  defp releases do
    [
      handbean: [
        include_erts: true,
        include_executables_for: [:unix, :windows],
        applications: release_applications(),
        steps: [:assemble, &prune_build_only_apps/1]
      ]
    ]
  end

  # Build-time/documentation apps pulled transitively by ghostty and whisper_cpp
  # are never called at runtime. Mark them :none so they are never loaded or
  # started, and prune their directories (~36 MB) after assembly. :inets is kept
  # as :load so :httpd_util stays callable without starting its supervisor.
  @release_excluded_apps [
    :ex_doc,
    :json_codec,
    :json_spec,
    :makeup,
    :makeup_elixir,
    :makeup_erlang,
    :nimble_parsec,
    :oxc,
    :protoss,
    :rustler_precompiled,
    :zig_doc,
    :zig_parser,
    :zigler,
    :zigler_precompiled
  ]

  defp release_applications do
    build_lib = Path.join(Mix.Project.build_path(), "lib")

    excluded =
      for app <- @release_excluded_apps,
          File.dir?(Path.join(build_lib, Atom.to_string(app))),
          do: {app, :none}

    loaded =
      for app <- [:ghostty, :whisper_cpp],
          File.dir?(Path.join(build_lib, Atom.to_string(app))),
          do: {app, :load}

    excluded ++ loaded ++ [inets: :load]
  end

  defp prune_build_only_apps(%Mix.Release{} = release) do
    lib_dir = Path.join(release.path, "lib")

    for app <- @release_excluded_apps,
        props when is_list(props) <- [Map.get(release.applications, app)],
        vsn when is_list(vsn) <- [Keyword.get(props, :vsn)] do
      File.rm_rf!(Path.join(lib_dir, "#{app}-#{vsn}"))
    end

    release
  end
end
