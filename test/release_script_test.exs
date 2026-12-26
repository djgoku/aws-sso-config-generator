defmodule ReleaseScriptTest do
  @moduledoc """
  Runs scripts/release.sh on a temp copy of the files it reads, with a
  stand-in `gh` first on PATH. Nothing here talks to GitHub.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @repo "djgoku/aws-sso-config-generator"
  @sha "0123456789012345678901234567890123456789"
  @sums "aws-sso-config-generator-checksums.txt"
  @bundle "packslip.sigstore.json"
  @binaries for suffix <- ~w(linux linux-aarch64 macos macos-m1 windows.exe),
                do: "aws-sso-config-generator-" <> suffix
  @release_files @binaries ++ [@sums, @bundle]

  @tag_call [
    "api",
    "repos/#{@repo}/git/matching-refs/tags/0.4.3",
    "--jq",
    ~s|map(select(.ref == "refs/tags/0.4.3")) \| length|
  ]
  @release_call ["api", "repos/#{@repo}/releases/tags/0.4.3", "--jq", ".assets[].name"]

  # Logs each call. Answers `api` calls from tags.json and release.json through
  # the real jq; a missing fixture fails like an HTTP error.
  @stand_in ~S"""
  #!/usr/bin/env bash
  dir=$(cd "$(dirname "$0")/.." && pwd)
  { printf '%s\n' "$@"; echo '--end--'; } >>"$dir/gh.log"
  case "$1 $2" in
    'api '*/git/matching-refs/tags/*) fixture=$dir/tags.json ;;
    'api '*/releases/tags/*) fixture=$dir/release.json ;;
    'release create') exit 0 ;;
    *) echo "unexpected gh call: $*" >&2; exit 2 ;;
  esac
  [ -f "$fixture" ] || { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
  jq -r "$4" "$fixture"
  """

  setup %{tmp_dir: dir} do
    for path <- ~w(scripts/release.sh packslip.toml) do
      File.mkdir_p!(Path.join(dir, Path.dirname(path)))
      File.cp!(path, Path.join(dir, path))
    end

    write(dir, "bin/gh", @stand_in)
    File.chmod!(Path.join(dir, "bin/gh"), 0o755)
    set_version(dir, "0.4.3")
    set_tags(dir, [])
    :ok
  end

  describe "plan" do
    test "releases a stable version on main that has no tag", %{tmp_dir: dir} do
      assert {0, _, "version=0.4.3\naction=release\n"} = run(dir, "plan")
      assert gh_calls(dir) == [@tag_call]
    end

    test "releases on a manual run from main", %{tmp_dir: dir} do
      assert {0, _, "version=0.4.3\naction=release\n"} =
               run(dir, "plan", %{"GITHUB_EVENT_NAME" => "workflow_dispatch"})
    end

    test "does not take a longer tag for this version", %{tmp_dir: dir} do
      set_tags(dir, ["0.4.30", "0.4.3-rc.1"])

      assert {0, _, "version=0.4.3\naction=release\n"} = run(dir, "plan")
    end

    test "skips when the release has all seven files", %{tmp_dir: dir} do
      set_tags(dir, ["0.4.3"])
      set_release(dir, @release_files)

      assert {0, out, "version=0.4.3\naction=skip\n"} = run(dir, "plan")
      assert out =~ "action=skip"
      assert gh_calls(dir) == [@tag_call, @release_call]
    end

    test "stops when the tag has no readable release, as with a draft", %{tmp_dir: dir} do
      set_tags(dir, ["0.4.3"])

      assert {1, out, ""} = run(dir, "plan")
      assert out =~ "::error::Tag 0.4.3 exists, but its release could not be read"
    end

    for file <- @release_files do
      test "stops when the release lacks #{file}", %{tmp_dir: dir} do
        set_tags(dir, ["0.4.3"])
        set_release(dir, @release_files -- [unquote(file)])

        assert {1, out, ""} = run(dir, "plan")
        assert out =~ "::error::Release 0.4.3 lacks: #{unquote(file)}."
      end
    end

    test "stops when the tags cannot be read", %{tmp_dir: dir} do
      File.rename!(Path.join(dir, "tags.json"), Path.join(dir, "unused.json"))
      set_release(dir, @release_files)

      assert {1, out, ""} = run(dir, "plan")
      assert out =~ "::error::Could not read the tags"
      assert gh_calls(dir) == [@tag_call]
    end

    for event <- ~w(push workflow_dispatch) do
      test "stops a stable version from another branch on #{event}", %{tmp_dir: dir} do
        env = %{"GITHUB_EVENT_NAME" => unquote(event), "GITHUB_REF" => "refs/heads/topic"}

        assert {1, out, ""} = run(dir, "plan", env)
        assert out =~ "::error::Stable version 0.4.3 is released only from main"
        assert gh_calls(dir) == []
      end
    end

    test "releases a prerelease started by hand from a branch", %{tmp_dir: dir} do
      set_version(dir, "0.4.4-rc.1")

      env = %{"GITHUB_EVENT_NAME" => "workflow_dispatch", "GITHUB_REF" => "refs/heads/topic"}

      assert {0, _, "version=0.4.4-rc.1\naction=release\n"} = run(dir, "plan", env)
    end

    test "stops a prerelease whose tag has no readable release", %{tmp_dir: dir} do
      set_version(dir, "0.4.4-rc.1")
      set_tags(dir, ["0.4.4-rc.1"])

      assert {1, out, ""} = run(dir, "plan", %{"GITHUB_EVENT_NAME" => "workflow_dispatch"})
      assert out =~ "::error::Tag 0.4.4-rc.1 exists"
    end

    test "stops a prerelease started by a push", %{tmp_dir: dir} do
      set_version(dir, "0.4.4-rc.1")

      assert {1, out, ""} = run(dir, "plan")
      assert out =~ "::error::Prerelease 0.4.4-rc.1 is not released by a push"
      assert gh_calls(dir) == []
    end

    test "checks a pull request without calling gh", %{tmp_dir: dir} do
      env = %{"GITHUB_EVENT_NAME" => "pull_request", "GITHUB_REF" => "refs/pull/1/merge"}

      assert {0, _, "version=0.4.3\naction=check\n"} = run(dir, "plan", env)
      assert gh_calls(dir) == []
    end

    for event <- ~w(push pull_request) do
      test "stops without release notes on #{event}", %{tmp_dir: dir} do
        write(dir, "mix.exs", ~s|version: "0.5.0",\n|)

        assert {1, out, ""} = run(dir, "plan", %{"GITHUB_EVENT_NAME" => unquote(event)})
        assert out =~ "::error::release-notes/0.5.0.md is missing"
        assert gh_calls(dir) == []
      end
    end

    for {name, mix} <- [
          {"a v prefix", ~s|version: "v0.4.3"|},
          {"two numbers", ~s|version: "0.4"|},
          {"an empty suffix", ~s|version: "0.4.3-"|},
          {"a shell character", ~s|version: "0.4.3-a;b"|},
          {"no version line", ~s|app: :x|},
          {"two version lines", ~s|version: "0.4.3",\nversion: "0.4.4"|}
        ] do
      test "stops on a malformed version: #{name}", %{tmp_dir: dir} do
        write(dir, "mix.exs", unquote(mix))

        assert {1, out, ""} = run(dir, "plan")
        assert out =~ "::error::mix.exs"
        assert gh_calls(dir) == []
      end
    end
  end

  describe "version" do
    test "prints the version in mix.exs", %{tmp_dir: dir} do
      assert {0, "0.4.3\n", ""} = run(dir, "version")
    end
  end

  describe "package" do
    test "renames the binaries and checksums them", %{tmp_dir: dir} do
      build(dir, @binaries)

      assert {0, _, _} = run(dir, "package")
      assert burrito_out(dir) == Enum.sort([@sums | @binaries])

      expected =
        for name <- Enum.sort(@binaries), into: "" do
          "#{sha256(Path.join([dir, "burrito_out", name]))}  #{name}\n"
        end

      assert File.read!(Path.join([dir, "burrito_out", @sums])) == expected
    end

    test "stops when a binary is missing", %{tmp_dir: dir} do
      build(dir, tl(@binaries))

      assert {1, out, _} = run(dir, "package")
      assert out =~ "::error::burrito_out must hold exactly"
      refute @sums in burrito_out(dir)
    end

    test "stops on an extra file", %{tmp_dir: dir} do
      build(dir, ["extra" | @binaries])

      assert {1, out, _} = run(dir, "package")
      assert out =~ "::error::burrito_out must hold exactly"
      refute @sums in burrito_out(dir)
    end
  end

  describe "publish" do
    setup %{tmp_dir: dir} do
      signed_build(dir)
    end

    test "refuses outside GitHub Actions", %{tmp_dir: dir} do
      assert {1, out, _} = run(dir, "publish", %{"GITHUB_ACTIONS" => nil})
      assert out =~ "::error::publish runs only in GitHub Actions"
      assert gh_calls(dir) == []
    end

    test "creates a stable release with all seven files in one call", %{tmp_dir: dir} do
      assert {0, _, _} = run(dir, "publish")

      assert gh_calls(dir) == [
               @tag_call,
               ["release", "create", "0.4.3", "-R", @repo, "--target", @sha] ++
                 ["--title", "0.4.3", "--latest", "-F", "release-notes/0.4.3.md"] ++
                 Enum.map(@release_files, &"burrito_out/#{&1}")
             ]
    end

    test "creates a prerelease that is never Latest", %{tmp_dir: dir} do
      set_version(dir, "0.4.4-rc.1")

      env = %{"GITHUB_EVENT_NAME" => "workflow_dispatch", "GITHUB_REF" => "refs/heads/topic"}

      assert {0, _, _} = run(dir, "publish", env)

      assert List.last(gh_calls(dir)) ==
               ["release", "create", "0.4.4-rc.1", "-R", @repo, "--target", @sha] ++
                 ["--title", "0.4.4-rc.1", "--prerelease", "--latest=false", "--generate-notes"] ++
                 Enum.map(@release_files, &"burrito_out/#{&1}")
    end

    test "does nothing when the release is complete by then", %{tmp_dir: dir} do
      set_tags(dir, ["0.4.3"])
      set_release(dir, @release_files)

      assert {0, out, _} = run(dir, "publish")
      assert out =~ "already complete"
      assert gh_calls(dir) == [@tag_call, @release_call]
    end

    test "fails on a pull request", %{tmp_dir: dir} do
      assert {1, out, _} = run(dir, "publish", %{"GITHUB_EVENT_NAME" => "pull_request"})
      assert out =~ "::error::publish cannot run"
      assert gh_calls(dir) == []
    end

    test "creates nothing when a file is missing", %{tmp_dir: dir} do
      File.rename!(Path.join([dir, "burrito_out", @bundle]), Path.join(dir, "set-aside"))

      assert {1, out, _} = run(dir, "publish")
      assert out =~ "::error::burrito_out must hold exactly"
      assert gh_calls(dir) == [@tag_call]
    end

    test "creates nothing when a checksum is wrong", %{tmp_dir: dir} do
      write(dir, "burrito_out/#{hd(@binaries)}", "changed")

      assert {1, out, _} = run(dir, "publish")
      assert out =~ "::error::Checksums do not match"
      assert gh_calls(dir) == [@tag_call]
    end
  end

  # Every variable the script reads is set or unset here, so the ones the
  # `test` job itself has on GitHub do not leak in.
  defp run(dir, command, env \\ %{}) do
    output = Path.join(dir, "github_output")
    File.write!(output, "")

    env =
      Map.merge(
        %{
          "PATH" => Path.join(dir, "bin") <> ":" <> System.get_env("PATH"),
          "GITHUB_EVENT_NAME" => "push",
          "GITHUB_REF" => "refs/heads/main",
          "GITHUB_REPOSITORY" => @repo,
          "GITHUB_SHA" => @sha,
          "GITHUB_ACTIONS" => "true",
          "GITHUB_OUTPUT" => output
        },
        env
      )

    {out, status} =
      System.cmd("bash", ["scripts/release.sh", command],
        cd: dir,
        env: Map.to_list(env),
        stderr_to_stdout: true
      )

    {status, out, File.read!(output)}
  end

  defp write(dir, path, content) do
    path = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp set_version(dir, version) do
    write(dir, "mix.exs", ~s|      version: "#{version}",\n|)
    write(dir, "release-notes/#{version}.md", "notes\n")
  end

  defp set_tags(dir, tags) do
    write(dir, "tags.json", JSON.encode!(Enum.map(tags, &%{ref: "refs/tags/#{&1}"})))
  end

  defp set_release(dir, assets) do
    write(dir, "release.json", JSON.encode!(%{assets: Enum.map(assets, &%{name: &1})}))
  end

  # Burrito names its binaries with `_` where the release files have `-`.
  defp build(dir, names) do
    for name <- names do
      built = String.replace(name, "aws-sso-config-generator-", "aws_sso_config_generator_")
      write(dir, "burrito_out/" <> String.replace(built, "-", "_"), "binary #{name}")
    end
  end

  defp signed_build(dir) do
    build(dir, @binaries)
    {0, _, _} = run(dir, "package")
    write(dir, "burrito_out/#{@bundle}", "{}")
  end

  defp burrito_out(dir), do: dir |> Path.join("burrito_out") |> File.ls!() |> Enum.sort()

  defp sha256(path) do
    :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
  end

  defp gh_calls(dir) do
    case File.read(Path.join(dir, "gh.log")) do
      {:ok, log} ->
        log
        |> String.split("--end--\n", trim: true)
        |> Enum.map(&(&1 |> String.trim_trailing("\n") |> String.split("\n")))

      {:error, :enoent} ->
        []
    end
  end
end
