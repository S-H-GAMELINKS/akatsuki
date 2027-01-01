# frozen_string_literal: true
#
# For measurement: at exit, print the memory breakdown as seen from Ruby to stderr as one line of JSON (MEMSTAT {...}) (2026-12-25).
# Loaded into Puma with RUBYOPT=-r on both Akatsuki and Docker ("Memory breakdown" in the README).
#   - GC heap (number and size of pages, live objects), ObjectSpace.memsize_of_all (including what objects hold via
#     malloc)
#   - amount of YJIT machine code (code_region_size) and YJIT's own malloc (yjit_alloc_size)
#   - number of threads
#   - total size of files in locations that correspond to tmpfs (/tmp, the app's tmp and log)
#   - on Linux, VmRSS and VmHWM (peak RSS) from /proc/self/status, and /proc/self/smaps_rollup
begin
  require "objspace" # not included in Akatsuki (memsize_of_all is skipped if missing)
rescue LoadError
end

at_exit do
  begin
    require "json" # after Bundler setup (json is a gem)
    out = {}
    g = GC.stat
    page_size = GC::INTERNAL_CONSTANTS[:HEAP_PAGE_SIZE] || 65_536
    out[:gc] = {
      heap_allocated_pages: g[:heap_allocated_pages], heap_page_size: page_size,
      heap_bytes: g[:heap_allocated_pages].to_i * page_size,
      heap_live_slots: g[:heap_live_slots], heap_free_slots: g[:heap_free_slots],
      total_allocated_pages: g[:total_allocated_pages], total_freed_pages: g[:total_freed_pages],
      count: g[:count], malloc_increase_bytes: g[:malloc_increase_bytes]
    }
    out[:objspace_memsize_of_all] = ObjectSpace.memsize_of_all if ObjectSpace.respond_to?(:memsize_of_all)
    # Breakdown by type (2026-12-27): object counts (everywhere), sizes (if objspace is available; including slots),
    # and page counts per GC heap slot size
    out[:count_objects] = ObjectSpace.count_objects.reject { |k, v| v.zero? || k == :TOTAL || k == :FREE }
    if ObjectSpace.respond_to?(:count_objects_size)
      out[:count_objects_size] = ObjectSpace.count_objects_size.reject { |_, v| v.zero? }
      out[:count_imemo_types] = ObjectSpace.count_imemo_objects.reject { |_, v| v.zero? } rescue nil
      # Sizes per kind of T_DATA and T_IMEMO content (top 15; type names for T_DATA, iseq, ment etc. for T_IMEMO)
      big = Hash.new(0)
      ObjectSpace.each_object(Object) { |o| big[o.class.name.to_s] += ObjectSpace.memsize_of(o) rescue nil }
      out[:memsize_by_class] = big.sort_by { -_2 }.first(25).to_h
      # Distribution of string sizes (sum of memsize_of), plus the first few and count of large ones (64KiB or more)
      hist = Hash.new { |h, k| h[k] = [0, 0] }
      bigs = Hash.new { |h, k| h[k] = [0, 0] }
      ObjectSpace.each_object(String) do |s|
        m = ObjectSpace.memsize_of(s)
        b = m < 1024 ? "<1K" : m < 16_384 ? "1K-16K" : m < 65_536 ? "16K-64K" : m < 1_048_576 ? "64K-1M" : ">=1M"
        hist[b][0] += 1; hist[b][1] += m
        next if m < 65_536

        key = "#{s.encoding}#{s.frozen? ? ' frozen' : ''}: #{s.byteslice(0, 60).inspect}"
        bigs[key][0] += 1; bigs[key][1] += m
      rescue StandardError
        nil
      end
      out[:string_hist] = hist
      out[:big_strings] = bigs.sort_by { -_2[1] }.first(20).to_h
      out[:tdata_counts] = (ObjectSpace.count_tdata_objects.sort_by { -_2 }.first(15).to_h { |k, v| [k.to_s, v] } rescue nil)
    end
    # After a full GC (2026-12-27): the amounts above include things no longer used but not yet collected by GC. Print
    # malloc growth before GC (malloc_increase_bytes, oldmalloc_increase_bytes) and the amounts after a full GC to compare
    out[:gc_before_full] = g.slice(:minor_gc_count, :major_gc_count, :malloc_increase_bytes, :malloc_increase_bytes_limit,
                                   :oldmalloc_increase_bytes, :oldmalloc_increase_bytes_limit, :old_objects, :old_objects_limit)
    GC.start(full_mark: true, immediate_sweep: true)
    g2 = GC.stat
    out[:after_full_gc] = { heap_live_slots: g2[:heap_live_slots], heap_allocated_pages: g2[:heap_allocated_pages] }
    out[:after_full_gc][:memsize_of_all] = ObjectSpace.memsize_of_all if ObjectSpace.respond_to?(:memsize_of_all)
    out[:after_full_gc][:count_objects_size] = ObjectSpace.count_objects_size.reject { |_, v| v.zero? } if ObjectSpace.respond_to?(:count_objects_size)
    out[:gc_heaps] = (GC.stat_heap.to_h { |i, h| [i, h.slice(:slot_size, :heap_eden_pages, :heap_allocatable_slots, :total_allocated_objects)] } rescue nil)
    out[:malloc_conf] = ENV["MALLOC_CONF"]
    if defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?
      y = RubyVM::YJIT.runtime_stats
      out[:yjit] = y.slice(:code_region_size, :inline_code_size, :outlined_code_size, :yjit_alloc_size,
                           :freed_code_size, :code_gc_count)
    end
    out[:threads] = Thread.list.size
    # Number of shapes (IDs are used in order from the start; CRuby's shape table holds 2^19) and number of live Fibers
    out[:shapes] = RubyVM.stat(:next_shape_id) rescue nil
    out[:fibers] = ObjectSpace.each_object(Fiber).count rescue nil
    tmp = {}
    ["/tmp", File.join(Dir.pwd, "tmp"), File.join(Dir.pwd, "log")].each do |dir|
      next unless Dir.exist?(dir)
      files = Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).map { File.join(dir, _1) }.select { File.file?(_1) }
      tmp[dir] = { files: files.size, bytes: files.sum { File.size(_1) rescue 0 } }
      # Breakdown by location (up to 3 levels under dir; top 5)
      by = Hash.new(0)
      files.each { |f| by[f.delete_prefix("#{dir}/").split("/")[0, 3].join("/")] += (File.size(f) rescue 0) }
      tmp["#{dir} (by place)"] = by.sort_by { -_2 }.first(5).to_h
    end
    out[:tmpfs] = tmp
    if File.exist?("/proc/self/status")
      st = File.read("/proc/self/status")
      out[:proc] = st.scan(/^(VmRSS|VmHWM|VmData|VmStk|RssAnon|RssFile):\s+(\d+) kB/).to_h { |k, v| [k, v.to_i] }
      if File.exist?("/proc/self/smaps_rollup")
        out[:smaps_rollup_kb] = File.read("/proc/self/smaps_rollup").scan(/^(\w+):\s+(\d+) kB/).to_h { |k, v| [k, v.to_i] }
      end
    end
    $stderr.puts "MEMSTAT #{JSON.generate(out)}"
  rescue Exception => e # rubocop:disable Lint/RescueException
    $stderr.puts "MEMSTAT error #{e.class}: #{e.message}"
  end
end
