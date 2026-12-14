defmodule Forge.RuntimeConfigTest do
  @moduledoc """
  What `config/runtime.exs` decides for a release, read the way a release reads it.

  Two things live here: the endpoint's address, and what a release does about mail. Both are
  decided by files nothing else reads, in an order that is easy to get wrong.

  The endpoint's address is a security property rather than a preference. `force_ssl` is
  configured with `rewrite_on: [:x_forwarded_proto]`, so the platform decides it is on TLS by
  believing a request header, and that header is only trustworthy while the proxy is the only
  thing that can send one. An address the proxy does not own is an address from which a session
  cookie can be accepted over cleartext.

  Nothing else could have caught what this caught. `config/prod.exs` says loopback and says why;
  `runtime.exs` is read afterwards and `Config` deep-merges keyword lists, so a single
  `ip: {0, 0, 0, 0, 0, 0, 0, 0}` left there by the Phoenix generator won — quietly, on every
  release, in a file that reads as though the first one decided it. So this reads both files in
  order, merges them as `Config` does, and asserts the address that actually comes out.

  **Why end to end.** `config/runtime.exs` evaluated in a VM of its own with a real system
  environment.
  """

  use ForgeTest.Case, tier: :e2e

  @prod Path.expand("../../config/prod.exs", __DIR__)
  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  @required %{
    "SECRET_KEY_BASE" => String.duplicate("s", 64),
    "DATABASE_URL" => "ecto://forge:forge@localhost/forge"
  }

  # Cleared for the duration: each one would otherwise let whatever is in the shell that ran the
  # suite decide what this reads, and two of them are exactly what is under test. `SSL_CERT_FILE`
  # is in the list because the mailer reads it for its trust anchors and a devshell sets it.
  @cleared ~w(FORGE_HTTP_IP PORT PHX_HOST FORGE_VAPID_PUBLIC_KEY SSL_CERT_FILE
              FORGE_ARCHIVE_DAYS FORGE_HARNESS_RETENTION_DAYS
              FORGE_MAX_WORKERS FORGE_LFS_MAX_OBJECT_BYTES FORGE_MAIL_FROM FORGE_MAIL_FROM_NAME
              ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN
              FORGE_CLAUDE_EXECUTABLE FORGE_CLAUDE_MODEL FORGE_CLAUDE_EFFORT
              FORGE_SMTP_HOST FORGE_SMTP_PORT FORGE_SMTP_TLS FORGE_SMTP_CACERTFILE
              FORGE_SMTP_USERNAME FORGE_SMTP_PASSWORD
              FORGE_OIDC_PROVIDERS
              FORGE_OIDC_ACME_NAME FORGE_OIDC_ACME_ISSUER FORGE_OIDC_ACME_CLIENT_ID
              FORGE_OIDC_ACME_CLIENT_SECRET FORGE_OIDC_ACME_SCOPE
              FORGE_OIDC_MY_IDP_ISSUER FORGE_OIDC_MY_IDP_CLIENT_ID
              FORGE_OIDC_MY_IDP_CLIENT_SECRET FORGE_OIDC_ACME_ID_TOKEN_ALG)

  # The variables the next `release/0` has, kept for this test's process only: the files are read
  # in a VM of their own that has exactly these (`Forge.RuntimeConfigRead`), and none is set in this
  # one, which every other test shares.
  setup do
    Process.put(:env, @required)
    :ok
  end

  defp set(name, value), do: Process.put(:env, Map.put(Process.get(:env), name, value))

  defp release do
    Forge.RuntimeConfigRead.read([@prod, @runtime], :prod, Process.get(:env), @cleared)
  end

  defp endpoint, do: get_in(release(), [:forge, ForgeWeb.Endpoint])
  defp mailer, do: get_in(release(), [:forge, Forge.Mailer])
  defp oidc, do: get_in(release(), [:forge, Forge.Accounts.Oidc])

  test "a release binds loopback, so only the proxy can claim the request was on TLS" do
    assert endpoint()[:http][:ip] == {127, 0, 0, 1}
    assert endpoint()[:http][:port] == 4000
  end

  test "FORGE_HTTP_IP is what widens it, and it survives the prod block" do
    set("FORGE_HTTP_IP", "10.0.2.2")

    assert endpoint()[:http][:ip] == {10, 0, 2, 2}

    # Widening the binding must not cost the port, which lives in the same keyword list.
    assert endpoint()[:http][:port] == 4000
  end

  test "an address that is not one is refused at boot rather than ignored" do
    set("FORGE_HTTP_IP", "0.0.0.0/0")

    assert_raise RuntimeError, ~r/FORGE_HTTP_IP must be an IP address/, &endpoint/0
  end

  # The host is what `check_origin` and every generated URL are built from, and it is the one
  # thing the proxy cannot supply for us.
  test "the public host comes from PHX_HOST" do
    set("PHX_HOST", "forge.example.org")

    assert endpoint()[:url][:host] == "forge.example.org"
    assert endpoint()[:url][:scheme] == "https"
  end

  # The probe is the one request with no proxy in front of it: a container runtime asks the
  # container's own address over cleartext, so with `/health` inside `force_ssl` it gets a 301
  # and reads the container as unhealthy. `ForgeWeb.HealthTest` proves the route answers; this
  # is the half of it that lives in configuration.
  test "the health probe is outside force_ssl, or it is answered with a redirect" do
    assert "/health" in endpoint()[:force_ssl][:exclude][:paths]

    # The hosts are Plug.SSL's own default, which naming `:exclude` at all replaces.
    assert "localhost" in endpoint()[:force_ssl][:exclude][:hosts]
  end

  # **The node's own key is gone** (`docs/design/credentials.md`): not a fallback, not a seed. A
  # node upgraded with either variable still set must not have it reach a machine or a job, so
  # what a release reads is asserted with both set.
  test "no node-wide agent credential is read, whatever the environment says" do
    set("ANTHROPIC_API_KEY", "sk-ant-api03-node")
    set("CLAUDE_CODE_OAUTH_TOKEN", "sk-ant-oat01-node")

    harness_opts = get_in(release(), [:forge, Forge.Jobs, :harness_opts]) || []

    refute Keyword.has_key?(harness_opts, :credential)
    refute inspect(release(), limit: :infinity) =~ "sk-ant-api03-node"
    refute inspect(release(), limit: :infinity) =~ "sk-ant-oat01-node"
  end

  # **A variable that is present and empty is not a setting.** What this file can say is that
  # the platform's own release reads none of the three: `harness_env/0` forwards `model` and
  # `effort` to a machine it provisions, so an empty one would be minted into that machine, and
  # it never forwards `executable` at all.
  #
  # The broken spawn an empty `executable` causes belongs to the *worker's* release, which reads
  # the key — `ForgeWorker.Harness.ClaudeCode.command/3` — and
  # `worker/test/forge_worker/runtime_config_test.exs` is the test that holds that rule. Round
  # three of this ticket's review found this comment claiming the behaviour for the file it is
  # not in.
  test "a harness variable set to nothing configures nothing" do
    set("FORGE_CLAUDE_EXECUTABLE", "")
    set("FORGE_CLAUDE_MODEL", "")
    set("FORGE_CLAUDE_EFFORT", "")

    harness_opts = get_in(release(), [:forge, Forge.Jobs, :harness_opts]) || []

    refute Keyword.has_key?(harness_opts, :executable)
    refute Keyword.has_key?(harness_opts, :model)
    refute Keyword.has_key?(harness_opts, :effort)
  end

  # The other half of the same rule: a variable that does say something is still read.
  test "a harness variable that names something is configured" do
    set("FORGE_CLAUDE_EXECUTABLE", "/bin/claude")
    set("FORGE_CLAUDE_MODEL", "opus")
    set("FORGE_CLAUDE_EFFORT", "high")

    harness_opts = get_in(release(), [:forge, Forge.Jobs, :harness_opts]) || []

    assert harness_opts[:executable] == "/bin/claude"
    assert harness_opts[:model] == "opus"
    assert harness_opts[:effort] == "high"
  end

  # `FORGE_MAX_WORKERS` was read into `Forge.Workers, :max_workers` long after its last reader
  # went: how many machines may exist is a template's column (`Forge.Workers.create_from/1`), and
  # a node-wide number that configures nothing is worse than no setting, because
  # `nix/platform-image.nix` set it to 0 and documented it as the reason a container provisions
  # nothing. Putting the key back makes this fail, which is the whole point of it.
  test "no node-wide machine ceiling is configured, whatever the environment says" do
    set("FORGE_MAX_WORKERS", "7")

    refute Keyword.has_key?(get_in(release(), [:forge, Forge.Workers]) || [], :max_workers)
  end

  # The per-object limit of Git LFS (`docs/design/git-hosting.md` § Git LFS): unset leaves the 2 GiB
  # in `Forge.Git.Lfs`, and a number replaces it.
  test "FORGE_LFS_MAX_OBJECT_BYTES sets the LFS object limit and unset sets nothing" do
    refute Keyword.has_key?(get_in(release(), [:forge, Forge.Jobs]) || [], :lfs_max_object_bytes)

    set("FORGE_LFS_MAX_OBJECT_BYTES", "4096")
    assert get_in(release(), [:forge, Forge.Jobs])[:lfs_max_object_bytes] == 4096
  end

  # Archiving (`docs/design/storage.md` § Retention and archiving): the number of days is one
  # variable, and the one it replaces stops the release rather than being read as something else.
  describe "archiving" do
    defp archive_days, do: get_in(release(), [:forge, Forge.Archiving])

    test "FORGE_ARCHIVE_DAYS sets the days and unset sets nothing" do
      assert archive_days() == nil

      set("FORGE_ARCHIVE_DAYS", "45")
      assert archive_days()[:days] == 45
    end

    test "a number of days that is not one is refused at boot rather than ignored" do
      for bad <- ["0", "-3", "x", "30.5", "30 days"] do
        set("FORGE_ARCHIVE_DAYS", bad)
        assert_raise RuntimeError, ~r/FORGE_ARCHIVE_DAYS must be a whole number/, &archive_days/0
      end
    end

    test "FORGE_HARNESS_RETENTION_DAYS stops the release and names what replaces it" do
      set("FORGE_HARNESS_RETENTION_DAYS", "30")
      assert_raise RuntimeError, ~r/FORGE_ARCHIVE_DAYS/, &archive_days/0
    end
  end

  describe "mail" do
    # Development and a node with no relay must both come out the other side unchanged: nothing
    # under `Forge.Mailer` here means `config.exs`'s local adapter is what runs.
    test "without a relay, runtime.exs decides nothing and the local adapter stands" do
      assert mailer() == nil
    end

    test "FORGE_SMTP_HOST switches the release onto SMTP" do
      set("FORGE_SMTP_HOST", "smtp.example.org")
      set("FORGE_SMTP_USERNAME", "forge@example.org")
      set("FORGE_SMTP_PASSWORD", "hunter2")
      set("SSL_CERT_FILE", "/etc/ssl/certs/ca-bundle.crt")

      config = mailer()

      assert config[:adapter] == Swoosh.Adapters.SMTP
      assert config[:relay] == "smtp.example.org"
      assert config[:port] == 587
      assert config[:username] == "forge@example.org"
      assert config[:password] == "hunter2"
      assert config[:auth] == :always
      assert config[:no_mx_lookups] == true
    end

    # gen_smtp's own default is `[{versions, [...]}]` and no verification at all, on the
    # connection that carries the relay password. Drop the options and this is what notices.
    test "STARTTLS is the default, and the certificate is actually checked" do
      set("FORGE_SMTP_HOST", "smtp.example.org")
      set("SSL_CERT_FILE", "/etc/ssl/certs/ca-bundle.crt")

      config = mailer()

      assert config[:ssl] == false
      assert config[:tls] == :always
      assert config[:tls_options][:verify] == :verify_peer
      assert config[:tls_options][:cacertfile] == ~c"/etc/ssl/certs/ca-bundle.crt"
      assert config[:tls_options][:server_name_indication] == ~c"smtp.example.org"

      # Without this, a certificate valid for any host verifies against every host: `verify_peer`
      # checks the chain, and the hostname match is a separate step OTP will skip by default for
      # a protocol it does not recognise.
      assert is_function(config[:tls_options][:customize_hostname_check][:match_fun], 2)
    end

    # Implicit TLS is a different key for the same check: gen_smtp makes that connection with
    # `sockopts` and never looks at `tls_options`, so verification set on the wrong one is
    # verification that does not happen.
    test "implicit TLS verifies through sockopts instead" do
      set("FORGE_SMTP_HOST", "smtp.example.org")
      set("FORGE_SMTP_TLS", "ssl")
      set("FORGE_SMTP_PORT", "465")
      set("FORGE_SMTP_CACERTFILE", "/srv/relay-ca.pem")

      config = mailer()

      assert config[:ssl] == true
      assert config[:port] == 465
      assert config[:sockopts][:verify] == :verify_peer
      assert config[:sockopts][:cacertfile] == ~c"/srv/relay-ca.pem"
      refute Keyword.has_key?(config, :tls_options)
    end

    # The named file wins over the ambient one, because a relay with its own CA is exactly the
    # case where the system bundle is the wrong answer.
    test "FORGE_SMTP_CACERTFILE outranks SSL_CERT_FILE" do
      set("FORGE_SMTP_HOST", "smtp.example.org")
      set("SSL_CERT_FILE", "/etc/ssl/certs/ca-bundle.crt")
      set("FORGE_SMTP_CACERTFILE", "/srv/relay-ca.pem")

      assert mailer()[:tls_options][:cacertfile] == ~c"/srv/relay-ca.pem"
    end

    # Not asserted, deliberately: with neither file named the anchors come from
    # `:public_key.cacerts_get/0`, which reads the machine's own trust store and raises on a
    # machine that has none. A test of that is a test of the machine the suite runs on.

    # A relay that wants no credentials must not be offered `nil` as a username, which is what
    # gen_smtp's `:if_available` would do with the keys present and empty.
    test "no username means no authentication rather than an empty one" do
      set("FORGE_SMTP_HOST", "smtp.example.org")
      set("SSL_CERT_FILE", "/etc/ssl/certs/ca-bundle.crt")

      config = mailer()

      assert config[:auth] == :never
      refute Keyword.has_key?(config, :username)
      refute Keyword.has_key?(config, :password)
    end

    test "a TLS mode that is not one is refused at boot rather than ignored" do
      set("FORGE_SMTP_HOST", "smtp.example.org")
      set("FORGE_SMTP_TLS", "maybe")
      set("SSL_CERT_FILE", "/etc/ssl/certs/ca-bundle.crt")

      assert_raise RuntimeError, ~r/FORGE_SMTP_TLS must be ssl, starttls or none/, &mailer/0
    end

    # The compiled default is `contact@example.com`, an address no node owns and a relay refuses.
    test "FORGE_MAIL_FROM replaces the placeholder sender" do
      set("FORGE_MAIL_FROM", "forge@example.org")

      assert get_in(release(), [:forge, :mail_from]) == {"Forge", "forge@example.org"}

      set("FORGE_MAIL_FROM_NAME", "acme forge")
      assert get_in(release(), [:forge, :mail_from]) == {"acme forge", "forge@example.org"}
    end
  end

  describe "OIDC providers" do
    # The key is written even when nobody configured an issuer, because `Oidc.providers/0`
    # reading an absent key and reading an empty list are otherwise the same answer.
    test "a node with no issuers still says so" do
      assert oidc()[:providers] == []
    end

    test "a named provider is built from its own prefixed variables" do
      set("FORGE_OIDC_PROVIDERS", "acme")
      set("FORGE_OIDC_ACME_ISSUER", "https://id.acme.example")
      set("FORGE_OIDC_ACME_CLIENT_ID", "forge")
      set("FORGE_OIDC_ACME_CLIENT_SECRET", "sh!")

      assert [provider] = oidc()[:providers]
      assert provider.id == "acme"
      assert provider.issuer == "https://id.acme.example"
      assert provider.client_id == "forge"
      assert provider.client_secret == "sh!"

      # The two defaults: the id stands in for a display name, and the scope is the one that
      # actually yields an address. `openid` is added by assent and is not named here.
      assert provider.name == "acme"
      assert provider.scope == "email profile"

      # Almost every issuer, and what `assent` would assume anyway.
      assert provider.id_token_alg == "RS256"
    end

    # An issuer on anything else could not be used at all before this existed: `assent` compares
    # the token's `alg` against one expected value, so the node refused every login and said only
    # what it says when an issuer is unreachable.
    test "an issuer that signs with something other than RS256 can be named" do
      set("FORGE_OIDC_PROVIDERS", "acme")
      set("FORGE_OIDC_ACME_ISSUER", "https://id.acme.example")
      set("FORGE_OIDC_ACME_CLIENT_ID", "forge")
      set("FORGE_OIDC_ACME_CLIENT_SECRET", "sh!")
      set("FORGE_OIDC_ACME_ID_TOKEN_ALG", "ES256")

      assert [provider] = oidc()[:providers]
      assert provider.id_token_alg == "ES256"
    end

    test "the display name and the scope can each be set" do
      set("FORGE_OIDC_PROVIDERS", "acme")
      set("FORGE_OIDC_ACME_ISSUER", "https://id.acme.example")
      set("FORGE_OIDC_ACME_CLIENT_ID", "forge")
      set("FORGE_OIDC_ACME_CLIENT_SECRET", "sh!")
      set("FORGE_OIDC_ACME_NAME", "Acme SSO")
      set("FORGE_OIDC_ACME_SCOPE", "email profile groups")

      assert [provider] = oidc()[:providers]
      assert provider.name == "Acme SSO"
      assert provider.scope == "email profile groups"
    end

    # The failure this prevents is a node that boots believing it has an issuer and answers every
    # login with a crash, instead of refusing to start where an operator can see it. `@enforce_keys`
    # does not catch it: it wants the key present, not the value non-nil.
    test "a provider named but not configured stops the release booting" do
      set("FORGE_OIDC_PROVIDERS", "acme")
      set("FORGE_OIDC_ACME_ISSUER", "https://id.acme.example")
      set("FORGE_OIDC_ACME_CLIENT_ID", "forge")

      assert_raise RuntimeError, ~r/FORGE_OIDC_ACME_CLIENT_SECRET is missing/, &oidc/0
    end

    test "each of the three required variables is required" do
      set("FORGE_OIDC_PROVIDERS", "acme")

      assert_raise RuntimeError, ~r/FORGE_OIDC_ACME_ISSUER is missing/, &oidc/0

      set("FORGE_OIDC_ACME_ISSUER", "https://id.acme.example")
      assert_raise RuntimeError, ~r/FORGE_OIDC_ACME_CLIENT_ID is missing/, &oidc/0
    end

    # An id is a URL segment and a variable-name fragment, and those disagree about punctuation.
    # Without the mangling, `my-idp` looks for `FORGE_OIDC_MY-IDP_ISSUER`, which no shell can set.
    test "an id with punctuation in it maps to a variable name a shell can export" do
      set("FORGE_OIDC_PROVIDERS", "my-idp")
      set("FORGE_OIDC_MY_IDP_ISSUER", "https://id.example.org")
      set("FORGE_OIDC_MY_IDP_CLIENT_ID", "forge")
      set("FORGE_OIDC_MY_IDP_CLIENT_SECRET", "sh!")

      assert [provider] = oidc()[:providers]
      assert provider.id == "my-idp"
      assert provider.issuer == "https://id.example.org"
    end

    test "the list is split on commas and tolerates the spaces around them" do
      set("FORGE_OIDC_PROVIDERS", " acme , my-idp ,")
      set("FORGE_OIDC_ACME_ISSUER", "https://id.acme.example")
      set("FORGE_OIDC_ACME_CLIENT_ID", "forge")
      set("FORGE_OIDC_ACME_CLIENT_SECRET", "sh!")
      set("FORGE_OIDC_MY_IDP_ISSUER", "https://id.example.org")
      set("FORGE_OIDC_MY_IDP_CLIENT_ID", "forge")
      set("FORGE_OIDC_MY_IDP_CLIENT_SECRET", "sh!")

      assert ["acme", "my-idp"] = Enum.map(oidc()[:providers], & &1.id)
    end
  end
end
