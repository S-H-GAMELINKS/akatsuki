# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

# Tools (tools/) called by the build rules (runtime.mk). Run them as separate processes and check input/output
class ToolsTest < Minitest::Test
  include AkatsukiTest

  TOOLS = File.expand_path("../../tools", __dir__)

  def tool(name, *args, env: {})
    Open3.capture3(env, RbConfig.ruby, File.join(TOOLS, name), *args)
  end

  # Decide the VM memory from the system description (regions with fixed physical addresses are not counted), the boot
  # image and .bss
  def test_vm_memory_from_the_build
    with_files("akatsuki.system" => <<~XML, "loader.img" => "x" * (64 * 1024 * 1024)) do |dir|
      <system>
        <memory_region name="heap" size="0x20000000" />
        <memory_region name="jit" size="0x3000000" />
        <memory_region name="dma" size="0x1000000" phys_addr="0x2f000000" />
      </system>
    XML
      out, err, st = tool("vm_memory.rb", File.join(dir, "akatsuki.system"), File.join(dir, "loader.img"), dir, "--explain")
      assert st.success?, err
      # regions 512 + 48, boot image 64, kernel 16, margin 64 → 704, but at least 800
      assert_equal "800\n", out
      assert_match(/regions 560\.0 MiB \+ boot image 64\.0 MiB \+ \.bss 0\.0 MiB \+ kernel 16 MiB = 640\.0 MiB/, err)
    end
  end

  def test_vm_memory_rounds_up_to_16_mib
    with_files("akatsuki.system" => %(<memory_region name="heap" size="0x30000000" />\n), "loader.img" => "x") do |dir|
      out, = tool("vm_memory.rb", File.join(dir, "akatsuki.system"), File.join(dir, "loader.img"), dir)
      # 768 + 16 + 64 + boot image (1 byte) → 848.0..., rounded up to a 16MiB multiple: 864
      assert_equal "864\n", out
    end
  end

  def test_vm_memory_before_the_build_estimates_from_heap_and_tmpfs
    out, = tool("vm_memory.rb", "/nonexistent/akatsuki.system", "/nonexistent/loader.img", "/nonexistent",
                env: { "HEAP_MIB" => "1024", "TMPFS_MIB" => "32" })
    assert_equal "1824\n", out
  end

  def test_libvirt_xml
    out, err, st = tool("libvirt_xml.rb", "--name", "akatsuki-<blog>", "--memory", "912", "--boot", "/x/boot.img",
                        "--disk", "/x/data.img", "--kvm", "0")
    assert st.success?, err
    assert_includes out, "<domain type='qemu'>"
    assert_includes out, "<name>akatsuki-&lt;blog&gt;</name>" # the name is escaped for XML
    assert_includes out, "<memory unit='MiB'>912</memory>"
    assert_includes out, "<model fallback='forbid'>qemu64</model>"
    _, err, st = tool("libvirt_xml.rb", "--name", "x")
    refute st.success?
    assert_match(/missing --memory, --boot, --disk/, err)
  end
end
