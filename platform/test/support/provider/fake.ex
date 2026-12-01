defmodule Forge.Provider.Fake do
  @moduledoc """
  A provider that creates nothing. It is what the platform's tests run against.

  Calls are recorded in the watching process's mailbox, the way `Forge.Push.TestSender` does
  it, so a test can assert on what the platform asked the provider for.

  **It lives in `test/support`** (no release has it, and `config/dev.exs` never named it), and what
  a test arranges is kept in the test's own overlay, never in `:persistent_term`
  (`docs/design/testing.md` § No global state).
  """

  @behaviour Forge.Provider

  @impl Forge.Provider
  def create(opts) do
    case state(:refuse, nil) do
      nil -> created(opts)
      reason -> {:error, reason}
    end
  end

  defp created(opts) do
    notify({:provider_create, opts})

    case state(:during_create, nil) do
      nil -> :ok
      during -> during.(opts)
    end

    {:ok, %{provider_id: "fake-" <> opts.worker_id, address: "127.0.0.1"}}
  end

  @doc """
  Runs `fun` with the create's options while the create is under way, before it answers — which
  is what a real provider's slow `POST /servers` leaves room for, and what a person pressing
  Destroy during it does.
  """
  @spec during_create((map() -> any())) :: :ok
  def during_create(fun), do: put_state(:during_create, fun)

  # **The credential is carried in the message**, because the defect this exists to catch is a
  # destroy sent without one: the Hetzner driver refused before reaching the API, the platform
  # threw the refusal away, and the machine went on billing under a row that said destroyed.
  # A test that only asserts *a* destroy happened cannot see that.
  @impl Forge.Provider
  def destroy(provider_id, credential \\ nil) do
    notify({:provider_destroy, provider_id, credential})

    case state(:refuse_destroy, nil) do
      nil -> :ok
      reason -> {:error, reason}
    end
  end

  # Nothing unless a test says otherwise with `holding_made/2`: a fake create always answers, so a
  # machine with no recorded id is one a test arranged.
  @impl Forge.Provider
  def find(worker_id, credential) do
    notify({:provider_find, worker_id, credential})

    case state(:refuse_find, nil) do
      nil -> {:ok, Map.get(state(:made, %{}), worker_id)}
      reason -> {:error, reason}
    end
  end

  @doc """
  Makes `find/2` answer `provider_id` for `worker_id`: a machine the provider made whose id never
  reached the row, because the create was cut off by a shutdown.
  """
  @spec holding_made(String.t(), String.t()) :: :ok
  def holding_made(worker_id, provider_id) do
    made = state(:made, %{})
    put_state(:made, Map.put(made, worker_id, provider_id))
  end

  @doc "Makes `find/2` fail with `reason`: a provider that will not answer."
  @spec refuse_find(term()) :: :ok
  def refuse_find(reason), do: put_state(:refuse_find, reason)

  @impl Forge.Provider
  def status(provider_id, _credential \\ nil) do
    notify({:provider_status, provider_id})
    {:ok, :running}
  end

  # Two shapes so that a test about choosing between them has something to choose.
  @impl Forge.Provider
  def shapes(credential) do
    notify({:provider_shapes, credential})

    {:ok,
     state(:shapes, [
       %{size: "small", memory: 2 * 1024 * 1024 * 1024, cores: 2, price_hourly: nil},
       %{size: "large", memory: 8 * 1024 * 1024 * 1024, cores: 8, price_hourly: nil}
     ])}
  end

  @doc """
  What `shapes/1` will sell until `allow/0`, so a page test can offer priced shapes in a currency
  of its choosing.
  """
  @spec offering([Forge.Provider.shape()]) :: :ok
  def offering(shapes), do: put_state(:shapes, shapes)

  @impl Forge.Provider
  def credential_fields, do: [%{key: "token", label: "API token"}]

  # Nothing unless a test says otherwise with `requiring/1`, so a page test can draw the form
  # for a provider that needs an image without a network behind it.
  @impl Forge.Provider
  def required_template_fields, do: state(:requires, [])

  # Nothing unless a test says otherwise with `billing/1`, so every idle machine in the suite goes
  # at its period as it did before providers could bill by the hour.
  @impl Forge.Provider
  def billed_increment_ms, do: state(:billed_increment_ms, nil)

  @doc "Makes `billed_increment_ms/0` answer `ms` until `allow/0`: a provider billing by the hour."
  @spec billing(pos_integer()) :: :ok
  def billing(ms), do: put_state(:billed_increment_ms, ms)

  @doc "Makes `required_template_fields/0` answer `fields` until `allow/0`."
  @spec requiring([:size | :image]) :: :ok
  def requiring(fields), do: put_state(:requires, fields)

  @impl Forge.Provider
  def list(credential) do
    notify({:provider_list, credential})
    {:ok, state(:instances, [])}
  end

  @impl Forge.Provider
  def images(credential) do
    notify({:provider_images, credential})

    case state(:refuse_images, nil) do
      nil ->
        {:ok,
         state(:images, [
           %{
             id: "snapshot-1",
             name: "forge-worker",
             status: "available",
             build: nil,
             protocol: nil
           }
         ])}

      reason ->
        {:error, reason}
    end
  end

  @doc """
  Makes `images/1` fail with `reason`: an account whose catalogue cannot be read at all.

  The case a template naming `latest` has to survive — a revoked token, an API that is down —
  where it cannot be told which snapshot it would be made from
  (`docs/design/provisioning.md` § Where a machine comes from).
  """
  @spec refuse_images(term()) :: :ok
  def refuse_images(reason), do: put_state(:refuse_images, reason)

  @doc """
  What `images/1` will list until `allow/0`, so a page test can offer labelled and unlabelled
  snapshots.
  """
  @spec listing([map()]) :: :ok
  def listing(images), do: put_state(:images, images)

  @doc "What `list/1` will say the provider is holding, so reconciliation can be driven."
  @spec holding([map()]) :: :ok
  def holding(instances), do: put_state(:instances, instances)

  @doc """
  Makes the next creates fail with `reason`, so a caller's handling of a refusal can be driven.

  A driver refusing is not an exotic case — no image configured, a server type withdrawn, a
  token revoked — and until this existed nothing in the suite could reach that path.
  """
  @spec refuse(term()) :: :ok
  def refuse(reason), do: put_state(:refuse, reason)

  @doc """
  Makes the next destroys fail with `reason`.

  A destroy that fails is the case the leak was made of — a machine the platform cannot end —
  and until this existed nothing in the suite could reach it.
  """
  @spec refuse_destroy(term()) :: :ok
  def refuse_destroy(reason), do: put_state(:refuse_destroy, reason)

  # -- building an image ----------------------------------------------------------------------

  @impl Forge.Provider
  def start_build(credential, source) do
    notify({:provider_start_build, credential, source})

    case state(:refuse_build, nil) do
      nil -> {:ok, %{"builder" => "builder-" <> source.build_id}}
      reason -> {:error, reason}
    end
  end

  # What a test arranged with `build_progress/1`, `:running` until then. After a snapshot the
  # handle carries the image id and the answer is the snapshot, as a driver's would be.
  @impl Forge.Provider
  def build_progress(credential, handle) do
    notify({:provider_build_progress, credential, handle})

    case handle do
      %{"image_id" => image_id} ->
        {:built, image_id}

      _unsnapshotted ->
        case state(:build_progress, :running) do
          :running -> {:running, handle}
          :ready -> {:ready, handle}
          {:failed, words} -> {:failed, words}
        end
    end
  end

  @impl Forge.Provider
  def snapshot_build(credential, handle, labels) do
    notify({:provider_snapshot_build, credential, handle, labels})

    case state(:refuse_snapshot, nil) do
      nil -> {:ok, Map.put(handle, "image_id", "built-" <> labels.build)}
      reason -> {:error, reason}
    end
  end

  @impl Forge.Provider
  def discard_build(credential, handle) do
    notify({:provider_discard_build, credential, handle})

    case state(:refuse_discard, nil) do
      nil -> :ok
      reason -> {:error, reason}
    end
  end

  @impl Forge.Provider
  def describe_builder(%{"builder" => name}), do: name
  def describe_builder(%{"build_id" => id}), do: "builder-" <> id

  @impl Forge.Provider
  def sweep_builders(credential, max_age_ms) do
    notify({:provider_sweep_builders, credential, max_age_ms})
    :ok
  end

  @doc "Makes the next `start_build/2` fail with `reason`."
  @spec refuse_build(term()) :: :ok
  def refuse_build(reason), do: put_state(:refuse_build, reason)

  @doc "Makes `discard_build/2` fail with `reason`: a builder that cannot be deleted."
  @spec refuse_discard(term()) :: :ok
  def refuse_discard(reason), do: put_state(:refuse_discard, reason)

  @doc "Makes the next `snapshot_build/3` fail with `reason`."
  @spec refuse_snapshot(term()) :: :ok
  def refuse_snapshot(reason), do: put_state(:refuse_snapshot, reason)

  @doc "What `build_progress/2` answers until `allow/0`: `:running`, `:ready` or `{:failed, words}`."
  @spec build_progress(:running | :ready | {:failed, String.t()}) :: :ok
  def build_progress(answer), do: put_state(:build_progress, answer)

  @doc """
  Stops refusing — creates, destroys, finds, images, builds, snapshots and discards — stops
  requiring template fields and billing by the hour, answers build progress `:running` again, holds
  no unrecorded machine, and lists the default images again. Called on exit by anything that
  called one of the `refuse_*` functions, `refuse/1`, `holding_made/2`, `requiring/1`,
  `billing/1`, `listing/1`, `build_progress/1` or `during_create/1`.
  """
  @spec allow() :: :ok
  def allow do
    # The watcher stays: `allow/0` has never stopped the recording.
    case Map.fetch(ForgeTest.Config.get_env(:forge, __MODULE__, %{}), :pid) do
      {:ok, pid} -> ForgeTest.Config.put(:forge, __MODULE__, %{pid: pid})
      :error -> ForgeTest.Config.delete(:forge, __MODULE__)
    end

    :ok
  end

  @doc "Tells the fake which process receives `{:provider_*, ...}` messages."
  @spec watch(pid()) :: :ok
  def watch(pid \\ self()), do: put_state(:pid, pid)

  # What a test arranged lives in the test's own overlay (`ForgeTest.Config`, scope
  # `Forge.Provider.Fake`, a map), so that tests that run at once each have their own fake: a process
  # a test started finds it through `$callers`, and no other test does.
  defp state(key, default), do: Map.get(Forge.Config.get_env(__MODULE__, %{}), key, default)

  defp put_state(key, value) do
    ForgeTest.Config.put(
      :forge,
      __MODULE__,
      Map.put(ForgeTest.Config.get_env(:forge, __MODULE__, %{}), key, value)
    )
  end

  defp notify(message) do
    case state(:pid, nil) do
      nil -> :ok
      pid -> send(pid, message)
    end

    :ok
  end
end
