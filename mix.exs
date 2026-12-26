defmodule AwsSsoConfigGenerator.MixProject do
  use Mix.Project

  def project do
    [
      app: :aws_sso_config_generator,
      version: "0.4.4-rc.1",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: releases(),
      escript: [main_module: AwsSsoConfigGenerator]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    applications = [
      extra_applications: [:logger]
    ]

    if Application.get_env(:aws_sso_config_generator, :burrito) === true do
      applications ++ [mod: {AwsSsoConfigGenerator, []}]
    else
      applications
    end
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # {:nimble_options, "~> 1.0"},
      # {:nimble_options, "~> 1.0", [env: :dev, path: "/Users/dj_goku/dev/github/djgoku/nimble_options", override: true]},
      # {:timex, "~> 3.0"},
      {:assent, "~> 0.3"},
      {:burrito, "~> 1.6"},
      # {:aws, "~> 1.0.0", path: "./deps/aws"},
      {:aws, "~> 1.0.15"},
      {:hackney, "~> 4.5"},
      {:prompt, "~> 0.10.0"},
      {:plug, "~> 1.15"},
      {:bandit, "~> 1.4"}
    ]
  end

  def releases do
    [
      aws_sso_config_generator: [
        steps: [:assemble, &Burrito.wrap/1],
        burrito: [
          targets: [
            # Burrito is archived and its server has no Erlang after 29.1, so
            # these runtimes are ours: scripts/build-linux-erts.sh and
            # scripts/fetch-macos-erts.sh put them in burrito_erts/.
            linux: [os: :linux, cpu: :x86_64, custom_erts: own_erts("linux")],
            linux_aarch64: [os: :linux, cpu: :aarch64, custom_erts: own_erts("linux_aarch64")],
            # macos (Intel/x86_64) is deprecated and will stop being built in a
            # future release; Apple has moved to Apple Silicon (macos_m1).
            macos: [os: :darwin, cpu: :x86_64, custom_erts: own_erts("macos")],
            macos_m1: [os: :darwin, cpu: :aarch64] ++ host_custom_erts(:darwin, :aarch64),
            windows: [os: :windows, cpu: :x86_64]
          ],
          extra_steps: [fetch: [post: [AwsSsoConfigGenerator.MuslRuntime]]]
        ]
      ]
    ]
  end

  defp own_erts(target), do: Path.expand("burrito_erts/#{target}.tar.gz", __DIR__)

  # Reuse the mise-installed OTP for Burrito's ERTS instead of downloading one
  # from Burrito's CDN. Restricted to darwin targets built on a matching darwin
  # host, because it can't stand in for a foreign os/cpu. Returns [] for
  # anything else.
  defp host_custom_erts(target_os, target_cpu) do
    host_os =
      case :os.type() do
        {:unix, :darwin} -> :darwin
        {:unix, :linux} -> :linux
        {:win32, _} -> :windows
        _ -> :unknown
      end

    host_cpu =
      case to_string(:erlang.system_info(:system_architecture)) do
        "x86_64" <> _ -> :x86_64
        "amd64" <> _ -> :x86_64
        "aarch64" <> _ -> :aarch64
        "arm64" <> _ -> :aarch64
        _ -> :unknown
      end

    if host_os == :darwin and target_os == host_os and target_cpu == host_cpu do
      [custom_erts: to_string(:code.root_dir())]
    else
      []
    end
  end
end

defmodule AwsSsoConfigGenerator.MuslRuntime do
  # Burrito embeds a musl in the linux binaries and unpacks it at startup, to
  # the path that the runtime's programs name as their interpreter. Burrito
  # does this only for its own runtimes, so this does it for ours.
  def execute(%{target: %{os: :linux, erts_source: {_, path: erts}}} = context) do
    musl = File.read!(Path.join(erts, "musl-runtime.so"))
    File.write!(Path.join([context.self_dir, "src", "musl-runtime.so"]), musl)
    hash = Base.encode16(:crypto.hash(:sha256, musl), case: :lower)
    env = {"__BURRITO_MUSL_RUNTIME_PATH", "/tmp/libc-musl-#{hash}.so"}
    %{context | extra_build_env: [env | context.extra_build_env]}
  end

  def execute(context), do: context
end
