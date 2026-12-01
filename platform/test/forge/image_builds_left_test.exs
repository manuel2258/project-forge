defmodule Forge.ImageBuildsLeftTest do
  @moduledoc """
  A builder the platform could not delete when its build ended is deleted soon after, with no
  further build (`docs/design/provisioning.md` § Putting the release's image into an account,
  ticket 93). `Forge.ImageBuilds` and the real Hetzner driver together, through the driver's request
  seam, against a Hetzner that keeps its servers: a test of the two separately saw each half work
  and no one remember to ask again.
  """

  use Forge.DataCase, tier: :integration

  import Forge.AccountsFixtures
  import Forge.ImageBuildsFixtures

  alias Forge.ImageBuilds
  alias Forge.ImageBuilds.{Build, Runner}
  alias Forge.{Provider, Provisioning, Repo}

  @limit_ago -31 * 60

  setup do
    previous = ForgeTest.Config.get_env(:forge, Provider, [])
    on_exit(fn -> ForgeTest.Config.put(:forge, Provider, previous) end)
    put_release()

    {:ok, hetzner} =
      Agent.start_link(fn -> %{servers: %{}, next: 42, refuse_delete: nil, refuse_post: nil} end)

    test = self()

    ForgeTest.Config.put(
      :forge,
      Provider,
      Keyword.merge(previous,
        location: "nbg1",
        token: nil,
        request: fn method, path, _token, body ->
          send(test, {:hetzner, method, path})
          serve(hetzner, method, path, body)
        end
      )
    )

    user = user_fixture()
    credential = credential_fixture(user, %{provider: "hetzner"})
    %{user: user, credential: credential, hetzner: hetzner}
  end

  # A Hetzner that keeps what it was told to make and refuses a delete when told to.
  defp serve(_hetzner, :get, "/server_types" <> _, _body) do
    {:ok, 200,
     %{
       "server_types" => [
         %{
           "name" => "cheap4",
           "memory" => 4,
           "cores" => 2,
           "architecture" => "x86",
           "locations" => [%{"name" => "nbg1", "deprecation" => nil, "available" => true}],
           "prices" => [%{"location" => "nbg1", "price_hourly" => %{"net" => "0.005"}}]
         }
       ]
     }}
  end

  defp serve(hetzner, :get, "/servers?" <> query, _body) do
    params = URI.decode_query(query)

    servers =
      hetzner
      |> Agent.get(&Map.values(&1.servers))
      |> Enum.filter(&(is_nil(params["name"]) or &1["name"] == params["name"]))

    {:ok, 200, %{"servers" => servers}}
  end

  defp serve(hetzner, :post, "/servers", body) do
    Agent.get_and_update(hetzner, fn
      %{refuse_post: true} = state ->
        {{:ok, 500, %{"error" => %{"message" => "reply lost"}}}, state}

      state ->
        id = state.next
        server = %{"id" => id, "name" => body.name, "created" => iso(0), "status" => "running"}
        state = %{state | next: id + 1, servers: Map.put(state.servers, id, server)}
        {{:ok, 201, %{"server" => server}}, state}
    end)
  end

  defp serve(hetzner, :delete, "/servers/" <> id, _body) do
    id = String.to_integer(id)

    Agent.get_and_update(hetzner, fn state ->
      cond do
        state.refuse_delete ->
          {{:ok, 423, %{"error" => %{"message" => "locked"}}}, state}

        Map.has_key?(state.servers, id) ->
          {{:ok, 200, %{}}, %{state | servers: Map.delete(state.servers, id)}}

        true ->
          {{:ok, 404, %{}}, state}
      end
    end)
  end

  defp iso(seconds_ago),
    do: DateTime.utc_now() |> DateTime.add(-seconds_ago) |> DateTime.to_iso8601()

  defp refuse_delete(hetzner, on), do: Agent.update(hetzner, &%{&1 | refuse_delete: on})
  defp refuse_post(hetzner, on), do: Agent.update(hetzner, &%{&1 | refuse_post: on})
  defp servers(hetzner), do: Agent.get(hetzner, &Map.keys(&1.servers))

  defp names(hetzner) do
    hetzner |> Agent.get(&Map.values(&1.servers)) |> Enum.map(& &1["name"])
  end

  defp add_server(hetzner, id, name, seconds_ago) do
    server = %{"id" => id, "name" => name, "created" => iso(seconds_ago), "status" => "off"}
    Agent.update(hetzner, &%{&1 | servers: Map.put(&1.servers, id, server)})
  end

  defp running_build(credential) do
    Repo.insert!(%Build{
      provider_credential_id: credential.id,
      build: release_build(),
      version: release_version(),
      protocol: 1,
      status: :running,
      started_at: DateTime.utc_now()
    })
  end

  defp age(build, seconds) do
    at = DateTime.add(DateTime.utc_now(), seconds)
    Repo.update_all(from(b in Build, where: b.id == ^build.id), set: [started_at: at])
  end

  defp reload(build), do: Repo.get!(Build, build.id)

  # Everything the driver sent so far, in order, and what is not yet read.
  defp sent(acc \\ []) do
    receive do
      {:hetzner, method, path} -> sent([{method, path} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # An abandoned build whose builder 42 could not be deleted: the state the tests of a refused deletion start from.
  defp abandoned_with_builder(credential, hetzner) do
    build = running_build(credential)
    assert ImageBuilds.advance_all() == 1
    assert servers(hetzner) == [42]

    age(build, @limit_ago)
    refuse_delete(hetzner, true)
    assert ImageBuilds.advance_all() == 0
    sent()
    build
  end

  describe "a builder that could not be deleted at the time limit" do
    test "is deleted by a later pass, with no further build", c do
      build = abandoned_with_builder(c.credential, c.hetzner)

      assert %{status: :abandoned, builder_left_at: %DateTime{}} = reload(build)
      assert servers(c.hetzner) == [42]

      refuse_delete(c.hetzner, nil)
      ImageBuilds.tidy()

      assert {:delete, "/servers/42"} in sent()
      assert servers(c.hetzner) == []
      assert %{status: :abandoned, builder_left_at: nil} = reload(build)
      refute ImageBuilds.pending?()
    end

    test "stays marked, and is asked for again, while the deletion is refused", c do
      build = abandoned_with_builder(c.credential, c.hetzner)

      assert ImageBuilds.tidy()
      assert {:delete, "/servers/42"} in sent()
      assert ImageBuilds.tidy()
      assert {:delete, "/servers/42"} in sent()

      assert %{builder_left_at: %DateTime{}} = reload(build)
      assert servers(c.hetzner) == [42]
    end

    test "a server already gone clears the mark", c do
      build = abandoned_with_builder(c.credential, c.hetzner)
      refuse_delete(c.hetzner, nil)
      Agent.update(c.hetzner, &%{&1 | servers: %{}})

      ImageBuilds.tidy()
      assert %{builder_left_at: nil} = reload(build)
    end

    # `tidy/0` runs every ten minutes, also while builds run: a running build's builder is its
    # build's, and is not deleted from under it.
    test "a pass leaves the builder of a running build alone", c do
      marked = abandoned_with_builder(c.credential, c.hetzner)
      running = running_build(c.credential)
      assert ImageBuilds.advance_all() == 1
      assert servers(c.hetzner) == [42, 43]
      refuse_delete(c.hetzner, nil)
      sent()

      ImageBuilds.tidy()

      assert {:delete, "/servers/42"} in sent()
      assert servers(c.hetzner) == [43]
      assert %{status: :running} = reload(running)
      assert %{builder_left_at: nil} = reload(marked)
    end

    test "a build that ended with its builder deleted is never marked", c do
      build = running_build(c.credential)
      assert ImageBuilds.advance_all() == 1
      age(build, @limit_ago)

      assert ImageBuilds.advance_all() == 0
      assert %{status: :abandoned, builder_left_at: nil} = reload(build)
      assert servers(c.hetzner) == []
      refute ImageBuilds.pending?()
    end
  end

  describe "a builder the lookup by name missed" do
    # The build never got a handle, and the lookup that ended it found nothing. The builder turns up
    # afterwards, past the limit: only a sweep of the account can find it.
    test "is swept once past the limit, and a younger one is nobody's to delete", c do
      build = running_build(c.credential)
      age(build, @limit_ago)
      assert ImageBuilds.advance_all() == 0
      assert %{status: :abandoned, handle: nil, builder_left_at: nil} = reload(build)

      add_server(c.hetzner, 7, "forge-builder-#{build.id}", 35 * 60)
      add_server(c.hetzner, 8, "forge-builder-someone-elses", 60)
      assert ImageBuilds.pending?()

      ImageBuilds.tidy()
      assert servers(c.hetzner) == [8]
    end

    # The diagnosis's own case: the answer to the request that made the builder was lost, so the build
    # ends `failed` with no handle, and the builder shows up after the lookup by name found nothing.
    test "a build that failed to start is swept the same way", c do
      refuse_post(c.hetzner, true)
      build = running_build(c.credential)
      assert ImageBuilds.advance_all() == 0
      assert %{status: :failed, handle: nil, builder_left_at: nil} = reload(build)
      refuse_post(c.hetzner, nil)

      add_server(c.hetzner, 7, "forge-builder-#{build.id}", 35 * 60)
      add_server(c.hetzner, 8, "forge-builder-someone-elses", 60)
      assert ImageBuilds.pending?()

      ImageBuilds.tidy()
      assert servers(c.hetzner) == [8]
    end

    # Between the limit (30 minutes) and the limit plus an hour (90): still looked for.
    test "is looked for until an hour after the limit, not an hour after the start", c do
      build = running_build(c.credential)
      age(build, -75 * 60)
      assert ImageBuilds.advance_all() == 0
      add_server(c.hetzner, 7, "forge-builder-x", 75 * 60)

      assert ImageBuilds.pending?()
      ImageBuilds.tidy()
      assert servers(c.hetzner) == []
    end

    test "is looked for only within an hour of the limit", c do
      build = running_build(c.credential)
      age(build, -3 * 3600)
      assert ImageBuilds.advance_all() == 0
      add_server(c.hetzner, 7, "forge-builder-x", 3 * 3600)
      sent()

      refute ImageBuilds.pending?()
      refute ImageBuilds.tidy()
      assert sent() == []
      assert servers(c.hetzner) == [7]
    end
  end

  # The runner's tick, called as a plain function in the test's own process: it reads the sandbox and
  # its `send_after` goes to this process, so nothing global is written.
  describe "the runner's tick" do
    test "tidies at the start, again only a full interval later, and comes back slowly", c do
      build = abandoned_with_builder(c.credential, c.hetzner)

      assert {:noreply, first} = Runner.handle_info(:tick, %{timer: nil, last_tidy: nil})
      assert {:delete, "/servers/42"} in sent()
      assert is_integer(first.last_tidy)
      assert is_reference(first.timer)
      assert %{builder_left_at: %DateTime{}} = reload(build)

      # Not due: the tick carries running builds forward and asks the provider about nothing else.
      assert {:noreply, second} = Runner.handle_info(:tick, first)
      assert sent() == []
      assert second.last_tidy == first.last_tidy

      refuse_delete(c.hetzner, nil)
      long_ago = first.last_tidy - Runner.tidy_ms()
      assert {:noreply, third} = Runner.handle_info(:tick, %{second | last_tidy: long_ago})
      assert {:delete, "/servers/42"} in sent()
      assert %{builder_left_at: nil} = reload(build)
      assert third.timer == nil
    end
  end

  test "with nothing running, marked or recent a pass asks the provider for nothing", c do
    Repo.insert!(%Build{
      provider_credential_id: c.credential.id,
      build: release_build(),
      status: :built,
      started_at: DateTime.utc_now()
    })

    refute ImageBuilds.tidy()
    refute_received {:hetzner, _, _}
  end

  describe "removing a credential" do
    test "removes it even when the builder is refused, and names the builder left", c do
      build = running_build(c.credential)
      assert ImageBuilds.advance_all() == 1
      refuse_delete(c.hetzner, true)

      assert {:ok, ["forge-builder-" <> id]} =
               Provisioning.delete_credential(c.user, c.credential.id)

      assert id == build.id
      assert Provisioning.credential(c.user, c.credential.id) == nil
      assert servers(c.hetzner) == [42]
    end

    test "tries the builder of a build that ended with it left, too", c do
      build = abandoned_with_builder(c.credential, c.hetzner)

      assert {:ok, ["forge-builder-" <> id]} =
               Provisioning.delete_credential(c.user, c.credential.id)

      assert id == build.id
      assert {:delete, "/servers/42"} in sent()
    end

    # Two credentials may reach one Hetzner project: removing one asks about its own builders only.
    test "never asks about another credential's builders", c do
      other = credential_fixture(user_fixture(), %{provider: "hetzner"})
      running_build(c.credential)
      theirs = running_build(other)
      assert ImageBuilds.advance_all() == 2
      sent()

      assert {:ok, []} = Provisioning.delete_credential(c.user, c.credential.id)

      assert names(c.hetzner) == ["forge-builder-#{theirs.id}"]
      assert [{:delete, _}] = Enum.filter(sent(), &match?({:delete, _}, &1))
      assert %{status: :running} = reload(theirs)
    end

    test "names nothing when every builder went", c do
      running_build(c.credential)
      assert ImageBuilds.advance_all() == 1

      assert {:ok, []} = Provisioning.delete_credential(c.user, c.credential.id)
      assert servers(c.hetzner) == []
    end
  end
end
