defmodule ForgeWorker.VolumeContract do
  @moduledoc """
  The contract of `ForgeWorker.Volume`: **one suite that runs against every implementation**
  (`docs/design/testing.md` § Seams). `ForgeWorker.Volume.MemoryContractTest` `use`s it in the unit
  tier over `Volume.Memory`, `CopyContractTest` and `BtrfsContractTest` in the end-to-end tier over
  the real ones.

  Two blocks. **Every implementation**: a volume is created empty; a snapshot is the whole tree
  with its modes and links, and writing it leaves the source alone; a volume is deleted, and
  deleting nothing is not an error; `recreate/2` leaves an empty volume. **Strict**
  (`strict: true`), for an implementation that is held to what btrfs refuses: a snapshot of a plain
  directory, a create over a path that exists; a snapshot that is itself a volume; a volume that
  was renamed is still one. `Volume.Copy` is not held to the second block (`cp -a` copies whatever
  it is handed), and `Volume.Btrfs` is, **only on a machine that can make a subvolume**, which the
  gate's machine may not: its module says so when it is skipped.

  The using module says `impl:` and `strict:`, and sets the implementation up in its own `setup`.
  """

  defmacro __using__(opts) do
    impl = Keyword.fetch!(opts, :impl)
    strict? = Keyword.get(opts, :strict, false)

    common =
      quote do
        defp volume(name), do: Path.join(ForgeTest.Case.tmp_dir(), name)

        defp tree(path) do
          Path.wildcard(Path.join(path, "**/*"), match_dot: true)
          |> Enum.map(&Path.relative_to(&1, path))
          |> Enum.sort()
        end

        defp seeded(name) do
          seed = volume(name)
          assert :ok = unquote(impl).create(seed)
          File.mkdir_p!(Path.join(seed, "build/deps"))
          File.write!(Path.join(seed, "shared.txt"), "from the seed\n")
          File.write!(Path.join(seed, "build/warm.o"), "already compiled\n")
          File.write!(Path.join(seed, "run.sh"), "#!/bin/sh\n")
          File.chmod!(Path.join(seed, "run.sh"), 0o750)
          File.chmod!(Path.join(seed, "build/deps"), 0o750)
          File.ln_s!("shared.txt", Path.join(seed, "link"))
          seed
        end

        test "a created volume is empty, and its parent is made" do
          path = volume("parents/made/one")
          assert :ok = unquote(impl).create(path)
          assert File.dir?(path)
          assert File.ls!(path) == []
        end

        test "a snapshot is the whole tree, with its modes and its links" do
          seed = seeded("seed")
          job = volume("jobs/one")

          assert :ok = unquote(impl).snapshot(seed, job)

          assert tree(job) == tree(seed)
          assert File.read!(Path.join(job, "build/warm.o")) == "already compiled\n"
          assert File.stat!(Path.join(job, "run.sh")).mode |> Bitwise.band(0o777) == 0o750
          assert File.stat!(Path.join(job, "build/deps")).mode |> Bitwise.band(0o777) == 0o750
          assert File.read_link!(Path.join(job, "link")) == "shared.txt"
        end

        test "writing a snapshot leaves its source alone, and deleting it leaves the source there" do
          seed = seeded("seed")
          job = volume("jobs/one")
          assert :ok = unquote(impl).snapshot(seed, job)

          File.write!(Path.join(job, "shared.txt"), "the job changed it\n")
          File.write!(Path.join(job, "new.txt"), "only the job's\n")
          assert File.read!(Path.join(seed, "shared.txt")) == "from the seed\n"
          refute File.exists?(Path.join(seed, "new.txt"))

          assert :ok = unquote(impl).delete(job)
          refute File.exists?(job)
          assert File.read!(Path.join(seed, "build/warm.o")) == "already compiled\n"
        end

        test "deleting what is not there is not a failure" do
          assert :ok = unquote(impl).delete(volume("never-existed"))
        end

        test "recreate leaves an empty volume where a full one was" do
          seed = seeded("seed")
          assert :ok = ForgeWorker.Volume.recreate(unquote(impl), seed)
          assert File.dir?(seed)
          assert File.ls!(seed) == []
        end
      end

    strict =
      if strict? do
        quote do
          test "a snapshot of a plain directory is refused, and makes nothing" do
            plain = volume("plain")
            File.mkdir_p!(plain)
            File.write!(Path.join(plain, "a.txt"), "a\n")

            assert {:error, _reason} = unquote(impl).snapshot(plain, volume("jobs/one"))
            refute File.exists?(volume("jobs/one"))
          end

          test "a snapshot is itself a volume, and so is a volume that was renamed" do
            seed = seeded("seed")
            first = volume("jobs/first")
            assert :ok = unquote(impl).snapshot(seed, first)
            assert :ok = unquote(impl).snapshot(first, volume("jobs/second"))

            moved = volume("jobs/moved")
            File.rename!(first, moved)
            assert :ok = unquote(impl).snapshot(moved, volume("jobs/third"))
            assert File.read!(Path.join(volume("jobs/third"), "shared.txt")) == "from the seed\n"
          end

          test "a create over a path that exists is refused, and leaves what was there" do
            seed = seeded("seed")
            assert {:error, _reason} = unquote(impl).create(seed)
            assert File.read!(Path.join(seed, "shared.txt")) == "from the seed\n"
          end
        end
      end

    quote do
      unquote(common)
      unquote(strict)
    end
  end
end
