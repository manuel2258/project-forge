defmodule Forge.Look.SimTest do
  use ForgeTest.Case, tier: :integration

  alias Forge.Look.Sim

  # A `priv/static` of the test's own: a stylesheet naming both fonts and one it does not have.
  defp static!(dir) do
    File.mkdir_p!(Path.join(dir, "assets/css"))
    File.mkdir_p!(Path.join(dir, "fonts"))
    File.write!(Path.join(dir, "fonts/instrument-sans-var.woff2"), "sans bytes")
    File.write!(Path.join(dir, "fonts/jetbrains-mono-var.woff2"), "mono bytes")

    File.write!(Path.join(dir, "assets/css/app.css"), """
    @font-face { font-family: "Instrument Sans"; src: url("/fonts/instrument-sans-var.woff2") format("woff2"); }
    @font-face { font-family: "JetBrains Mono"; src: url( '/fonts/jetbrains-mono-var.woff2' ) format("woff2"); }
    @font-face { font-family: "Other"; src: url("/fonts/other.woff2"); }
    .frame { position: fixed; }
    """)

    dir
  end

  test "the stylesheet is copied with the two fonts inlined, since a page loads nothing from another address" do
    static = static!(ForgeTest.Case.tmp_dir())
    out = Path.join(ForgeTest.Case.tmp_dir(), "page")

    assert Sim.write!(out, static) == ~w(forge.css sim.js sim.css index.html)

    css = File.read!(Path.join(out, "forge.css"))
    assert css =~ ~s|url("data:font/woff2;base64,#{Base.encode64("sans bytes")}")|
    assert css =~ ~s|url("data:font/woff2;base64,#{Base.encode64("mono bytes")}")|
    refute css =~ "/fonts/instrument-sans-var.woff2"
    refute css =~ "/fonts/jetbrains-mono-var.woff2"
    # A font it does not know is left as it was, and the rest of the stylesheet with it.
    assert css =~ ~s|url("/fonts/other.woff2")|
    assert css =~ ".frame { position: fixed; }"

    assert File.read!(Path.join(out, "index.html")) =~ ~s|<script src="forge-page.js"></script>|
    assert File.read!(Path.join(out, "sim.js")) =~ "srcdoc"
  end

  test "index.html, which holds the options, is never overwritten; the rest is" do
    static = static!(ForgeTest.Case.tmp_dir())
    out = Path.join(ForgeTest.Case.tmp_dir(), "page")
    File.mkdir_p!(out)
    File.write!(Path.join(out, "index.html"), "my options")
    File.write!(Path.join(out, "sim.js"), "stale")

    assert Sim.write!(out, static) == ~w(forge.css sim.js sim.css)
    assert File.read!(Path.join(out, "index.html")) == "my options"
    refute File.read!(Path.join(out, "sim.js")) == "stale"
  end
end
