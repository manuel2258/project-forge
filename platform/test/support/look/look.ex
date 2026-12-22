defmodule Forge.Look do
  @moduledoc """
  The runner behind `bin/look`: open the platform in headless Chromium as a fixture user and run a
  list of steps (`Forge.Look.Steps`), failing on what a machine can see (`docs/design/look.md`).

  Called in-process by `mix forge.look` and by the gate's browser test, so the test exercises the
  code an agent runs. It starts the browser with every request but the app's own sent to a dead
  proxy, so an outside navigation does not load; refuses a visit that is not a path before a
  browser exists; and checks after every step what the page could not tell it itself — the
  server's errors (`Forge.Look.Watch`), the page's origin, a script error, a LiveView that never
  connected, and at phone width a page wider than the phone.

  Prints one line per step and, on a failure, its number, the step as written and the reason. It
  never prints the guard token or the login token: both are redacted from every reason, since a
  library's error message may quote a request.
  """

  alias Forge.Look.{Guard, Steps, Watch}
  alias Wallaby.{Browser, Query}

  @max_height 12_000
  @connect_ms 5_000
  @login_connect_ms 15_000

  @type result ::
          :ok
          | {:failed, non_neg_integer, String.t(), String.t()}
          | {:could_not_run, String.t()}

  @doc """
  Run `steps` against the app at `:base_url`.

  Options: `:base_url`; `:token` (the guard's, set as the `_forge_look` cookie); `:login_token`
  (a user's magic-link token); `:paths` (named paths a `visit :name` may use); `:io` (where
  progress goes, default `:stdio`); `:wait` (milliseconds a `wait` or a lookup may take, default
  5000); `:chromium` and `:chromedriver` (paths, default from `FORGE_CHROMIUM` and
  `FORGE_CHROMEDRIVER`, then `PATH`).
  """
  @spec run([Steps.step()], keyword) :: result
  def run(steps, opts) do
    io = Keyword.get(opts, :io, :stdio)
    secrets = Enum.reject([opts[:token], opts[:login_token]], &is_nil/1)

    with {:ok, steps} <- resolve(steps, Keyword.get(opts, :paths, %{})) |> print_failure(io),
         {:ok, session} <- start(opts) do
      try do
        case login(session, opts) do
          :ok -> run_steps(steps, session, opts, io, secrets)
          {:error, reason} -> {:could_not_run, redact("could not log in: " <> reason, secrets)}
          {:page, reason} -> failed_login(redact(reason, secrets), io)
        end
      after
        Watch.detach()
        Wallaby.end_session(session)
      end
    end
  end

  # -- before a browser exists ------------------------------------------------------------------

  @doc false
  @spec resolve([Steps.step()], %{optional(String.t()) => String.t()}) ::
          {:ok, [Steps.step()]} | {:failed, pos_integer, String.t(), String.t()}
  def resolve(steps, paths) do
    Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, acc} ->
      case resolve_step(step, paths) do
        {:ok, step} -> {:cont, {:ok, [step | acc]}}
        {:error, reason} -> {:halt, {:failed, step.n, step.text, reason}}
      end
    end)
    |> case do
      {:ok, steps} -> {:ok, Enum.reverse(steps)}
      failed -> failed
    end
  end

  defp print_failure({:failed, n, text, reason} = failed, io) do
    IO.puts(io, "FAILED step #{n}: #{text}\n  #{reason}")
    failed
  end

  defp print_failure(other, _io), do: other

  defp resolve_step(%{op: {:visit, {:named, name}}} = step, paths) do
    with {:ok, path} <- Map.fetch(paths, name) |> or_error("the setup has no path named #{name}"),
         :ok <- Steps.check_path(path) do
      {:ok, %{step | op: {:visit, {:path, path}}}}
    end
  end

  defp resolve_step(step, _paths), do: {:ok, step}

  defp or_error({:ok, _} = ok, _), do: ok
  defp or_error(:error, reason), do: {:error, reason}

  defp start(opts) do
    chromium = executable(opts[:chromium], "FORGE_CHROMIUM", "chromium")
    driver = executable(opts[:chromedriver], "FORGE_CHROMEDRIVER", "chromedriver")

    with {:ok, chromium} <- chromium,
         {:ok, driver} <- driver do
      capabilities = capabilities(chromium, opts)
      unless suite?(), do: configure(chromium, driver, capabilities, opts)
      start_session(capabilities)
    else
      {:error, reason} -> {:could_not_run, reason}
    end
  end

  @doc """
  Makes the suite's one browser configuration, before any test starts (`test_helper.exs`): Wallaby
  reads where chromedriver is, how long a query may take and what its logger prints from the
  application environment, which every test shares, so no test writes it. What differs per test is
  what a session is started with: its capabilities (`capabilities/2`), whose user agent names the test.
  Returns `:ok`, or `:no_browser` where this machine has no Chromium (the tests then say so).
  """
  @spec install_for_suite(String.t()) :: :ok | :no_browser
  def install_for_suite(base_url) do
    opts = [base_url: base_url]

    with {:ok, chromium} <- executable(nil, "FORGE_CHROMIUM", "chromium"),
         {:ok, driver} <- executable(nil, "FORGE_CHROMEDRIVER", "chromedriver") do
      configure(chromium, driver, capabilities(chromium, opts), opts)
      Application.put_env(:forge, :look_suite_browser, true)
    else
      {:error, _reason} -> :no_browser
    end
  end

  # True once `install_for_suite/1` has run: the application's environment is then the suite's, and
  # a look started inside a test leaves it alone.
  defp suite?, do: Application.get_env(:forge, :look_suite_browser, false)

  # An explicit path, then the devshell's variable, then `PATH`: and it has to exist.
  defp executable(given, variable, name) do
    path = given || System.get_env(variable) || System.find_executable(name)

    if is_binary(path) and File.exists?(path),
      do: {:ok, path},
      else: {:error, "no #{name}: #{variable} names #{inspect(path)}"}
  end

  # What a session is started with. In the suite the browser says which test it is the browser of,
  # in its user agent, which every request it makes carries — a service worker's and a socket's
  # included, which a header set over the DevTools protocol is not (`Forge.TestOwnerPlug`).
  defp capabilities(chromium, opts) do
    %URI{host: host, port: port} = URI.parse(Keyword.fetch!(opts, :base_url))

    args =
      [
        "--headless",
        "--disable-gpu",
        "--disable-dev-shm-usage",
        "--no-first-run",
        "--hide-scrollbars",
        # Every request but the app's own goes to a port nothing listens on, so a link or a
        # redirect to elsewhere does not load. `<-loopback>` removes the implicit bypass of
        # loopback, so other loopback ports (another job's) are refused too.
        "--proxy-server=127.0.0.1:1",
        "--proxy-bypass-list=<-loopback>;#{host}:#{port}"
      ] ++ sandbox_args() ++ owner_args()

    %{
      unhandledPromptBehavior: "accept",
      loggingPrefs: %{browser: "ALL"},
      chromeOptions: %{args: args, binary: chromium}
    }
  end

  defp owner_args do
    if suite?(), do: ["--user-agent=" <> suite_user_agent()], else: []
  end

  # Headless Chromium's own agent with the test's token on the end, so a page that reads the agent
  # reads what it would anyway.
  defp suite_user_agent do
    Forge.TestOwnerPlug.user_agent(
      "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessChrome/120.0.0.0 Safari/537.36",
      Forge.TestOwnerPlug.test_pid()
    )
  end

  defp configure(chromium, driver, capabilities, opts) do
    Application.put_env(:wallaby, :chromedriver,
      path: driver,
      binary: chromium,
      capabilities: capabilities
    )

    Application.put_env(:wallaby, :max_wait_time, Keyword.get(opts, :wait, 5_000))
    Application.put_env(:wallaby, :screenshot_on_failure, false)
    # Wallaby prints the browser's console to standard output by default, which is noise a look's
    # line per step drowns in, and a page's console may carry a URL with a token in it.
    Application.put_env(:wallaby, :js_logger, nil)
  end

  # Chromium's own sandbox needs user namespaces, which some machines refuse. `FORGE_LOOK_NO_SANDBOX=1`
  # turns it off for the browser that then loads only the app's made-up pages inside a network
  # namespace; it is never the default.
  defp sandbox_args,
    do: if(System.get_env("FORGE_LOOK_NO_SANDBOX") == "1", do: ["--no-sandbox"], else: [])

  # **Two chromedrivers to a BEAM, each given forty seconds to answer.** Wallaby starts a pool of
  # chromedrivers when it starts, one per online scheduler (`Wallaby.Chrome.init/1`), and each gives
  # itself a fixed ten seconds to answer (`Chromedriver.Server`'s `startup_timeout`, which that pool
  # does not pass on). The gate runs three platform partitions side by side, so a machine of seven
  # schedulers started twenty-one chromedrivers at the same moment as it compiled; when that overran
  # ten seconds the servers gave up together, and every browser test after the first in that partition
  # failed with "timeout waiting for chromedriver to be ready" or "the pool was not there".
  #
  # Two things are done about it, neither of which Wallaby lets a caller ask for:
  #
  #  * The pool Wallaby starts is **replaced by one of forge's own** (`ensure_pool/0`), the same
  #    `PartitionSupervisor` under the same name with two partitions, whose servers are given
  #    `@driver_wait_ms` to answer. A chromedriver takes any number of sessions, so two is enough.
  #    A driver that is late by more than Wallaby's ten seconds is ready within the forty (the test
  #    uses eleven, and shows only that the server is ready, not that a browser starts from it); one
  #    that never answers ends the start, as a could-not-run, after the same forty seconds (the
  #    exits that come of it are `open_session/2`'s; the forty seconds are not tested).
  #  * The scheduler count is lowered for the moment Wallaby reads it, and put back, so that the pool
  #    Wallaby starts first, which is stopped again at once, is two chromedrivers and not seven. Nothing
  #    but a test that read the scheduler count would notice, in the milliseconds it takes (so none
  #    does: `browser_test.exs` reads the pool). The lock is so that two tests starting at once read it
  #    once.
  @chromedrivers 2
  @pool_id :forge_chromedrivers
  # A `PartitionSupervisor`'s child id is its *name* (`PartitionSupervisor.child_spec/1`), so Wallaby's
  # pool is the child `Wallaby.Chromedrivers` of its driver supervisor.
  @wallaby_pool_id Wallaby.Chromedrivers
  @driver_wait_ms 40_000

  @doc false
  @spec start_wallaby() :: {:ok, [atom]} | {:error, term}
  def start_wallaby do
    start_wallaby(%{
      online: &System.schedulers_online/0,
      started?: &pool_up?/0,
      set_online: &:erlang.system_flag(:schedulers_online, &1),
      start: fn ->
        with {:ok, started} <- Application.ensure_all_started(:wallaby),
             :ok <- ensure_pool() do
          {:ok, started}
        end
      end
    })
  end

  @doc """
  The child spec of one of forge's chromedrivers: Wallaby's own server, given `wait_ms` to answer
  instead of ten seconds. Public for the test that starts one against a driver that is late.
  """
  @spec driver_spec(String.t(), timeout) :: Supervisor.child_spec()
  def driver_spec(path, wait_ms \\ @driver_wait_ms) do
    Wallaby.Chrome.Chromedriver.Server.child_spec([path, [startup_timeout: wait_ms]])
  end

  # Forge's pool is up when something is registered under Wallaby's name **and** it is the one forge
  # put there: Wallaby's own, until `ensure_pool/0` has replaced it, is not.
  defp pool_up? do
    Process.whereis(Wallaby.Chromedrivers) != nil and
      match?(%{@pool_id => pid} when is_pid(pid), pool_children())
  end

  defp pool_children do
    for {id, child, _type, _modules} <- Supervisor.which_children(Wallaby.Driver.Supervisor),
        into: %{},
        do: {id, child}
  catch
    :exit, _ -> %{}
  end

  # Stops the pool Wallaby started, and starts forge's under the same supervisor and the same name,
  # or starts it again when it is not running. What `Wallaby.Chrome.start_session/1` asks for is
  # the name `Wallaby.Chromedrivers`, nothing about who started it.
  defp ensure_pool do
    children = pool_children()

    if Map.has_key?(children, @wallaby_pool_id) do
      :ok = Supervisor.terminate_child(Wallaby.Driver.Supervisor, @wallaby_pool_id)
      :ok = Supervisor.delete_child(Wallaby.Driver.Supervisor, @wallaby_pool_id)
    end

    case children[@pool_id] do
      pid when is_pid(pid) -> :ok
      _ -> start_pool(Map.has_key?(children, @pool_id))
    end
  catch
    :exit, reason -> {:error, {:pool, reason}}
  end

  defp start_pool(known?) do
    with {:ok, path} <- Wallaby.Chrome.find_chromedriver_executable() do
      result =
        if known?,
          do: Supervisor.restart_child(Wallaby.Driver.Supervisor, @pool_id),
          else: Supervisor.start_child(Wallaby.Driver.Supervisor, pool_spec(path))

      case result do
        {:ok, _} -> :ok
        {:ok, _, _} -> :ok
        {:error, reason} -> {:error, {:pool, reason}}
      end
    end
  end

  @doc """
  The child spec of the pool: `@chromedrivers` of `driver_spec/2` under a `PartitionSupervisor`
  registered as `Wallaby.Chromedrivers`, the name Wallaby looks its chromedriver up by.
  """
  @spec pool_spec(String.t()) :: Supervisor.child_spec()
  def pool_spec(path) do
    %{
      id: @pool_id,
      type: :supervisor,
      start:
        {PartitionSupervisor, :start_link,
         [
           [
             child_spec: driver_spec(path),
             name: Wallaby.Chromedrivers,
             partitions: @chromedrivers
           ]
         ]}
    }
  end

  @doc "How long a chromedriver is given to answer, and a session to wait for one, in milliseconds."
  @spec driver_wait_ms() :: pos_integer
  def driver_wait_ms, do: @driver_wait_ms

  # What `start_wallaby/0` does, with the four things it touches passed in, so that a test can watch
  # the order on a machine of any size without writing the VM's scheduler count, which another test
  # may be reading (`start_wallaby_test.exs`).
  @doc false
  @spec start_wallaby(%{
          online: (-> pos_integer),
          started?: (-> boolean),
          set_online: (pos_integer -> any),
          start: (-> term)
        }) :: term
  def start_wallaby(deps) do
    :global.trans({{__MODULE__, :wallaby}, self()}, fn ->
      count = deps.online.()

      # Started already: nothing is read again, and the count is left alone.
      if deps.started?.() do
        deps.start.()
      else
        deps.set_online.(min(count, @chromedrivers))

        try do
          deps.start.()
        after
          deps.set_online.(count)
        end
      end
    end)
  end

  defp start_session(capabilities),
    do:
      open_session(capabilities, %{
        start_wallaby: &start_wallaby/0,
        session: &Wallaby.start_session/1
      })

  # Everything between "no browser yet" and a browser, **and every way it can fail, is a
  # could-not-run**: an error tuple, a raise (Wallaby raises "timeout waiting for chromedriver to be
  # ready") and an exit. The exits are what this was written for: `Wallaby.Chrome.start_session/1`
  # calls a chromedriver server that has given up, or is not there, with a `GenServer.call`, which
  # exits, and an exit leaves a `rescue` and kills the test with a trace instead of the could-not-run
  # that `bin/look` and the gate both draw their line at (`docs/design/look.md` § What a failure is).
  # The two functions it touches are passed in so that a test can make each of them fail without
  # touching the suite's pool.
  @doc false
  @spec open_session(map, %{
          start_wallaby: (-> {:ok, term} | {:error, term}),
          session: (keyword -> {:ok, Wallaby.Session.t()} | {:error, term})
        }) :: {:ok, Wallaby.Session.t()} | {:could_not_run, String.t()}
  def open_session(capabilities, deps) do
    case deps.start_wallaby.() do
      {:ok, _} ->
        case deps.session.(capabilities: capabilities, readiness_timeout: @driver_wait_ms) do
          {:ok, session} ->
            {:ok, session}

          {:error, reason} ->
            {:could_not_run, "the browser would not start: " <> inspect(reason, limit: 8)}
        end

      {:error, reason} ->
        {:could_not_run, "the browser or its driver is unusable: " <> inspect(reason, limit: 8)}
    end
  rescue
    e -> {:could_not_run, "the browser would not start: " <> Exception.message(e)}
  catch
    :exit, reason ->
      {:could_not_run,
       "the browser would not start: " <> String.slice(Exception.format_exit(reason), 0, 300)}
  end

  # -- logging in -------------------------------------------------------------------------------

  # The first request is refused by the guard (a 403 page has the app's origin all the same,
  # which is what a cookie needs); then the token goes in, then the user's own magic link, so the
  # app's login is what runs and not a shortcut around it.
  defp login(session, opts) do
    base = opts[:base_url]
    Watch.attach()

    try do
      session |> Browser.visit(base <> "/")

      if opts[:token],
        do: Browser.set_cookie(session, Guard.cookie(), opts[:token], httpOnly: true)

      if opts[:login_token] do
        session |> Browser.visit(base <> "/users/log-in/" <> opts[:login_token])
        await_login_page(session)
        session |> Browser.click(Query.css("#login_form button", at: 0, count: nil, minimum: 1))
        wait_for_path(session, "/users/log-in/", false)
      end

      _ = Watch.drain()
      :ok
    rescue
      e ->
        reason = Exception.message(e) <> " (on #{where(session)})"

        # **A page that breaks is the change's fault and not the machine's.** The login page is the
        # first to load the app's script, so a script error shared by every page, or a crash the
        # platform reports, lands here first; reported as "could not run" it would be excused as a
        # fault of the machine (exit 2) instead of failing the run (exit 1).
        case Watch.drain() do
          [] when not is_struct(e, Wallaby.JSError) -> {:error, reason}
          events -> {:page, reason <> platform_said(events)}
        end
    end
  end

  defp platform_said([]), do: ""
  defp platform_said(events), do: "; the platform reported: " <> Enum.join(events, "; ")

  defp where(session) do
    path = Browser.current_path(session)
    body = session |> Browser.page_source() |> String.replace(~r/\s+/, " ")
    error = if match = Regex.run(~r/ERR_[A-Z_]+/, body), do: " (" <> hd(match) <> ")", else: ""
    "#{path}: #{String.slice(body, 0, 200)}#{error}"
  rescue
    e -> "a page that would not say (#{Exception.message(e) |> String.slice(0, 200)})"
  end

  # **A click before the page's LiveView has joined is lost**: its `phx-submit` is pushed over a
  # socket that is not there yet and the page stays on the link for good. On a machine running
  # several browsers at once (the suite's browser tests are async) the join can take longer than the
  # click does to arrive, which is the likely cause of "the login did not complete" failing a
  # different browser test in each of three gate runs (not reproduced by hand: this is a reading).
  # A step waits for the join (`connected/2`); the login now does too.
  defp await_login_page(session) do
    case await_connected(session, @login_connect_ms) do
      :ok -> :ok
      {:error, reason} -> raise reason
    end
  end

  defp wait_for_path(session, prefix, expect_on, tries \\ 150) do
    on? = session |> Browser.current_path() |> String.starts_with?(prefix)

    cond do
      on? == expect_on -> :ok
      tries == 0 -> raise "the login did not complete"
      true -> Process.sleep(100) && wait_for_path(session, prefix, expect_on, tries - 1)
    end
  end

  defp failed_login(reason, io) do
    IO.puts(io, "FAILED while logging in:\n  #{reason}")
    {:failed, 0, "log in", reason}
  end

  # -- the steps --------------------------------------------------------------------------------

  defp run_steps(steps, session, opts, io, secrets) do
    state = %{width: :desktop, base: opts[:base_url]}
    total = length(steps)

    Enum.reduce_while(steps, {:ok, state}, fn step, {:ok, state} ->
      step = %{step | text: redact(step.text, secrets)}
      IO.puts(io, "step #{step.n}/#{total}: #{step.text}")

      case guarded(step, session, state, io) do
        {:ok, state} ->
          {:cont, {:ok, state}}

        {:error, reason} ->
          reason = redact(reason, secrets)
          IO.puts(io, "FAILED step #{step.n}: #{step.text}\n  #{reason}")
          {:halt, {:failed, step.n, step.text, reason}}
      end
    end)
    |> case do
      {:ok, _} ->
        IO.puts(io, "ok: #{total} steps")
        :ok

      failed ->
        failed
    end
  end

  defp guarded(step, session, state, io) do
    state = apply_step(step.op, session, state, io)
    after_step(step.op, session, state)
  rescue
    e -> {:error, clip(Exception.message(e))}
  catch
    {:look_failed, reason} -> {:error, reason}
  end

  defp apply_step({:width, width}, session, state, _io) do
    {w, h} = Steps.size(width)
    Browser.resize_window(session, w, h)
    %{state | width: width}
  end

  defp apply_step({:visit, {:path, path}}, session, state, _io) do
    Browser.visit(session, state.base <> path)
    state
  end

  defp apply_step({:click, target}, session, state, _io) do
    Browser.find(session, query(target), fn [first | _] -> Wallaby.Element.click(first) end)
    state
  end

  defp apply_step({:fill, css, value}, session, state, _io) do
    Browser.fill_in(session, Query.css(css), with: value)
    state
  end

  defp apply_step({:wait, target}, session, state, _io) do
    Browser.find(session, query(target))
    state
  end

  defp apply_step({:text, css}, session, state, io) do
    IO.puts(io, "  = " <> (session |> Browser.text(Query.css(css)) |> clip()))
    state
  end

  # The page's height is the document's plus what its own scroller holds below the fold: a page
  # drawn in the frame fills the viewport exactly and scrolls inside `[data-scroller]`, so the
  # document alone is never taller than the window (`docs/design/ui.md` § The frame). What is
  # resized is the *window*, which is taller than the viewport by the browser's own bars even
  # headless, so that difference is added or the foot of the page is cut off by it.
  @page_height """
  const scroller = document.querySelector("[data-scroller]")
  const hidden = scroller ? scroller.scrollHeight - scroller.clientHeight : 0
  const chrome = Math.max(window.outerHeight - window.innerHeight, 0)
  return document.documentElement.scrollHeight + hidden + chrome
  """

  defp apply_step({:shot, :page, file}, session, state, _io) do
    {w, h} = Steps.size(state.width)

    height = session |> js(@page_height) |> min(@max_height) |> max(h)

    Browser.resize_window(session, w, height)

    try do
      write_file(file, session.driver.take_screenshot(session))
    after
      Browser.resize_window(session, w, h)
    end

    state
  end

  # Not a step a list can name — `Forge.Look.Steps` never makes it — but one the gate's browser
  # test runs between the others, for what only a script can do to a page: drop its socket, move
  # a button. It raises to fail.
  defp apply_step({:call, fun}, session, state, _io) do
    fun.(session)
    state
  end

  defp apply_step({:shot, {:css, css}, file}, session, state, _io) do
    element = Browser.find(session, Query.css(css))

    {:ok, %{"value" => data}} = Wallaby.HTTPClient.request(:get, element.url <> "/screenshot")
    write_file(file, Base.decode64!(data))
    state
  end

  # The element's markup as the browser has it now — after the LiveView joined and every patch —
  # for a simulation page to start from (`docs/design/look.md` § Simulating a change).
  defp apply_step({:html, css, file}, session, state, _io) do
    Browser.find(session, Query.css(css))
    markup = js(session, "return document.querySelector(#{Jason.encode!(css)}).outerHTML")
    write_file(file, markup)
    state
  end

  # A text target is the deepest element holding the text itself, which is what a person points
  # at; `Wallaby.Query.text/1` would match every ancestor up to `<html>`.
  defp query({:css, css}), do: Query.css(css, count: nil, minimum: 1)

  defp query({:text, text}) do
    literal = if String.contains?(text, "\""), do: "'#{text}'", else: "\"#{text}\""
    # `normalize-space(.)` and not `text()`, which in XPath 1.0 reads only an element's first text
    # node: `<button><span class="icon"></span> Save</button>` and `Ticket <b>41</b> admitted`
    # both hold their text in more than one.
    Query.xpath(
      "//*[contains(normalize-space(.), #{literal}) and not(*[contains(normalize-space(.), #{literal})])]",
      count: nil,
      minimum: 1
    )
  end

  # A relative path is relative to where `bin/look` was run, which `bin/look` says in
  # `FORGE_LOOK_CALLER_DIR` because the task itself runs in `platform/`.
  defp write_file(file, bytes) do
    file =
      Path.expand(
        file,
        ForgeTest.Config.get_env(:forge, :look_caller_dir) ||
          System.get_env("FORGE_LOOK_CALLER_DIR") ||
          File.cwd!()
      )

    File.mkdir_p!(Path.dirname(file))
    File.write!(file, bytes)
  end

  # -- after every step -------------------------------------------------------------------------

  defp after_step(op, session, state) do
    # Any driver call reads the browser's log, where a script error is raised as one.
    url = Browser.current_url(session)

    with :ok <- watch(),
         :ok <- origin(url, state.base),
         :ok <- connected(op, session),
         :ok <- phone_width(state.width, session) do
      {:ok, state}
    end
  end

  defp watch do
    case Watch.drain() do
      [] -> :ok
      events -> {:error, "the platform reported: " <> Enum.join(events, "; ")}
    end
  end

  @doc false
  @spec origin(String.t(), String.t()) :: :ok | {:error, String.t()}
  def origin(url, base) do
    a = URI.parse(url)
    b = URI.parse(base)

    if {a.scheme, a.host, a.port} == {b.scheme, b.host, b.port},
      do: :ok,
      else: {:error, "navigated outside the app: " <> clip(url)}
  end

  defp connected({:visit, _}, session), do: await_connected(session, @connect_ms)
  defp connected(_op, _session), do: :ok

  defp await_connected(session, left) do
    case js(
           session,
           ~s|var m=document.querySelector('[data-phx-main]'); return m===null ? "none" : (m.classList.contains("phx-connected") ? "yes" : "no")|
         ) do
      state when state in ["none", "yes"] -> :ok
      _ when left <= 0 -> {:error, "LiveView did not connect"}
      _ -> Process.sleep(100) && await_connected(session, left - 100)
    end
  end

  defp phone_width(:phone, session) do
    [scroll, client] =
      js(
        session,
        "return [document.documentElement.scrollWidth, document.documentElement.clientWidth]"
      )

    if overflow?(scroll, client),
      do: {:error, "page is wider than the phone viewport (#{scroll}px in #{client}px)"},
      else: :ok
  end

  defp phone_width(_width, _session), do: :ok

  @doc false
  @spec overflow?(number, number) :: boolean
  def overflow?(scroll_width, client_width), do: scroll_width > client_width

  @doc false
  @spec script(Wallaby.Session.t(), String.t()) :: term
  def script(session, source), do: js(session, source)

  defp js(session, script) do
    ref = make_ref()
    me = self()
    Browser.execute_script(session, script, [], fn value -> send(me, {ref, value}) end)

    receive do
      {^ref, value} -> value
    after
      5_000 -> throw({:look_failed, "the browser did not answer a script"})
    end
  end

  # -- text -------------------------------------------------------------------------------------

  @doc false
  @spec redact(String.t(), [String.t()]) :: String.t()
  def redact(text, secrets), do: Enum.reduce(secrets, text, &String.replace(&2, &1, "[redacted]"))

  defp clip(text), do: String.slice(text, 0, 600)
end
