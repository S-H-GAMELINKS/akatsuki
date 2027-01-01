# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "rubygems/package"
require_relative "bundle"
require_relative "recipes"

module Akatsuki
  # Build gems' C extensions at the versions in Gemfile.lock into a form that can be statically linked into the Ruby PD
  # (docs/spec.md Q-12, §10.6)
  #
  # In a Docker image, `bundle install` runs each gem's extconf.rb to build a .so. seL4 PDs have no dynamic loading,
  # so run the same extconf.rb with the target CRuby's (musl x86_64) configuration, compile only the objects with the
  # resulting Makefile, and link them statically:
  #
  #   1. Run extconf.rb with the host Ruby, loading CRuby's cross-build configuration
  #      (<CRuby build>/x86_64-linux-musl-fake.rb).
  #      This is the same mechanism CRuby uses to cross-compile its own extensions: mkmf points the header location at
  #      the CRuby build tree and uses musl-gcc as the compiler. Checks such as have_func also link against the
  #      target musl
  #   2. With the resulting Makefile, build only the objects ($(OBJS)) (no .so)
  #   3. Combine the objects into one with ld -r, rename the init function (Init_<name>) to Init_akatsuki_<id>, and make
  #      all other symbols local. This avoids symbol clashes with other versions of the same extension built into CRuby
  #      and with other gems
  #   4. Generate the registration function (gemext_init.c). Names are those the gem's Ruby code requires
  #      (json/ext/parser.so, etc.)
  #
  # Gems that the generic procedure cannot handle get settings in recipes.rb.
  #
  # Output (under out):
  #   libgemext.a      All extensions (<id>.o)
  #   gemext_init.c    akatsuki_init_gem_exts(), akatsuki_gem_has_ext(), akatsuki_gem_prism_init
  #   src/, build/     Unpacked gems and the extconf.rb work directories (logs in build/<gem>/<extension>/akatsuki.log)
  class GemExt
    class Error < StandardError; end

    ARCH = "x86_64-linux-musl"
    # Bump when the output changes (used to decide whether to rebuild)
    VERSION = 8 # 6: C++ extensions (CXX, keep weak symbols), 7: akatsuki-cc, extensions without an init function as ffi libraries,
                # 8: external libraries as ffi libraries (ffi_libs; 2026-12-28)
    # Compile flags for manual in recipes.rb (same as CRuby; no debug info, since acacia reads the Ruby PD's ELF)
    MANUAL_CFLAGS = %w[-march=x86-64 -mtune=generic -O2 -fno-strict-aliasing -fno-omit-frame-pointer -g0].freeze

    # A Ruby C extension (feature, init) or a library for ffi (ffi_lib, symbols; ffi-compiler's Rakefile)
    Ext = Struct.new(:id, :gem, :feature, :init, :object, :ffi_lib, :symbols, keyword_init: true)

    def initialize(gemfile:, gems:, cruby_out:, out:, without: [], ld: "ld", objcopy: "objcopy", ar: "ar", log: $stdout)
      @gemfile = File.expand_path(gemfile)
      @gems = File.expand_path(gems)
      @cruby_out = File.expand_path(cruby_out)
      @out = File.expand_path(out)
      @without = without
      @ld = ld
      @objcopy = objcopy
      @ar = ar
      @log = log
      @builddir = File.join(@cruby_out, "ruby")
      @srcdir = File.join(@cruby_out, "ruby-src")
      @native = File.join(@cruby_out, "native", "stage")
      @host_ruby = File.join(@cruby_out, "host-ruby", "bin", "ruby")
      # Compiler for C sources. akatsuki-cc (cruby/native.mk) is a musl-gcc wrapper that hands off to akatsuki-c++ for
      # -x c++
      musl_gcc = File.join(@cruby_out, "musl", "stage", "bin", "musl-gcc")
      akatsuki_cc = File.join(@cruby_out, "native", "stage", "bin", "akatsuki-cc")
      @cc = File.executable?(akatsuki_cc) ? akatsuki_cc : musl_gcc
      # Compiler for C++ sources (clang++ and libc++; cruby/native.mk). Gem C++ extensions use libc++, and
      # libc++.a and libc++abi.a are added when linking the ruby PD (runtime.mk)
      @cxx = File.join(@native, "bin", "akatsuki-c++")
    end

    def run
      check_tools
      exts = []
      @skipped = []
      git = Bundle.lock_git_sources(File.join(File.dirname(@gemfile), "Gemfile.lock"))
      Bundle.wanted_gems(gemfile: @gemfile, without: @without).each do |name, version|
        path = File.join(@gems, Bundle.gem_file(name, version, git))
        raise Error, "#{path} not found" unless File.exist?(path)

        spec = Gem::Package.new(path).spec
        # Even gems without a C extension that open an external library built by Akatsuki through ffi (ffi_libs in
        # recipes.rb; libvips for ruby-vips) get that library linked statically and added to the symbol table
        if (ffi_libs = Recipes.for(name)[:ffi_libs])
          ffi_libs.each { |lib, l| exts << build_external_ffi(spec, lib, l) }
        end
        next if spec.extensions.empty?

        exts.concat(build_gem(name, path, spec))
      end
      check_unique(exts)
      ffi = exts.select(&:ffi_lib)
      write_init(exts - ffi, ffi)
      archive(exts)
      @log.puts "gemext: #{(exts - ffi).size} extensions#{", #{ffi.size} ffi libraries" unless ffi.empty?} -> " \
                "#{File.join(@out, 'libgemext.a')}"
      (exts - ffi).each { |e| @log.puts "  #{e.feature} (#{e.gem}, #{e.init} -> Init_akatsuki_#{e.id})" }
      ffi.each { |e| @log.puts "  ffi library #{e.ffi_lib} (#{e.gem}, #{e.symbols.size} functions and variables)" }
      @log.puts "  not built (recipes.rb skip): #{@skipped.join(', ')}" unless @skipped.empty?
      exts
    rescue Bundle::Error => e
      raise Error, e.message
    end

    private

    def check_tools
      [@host_ruby, @cc, File.join(@builddir, "#{ARCH}-fake.rb"), File.join(@srcdir, "lib", "mkmf.rb")].each do |f|
        raise Error, "#{f} not found (build ../cruby first)" unless File.exist?(f)
      end
    end

    # ---- One gem ----

    def build_gem(name, path, spec)
      recipe = Recipes.for(name)
      if recipe[:skip]
        @log.puts "gemext: #{spec.full_name}: warning: C extension not built (recipes.rb): #{recipe[:skip]}"
        @skipped << spec.full_name
        return []
      end
      key = Digest::SHA256.hexdigest([VERSION, Digest::SHA256.file(path).hexdigest, recipe.inspect].join("\0"))
      stamp = File.join(@out, "stamps", "#{spec.full_name}.json")
      if File.exist?(stamp)
        saved = JSON.parse(File.read(stamp))
        if saved["key"] == key
          exts = saved["exts"].map { |h| Ext.new(**h.transform_keys(&:to_sym)) }
          return exts if exts.all? { |e| File.exist?(e.object) }
        end
      end

      src = File.join(@out, "src", spec.full_name)
      FileUtils.rm_rf(src)
      Gem::Package.new(path).extract_files(src)
      exts = if recipe[:manual]
               [build_manual(name, spec, src, recipe[:manual])]
             else
               list = spec.extensions
               # For gems that list a Rakefile besides extconf.rb (google-protobuf; the Rakefile builds an optional ffi
               # extension), build only the extconf.rb extension (which is used by default)
               if list.any? { |e| File.basename(e) == "extconf.rb" }
                 extra = list.select { |e| File.basename(e) == "Rakefile" }
                 extra.each { |e| @log.puts "gemext: #{spec.full_name}: #{e} skipped (the extconf.rb extension is used)" }
                 list -= extra
               end
               list.filter_map do |ext|
                 rakefile = File.join(src, ext)
                 lib = File.basename(ext) == "Rakefile" && File.exist?(rakefile) &&
                       Bundle.ffi_compiler_library(File.read(rakefile))
                 lib ? build_ffi_library(spec, src, ext, lib) : build_extconf(name, spec, src, ext, recipe)
               end
             end
      FileUtils.mkdir_p(File.dirname(stamp))
      File.write(stamp, JSON.pretty_generate({ "key" => key, "exts" => exts.map(&:to_h) }))
      exts
    end

    # Generic procedure: run extconf.rb with the target configuration and build the objects with the Makefile
    def build_extconf(name, spec, src, ext, recipe)
      unless File.basename(ext) == "extconf.rb"
        raise Error, "#{spec.full_name}: #{ext} is not an extconf.rb (Rakefile and Cargo.toml extensions are not supported)"
      end

      extconf = File.join(src, ext)
      bdir = File.join(@out, "build", spec.full_name, File.dirname(ext))
      FileUtils.rm_rf(bdir)
      FileUtils.mkdir_p(bdir)
      logfile = File.join(bdir, "akatsuki.log")
      @log.puts "gemext: #{spec.full_name}: #{ext}"

      env = clean_env.merge((recipe[:env] || {}).transform_values { |v| native(v) })
      env["AKATSUKI_MKMF_LIBS"] = native(recipe[:mkmf_libs]) if recipe[:mkmf_libs]
      args = (recipe[:args] || []).map { |a| native(a) }
      # Load RubyGems after reading the target configuration (fake.rb's RbConfig). gem install runs extconf.rb with
      # RubyGems loaded, so some gems use Gem.win_platform? etc. (hiredis-client's extconf.rb)
      cmd = [@host_ruby, "--disable-gems", "-I", @builddir, "-I", File.join(@srcdir, "lib"), "-r", "#{ARCH}-fake",
             "-r", File.join(__dir__, "mkmf_target.rb"), "-r", "rubygems", extconf, *args]
      run!(env, cmd, bdir, logfile, "#{spec.full_name}: extconf.rb failed")

      # Add to the Makefile a target that builds only the objects and a target that prints information
      File.open(File.join(bdir, "Makefile"), "a") do |f|
        f.puts
        # LOCAL_LIBS: static libraries the gem bundles and builds (libffi in ffi, etc.). Combined together with the
        # objects
        f.puts "akatsuki-objs: $(OBJS) $(filter %.a,$(subst \",,$(LOCAL_LIBS)))"
        f.puts "akatsuki-info:"
        f.puts "\t@echo 'TARGET=$(TARGET)'; echo 'PREFIX=$(target_prefix)'; echo 'OBJS=$(OBJS)'; " \
               "echo 'LOCALLIBS=$(filter %.a,$(subst \",,$(LOCAL_LIBS)))'; " \
               "echo 'LIBSA=$(filter %.a,$(subst \",,$(LIBS)))'"
      end
      info = capture!(clean_env, %w[make -s akatsuki-info], bdir, "#{spec.full_name}: cannot read the Makefile")
      target = info[/^TARGET=(.*)$/, 1].to_s.strip
      prefix = info[/^PREFIX=(.*)$/, 1].to_s.strip.delete_prefix("/")
      objs = info[/^OBJS=(.*)$/, 1].to_s.split
      local_libs = info[/^LOCALLIBS=(.*)$/, 1].to_s.split
      # Static libraries the gem built itself that extconf.rb added to $libs (libhiredis.a in hiredis-client, etc.).
      # Only those inside the gem's unpack directory (under @out). Others (external libraries) are specified with libs
      # in recipes.rb
      own = info[/^LIBSA=(.*)$/, 1].to_s.split.map { |l| File.expand_path(l, bdir) }
                                     .select { |l| l.start_with?("#{File.expand_path(@out)}/") }
      if target.empty? || objs.empty?
        # extconf.rb decided not to build in this environment (wrote an empty Makefile)
        @log.puts "gemext: #{spec.full_name}: #{ext} builds nothing here; skipped"
        return nil
      end

      run!(clean_env, %w[make akatsuki-objs V=1 debugflags=], bdir, logfile, "#{spec.full_name}: compile failed")
      feature = prefix.empty? ? target : "#{prefix}/#{target}"
      full_objs = objs.map { |o| File.expand_path(o, bdir) }
      # An "extension" without an init function (Init_<target>) is a library opened through ffi (libsass in sassc, built
      # with mkmf and opened with ffi_lib "…/libsass.so"). It is not registered as a Ruby extension but added to the ffi
      # symbol table (dlopen in dl.c looks it up by the last path component with lib and .so removed)
      unless defines?(full_objs, "Init_#{target}", spec, bdir)
        lib = target.delete_prefix("lib")
        @log.puts "gemext: #{spec.full_name}: #{ext} has no Init_#{target}; linked as the ffi library #{lib}"
        return ffi_object(spec, "ffi_#{lib.gsub(/[^A-Za-z0-9]/, '_')}", lib, full_objs, logfile)
      end
      # libs in recipes.rb: put external C libraries (libpq, etc.) wholesale into the C extension's object
      external = (recipe[:libs] || []).map { |l| native(l) }
      external.each { |l| raise Error, "#{spec.full_name}: #{l} not found (../cruby/native.mk)" unless File.exist?(l) }
      own.each { |l| raise Error, "#{spec.full_name}: #{l} was not built" unless File.exist?(l) }
      link(spec, feature, "Init_#{target}", full_objs, local_libs.map { |l| File.expand_path(l, bdir) } + own, external)
    end

    # ffi_libs in recipes.rb: combine external libraries built by Akatsuki (native.mk in ../cruby) into one object as
    # the ffi library lib. The C names defined by the export static libraries go into the symbol table (not renamed,
    # since there is only one copy of each external library in the ruby PD), and starting from those names only the
    # needed members of libs are pulled in (ld -r and EXTERN).
    # What is not in libs (libc, zlib, etc., also used by CRuby) is resolved in the final link of the ruby PD
    def build_external_ffi(spec, lib, l)
      export = l.fetch(:export).map { |a| native(a) }
      libs = l.fetch(:libs).map { |a| native(a) }
      (export | libs).each { |a| raise Error, "#{spec.full_name}: #{a} not found (../cruby/native.mk)" unless File.exist?(a) }
      id = "ffi_#{lib.gsub(/[^A-Za-z0-9]/, '_')}"
      odir = File.join(@out, "obj")
      FileUtils.mkdir_p(odir)
      logfile = File.join(odir, "#{id}.log")
      names = export.flat_map do |a|
        capture!(clean_env, ["nm", "-g", "--defined-only", a], odir, "#{spec.full_name}: nm failed")
          .lines.filter_map { |x| (f = x.split).size == 3 && f[1].match?(/\A[TDBR]\z/) && !f[2].start_with?("_Z") ? f[2] : nil }
      end.uniq.sort
      raise Error, "#{spec.full_name}: #{lib}: no functions in #{export.join(', ')}" if names.empty?

      script = File.join(odir, "#{id}.ld")
      File.write(script, names.each_slice(50).map { |s| "EXTERN(#{s.join(' ')})\n" }.join)
      object = File.join(odir, "#{id}.o")
      run!(clean_env, [@ld, "-r", "-o", object, script, "--start-group", *libs, "--end-group"], odir, logfile,
           "#{spec.full_name}: ld -r failed (#{lib})")
      @log.puts "gemext: #{spec.full_name}: ffi library #{lib} from #{export.map { File.basename(_1) }.join(', ')} " \
                "(#{names.size} functions and variables)"
      Ext.new(id: id, gem: spec.full_name, object: object, ffi_lib: lib, symbols: names.map { |n| [n, n] })
    end

    # Whether any of the objects defines name
    def defines?(objs, name, spec, dir)
      objs.any? do |o|
        capture!(clean_env, ["nm", "-g", "--defined-only", o], dir, "#{spec.full_name}: nm failed")
          .lines.any? { |l| l.split[2] == name }
      end
    end

    # ffi-compiler's Rakefile (FFI::Compiler::CompileTask.new(NAME)): a library the gem builds itself to open through
    # ffi (llhttp-ext in llhttp-ffi). Like ffi-compiler, compile all C sources under the Rakefile's directory and
    # combine them into one object. Externally visible names are renamed to akffi_<id>__<name> so they do not clash with
    # other libraries, and a table of the original names and addresses is written to gemext_init.c (looked up by dlopen
    # and dlsym in runtime/ruby/dl.c)
    def build_ffi_library(spec, src, ext, lib)
      dir = File.join(src, File.dirname(ext))
      srcs = Dir.glob("**/*.{c,cpp,cc}", base: dir).sort
      raise Error, "#{spec.full_name}: #{ext}: no C or C++ sources" if srcs.empty?

      @log.puts "gemext: #{spec.full_name}: #{ext} (ffi-compiler library #{lib})"
      id = "ffi_#{lib.gsub(/[^A-Za-z0-9]/, '_')}"
      bdir = File.join(@out, "build", spec.full_name, File.dirname(ext))
      FileUtils.rm_rf(bdir)
      FileUtils.mkdir_p(bdir)
      logfile = File.join(bdir, "akatsuki.log")
      includes = srcs.map { |s| "-I#{File.join(dir, File.dirname(s))}" }.uniq
      objs = srcs.map do |s|
        obj = File.join(bdir, s.tr("/", "_").sub(/\.(c|cpp|cc)\z/, ".o"))
        compiler = s.end_with?(".c") ? @cc : @cxx
        run!(clean_env, [compiler, "-c", *MANUAL_CFLAGS, *includes, File.join(dir, s), "-o", obj], dir, logfile,
             "#{spec.full_name}: compile failed (#{s})")
        obj
      end
      ffi_object(spec, id, lib, objs, logfile)
    end

    # Combine the objects of an ffi library into one and rename the externally visible names (so they do not clash with
    # other gems).
    # Pairs of original and renamed names become the table dlsym in dl.c looks up (write_init). Weak symbols (C++
    # COMDAT) are not renamed
    def ffi_object(spec, id, lib, objs, logfile)
      odir = File.join(@out, "obj")
      FileUtils.mkdir_p(odir)
      all = File.join(odir, "#{id}.all.o")
      object = File.join(odir, "#{id}.o")
      run!(clean_env, [@ld, "-r", "-o", all, *objs], odir, logfile, "#{spec.full_name}: ld -r failed")
      out = capture!(clean_env, ["nm", "-g", "--defined-only", all], odir, "#{spec.full_name}: nm failed")
      names = out.lines.filter_map { |l| l.split[2] if l.split.size == 3 && l.split[1].match?(/\A[TDBR]\z/) }.uniq.sort
      raise Error, "#{spec.full_name}: #{lib} defines no functions" if names.empty?

      renames = names.map { |n| [n, "akffi_#{id}__#{n}"] }
      # ffi looks up only C names. C++ names (_Z…) are renamed but not listed in the table
      symbols = renames.reject { |n, _| n.start_with?("_Z") }
      map = File.join(odir, "#{id}.syms")
      File.write(map, renames.map { |a, b| "#{a} #{b}\n" }.join)
      run!(clean_env, [@objcopy, "--redefine-syms=#{map}", all, object], odir, logfile, "#{spec.full_name}: objcopy failed")
      FileUtils.rm_f(all)
      Ext.new(id: id, gem: spec.full_name, object: object, ffi_lib: lib, symbols: symbols)
    end

    # Replace {native} in recipes.rb (location of external C libraries built by native.mk in ../cruby)
    def native(text) = text.gsub("{native}", @native)

    # manual in recipes.rb: build with the sources and macros specified directly
    def build_manual(name, spec, src, m)
      @log.puts "gemext: #{spec.full_name}: manual recipe (recipes.rb)"
      m[:prep]&.call(src)
      bdir = File.join(@out, "build", spec.full_name, "manual")
      FileUtils.rm_rf(bdir)
      FileUtils.mkdir_p(bdir)
      logfile = File.join(bdir, "akatsuki.log")
      srcs = m[:srcs].flat_map { |g| Dir.glob(g, base: src).sort }
      raise Error, "#{spec.full_name}: no sources match #{m[:srcs].inspect}" if srcs.empty?

      includes = ["-I#{@builddir}/.ext/include/#{ARCH}", "-I#{@srcdir}/include", "-I#{@srcdir}/include/ruby/backward"]
      cflags = m[:cflags].map { |f| f.gsub("{native}", @native) }
      objs = srcs.map do |s|
        obj = File.join(bdir, s.tr("/", "_").sub(/\.c\z/, ".o"))
        run!(clean_env, [@cc, "-c", *MANUAL_CFLAGS, *includes, *cflags, s, "-o", obj], src, logfile,
             "#{spec.full_name}: compile failed (#{s})")
        obj
      end
      link(spec, m[:feature], m[:init], objs)
    end

    # Combine the objects (and the static libraries the gem bundles) into one, making only the init function externally
    # visible. libs (bundled with the gem) are included wholesale. external (libs in recipes.rb; libpq, etc.)
    # contributes only the members used (because PostgreSQL's libpgcommon etc. have members that depend on server-side
    # functions libpq does not use)
    def link(spec, feature, init, objs, libs = [], external = [])
      id = feature.gsub(/[^A-Za-z0-9]/, "_")
      dir = File.join(@out, "obj")
      FileUtils.mkdir_p(dir)
      all = File.join(dir, "#{id}.all.o")
      renamed = File.join(dir, "#{id}.renamed.o")
      object = File.join(dir, "#{id}.o")
      logfile = File.join(dir, "#{id}.log")
      archives = libs.empty? ? [] : ["--whole-archive", *libs, "--no-whole-archive"]
      archives += ["--start-group", *external, "--end-group"] unless external.empty?
      run!(clean_env, [@ld, "-r", "-o", all, *objs, *archives], dir, logfile, "#{spec.full_name}: ld -r failed")
      run!(clean_env, [@objcopy, "--redefine-sym", "#{init}=Init_akatsuki_#{id}", all, renamed], dir, logfile,
           "#{spec.full_name}: objcopy failed")
      # Externally visible names are limited to the extension's init function and weak symbols (so names do not clash
      # between gems). Weak symbols (C++ templates and inline functions, DW.ref.__gxx_personality_v0, etc.; COMDAT
      # groups) exist in several objects (other gems, libc++), and the linker merges them into one. Making them local
      # would leave references to discarded copies and break exception unwinding (2026-12-28; C++ extensions)
      keep = File.join(dir, "#{id}.keep")
      weak = capture!(clean_env, ["nm", "-g", "--defined-only", renamed], dir, "#{spec.full_name}: nm failed")
             .lines.filter_map { |l| (f = l.split).size == 3 && %w[W V u].include?(f[1]) ? f[2] : nil }
      File.write(keep, (["Init_akatsuki_#{id}"] + weak).map { "#{_1}\n" }.join)
      run!(clean_env, [@objcopy, "--keep-global-symbols=#{keep}", renamed, object], dir, logfile,
           "#{spec.full_name}: objcopy failed")
      FileUtils.rm_f([all, renamed, keep])
      symbols = capture!(clean_env, ["nm", "-g", "--defined-only", object], dir, "#{spec.full_name}: nm failed")
      unless symbols.include?("Init_akatsuki_#{id}")
        raise Error, "#{spec.full_name}: #{init} is not defined in #{feature} (check the extension's Init function)"
      end

      Ext.new(id: id, gem: spec.full_name, feature: "#{feature}.so", init: init, object: object)
    end

    # ---- Summary ----

    def check_unique(exts)
      exts.group_by(&:id).each do |id, list|
        raise Error, "two extensions map to the same id #{id}: #{list.map(&:gem).join(', ')}" if list.size > 1
      end
    end

    # Registration function. Only prism is registered by CRuby itself during initialization (__wrap_Init_Prism in exts.c
    # replaces it)
    def write_init(exts, ffi = [])
      prism = exts.find { |e| e.feature == "prism/prism.so" }
      lines = []
      lines << "/* Generated by akatsuki gemext (lib/akatsuki/gemext.rb). Registers gems' C extensions under the names the gems'"
      lines << " * Ruby code requires */"
      lines << "void ruby_init_ext(const char *name, void (*init)(void));"
      exts.each { |e| lines << "void Init_akatsuki_#{e.id}(void); /* #{e.gem} */" }
      lines << ""
      lines << "void akatsuki_init_gem_exts(void)"
      lines << "{"
      (exts - [prism]).each { |e| lines << "    ruby_init_ext(#{e.feature.dump}, Init_akatsuki_#{e.id});" }
      lines << "}"
      lines << ""
      lines << "static const char *const features[] = {"
      exts.each { |e| lines << "    #{e.feature.dump}," }
      lines << "    0,"
      lines << "};"
      lines << ""
      lines << "/* Whether a gem has an extension of the same name (used by exts.c to skip registering the same-named extension built into CRuby) */"
      lines << "int akatsuki_gem_has_ext(const char *name)"
      lines << "{"
      lines << "    for (int i = 0; features[i]; i++) {"
      lines << "        const char *a = features[i], *b = name;"
      lines << "        while (*a && *a == *b) {"
      lines << "            a++;"
      lines << "            b++;"
      lines << "        }"
      lines << "        if (*a == *b) {"
      lines << "            return 1;"
      lines << "        }"
      lines << "    }"
      lines << "    return 0;"
      lines << "}"
      lines << ""
      lines << "/* The gem's version of prism (0 if none; __wrap_Init_Prism in exts.c) */"
      lines << "void (*const akatsuki_gem_prism_init)(void) = #{prism ? "Init_akatsuki_#{prism.id}" : '0'};"
      lines << ""
      lines << "/* Names and addresses of libraries for ffi (ffi-compiler's Rakefile). Looked up by dlopen and dlsym in runtime/ruby/dl.c */"
      lines << "struct akatsuki_ffi_symbol { const char *name; void *address; };"
      lines << "struct akatsuki_ffi_library { const char *name; const struct akatsuki_ffi_symbol *symbols; unsigned long count; };"
      ffi.each do |e|
        # Both functions and variables use only their address (type does not matter)
        e.symbols.each { |_, renamed| lines << "extern char #{renamed}[];" }
        lines << "static const struct akatsuki_ffi_symbol #{e.id}_symbols[] = { /* #{e.gem} */"
        e.symbols.each { |orig, renamed| lines << "    { #{orig.dump}, #{renamed} }," }
        lines << "};"
      end
      lines << "const struct akatsuki_ffi_library akatsuki_ffi_libraries[] = {"
      ffi.each { |e| lines << "    { #{e.ffi_lib.dump}, #{e.id}_symbols, #{e.symbols.size} }," }
      lines << "    { 0, 0, 0 },"
      lines << "};"
      FileUtils.mkdir_p(@out)
      path = File.join(@out, "gemext_init.c")
      text = "#{lines.join("\n")}\n"
      File.write(path, text) unless File.exist?(path) && File.read(path) == text
    end

    def archive(exts)
      lib = File.join(@out, "libgemext.a")
      FileUtils.rm_f(lib)
      run!(clean_env, [@ar, "crs", lib, *exts.map(&:object)], @out, File.join(@out, "ar.log"), "ar failed")
    end

    # ---- External commands ----

    # Do not carry over the caller's make or Ruby settings. CC is musl-gcc and CXX is akatsuki-c++ (when a gem builds a
    # bundled library with configure, mkmf's CC and CXX are not passed, so it would be built with the host gcc (for
    # glibc), e.g. libffi in ffi). mkmf's CXX is set by mkmf_target.rb from AKATSUKI_CXX
    def clean_env
      cxx = File.executable?(@cxx) ? @cxx : nil
      { "RUBYOPT" => nil, "RUBYLIB" => nil, "MAKEFLAGS" => nil, "MFLAGS" => nil, "MAKELEVEL" => nil,
        "GEM_HOME" => nil, "GEM_PATH" => nil, "BUNDLE_GEMFILE" => nil, "CC" => @cc, "CXX" => cxx,
        "AKATSUKI_CXX" => cxx, "AKATSUKI_CC" => @cc, "CONFIG_SITE" => config_site }
    end

    # Defaults when a gem builds a bundled library with autoconf's configure (CONFIG_SITE; configure reads this file
    # after parsing options, so enable_* set here is the same as passing --enable-* / --disable-*)
    CONFIG_SITE = <<~SH
      # Generated by akatsuki gemext (lib/akatsuki/gemext.rb). Defaults when configuring a gem's bundled library
      # Build only static libraries (linked statically into the Ruby PD)
      enable_shared=no
      enable_static=yes
      # libffi: static trampolines depend on /proc and kernel headers (linux/limits.h), so they are not used
      enable_exec_static_tramp=no
    SH

    def config_site
      path = File.join(@out, "config.site")
      unless File.exist?(path) && File.read(path) == CONFIG_SITE
        FileUtils.mkdir_p(@out)
        File.write(path, CONFIG_SITE)
      end
      path
    end

    def run!(env, cmd, dir, logfile, message)
      File.open(logfile, "a") do |f|
        f.puts "$ #{cmd.join(' ')}"
        f.flush
        ok = system(env, *cmd, chdir: dir, out: f, err: f)
        return if ok
      end
      tail = File.readlines(logfile).last(30).join
      mkmf = File.join(dir, "mkmf.log")
      tail += "\n--- mkmf.log (last lines)\n#{File.readlines(mkmf).last(20).join}" if File.exist?(mkmf)
      raise Error, "#{message}\n--- #{logfile} (last lines)\n#{tail}"
    end

    def capture!(env, cmd, dir, message)
      out = IO.popen(env, cmd, chdir: dir, err: %i[child out], &:read)
      raise Error, "#{message}\n#{out}" unless $?.success?

      out
    end
  end
end
