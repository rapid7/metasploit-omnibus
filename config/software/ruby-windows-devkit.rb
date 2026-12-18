#
# Copyright 2012-2014 Chef Software, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

name "ruby-windows-devkit"

license "BSD-3-Clause"
license_file "https://raw.githubusercontent.com/oneclick/rubyinstaller/master/LICENSE.txt"
skip_transitive_dependency_licensing true

dependency "ruby-windows-msys2"

build do
  env = with_standard_compiler_flags(with_embedded_path)

  embedded_dir = "#{install_dir}/embedded"

  # Force a full pacman database refresh (rather than the conditional refresh
  # ridk performs internally) to avoid resolving mingw-w64 toolchain packages
  # against a stale database that references files no longer on the mirrors.
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc 'pacman --noconfirm -Syyuu'", env: env

  # Ruby Installer for windows:
  # 1 - MSYS2 base installation
  # 2 - MSYS2 system update (optional)
  # 3 - MSYS2 and MINGW development toolchain
  command "#{embedded_dir}/bin/ridk.cmd install 2 3", env: env, cwd: embedded_dir

  # ridk.cmd above reported success without actually installing the
  # toolchain (gem native extension builds later failed with "The
  # compiler failed to generate an executable file"). Install the UCRT64
  # toolchain explicitly too, since this Ruby build is x64-mingw-ucrt and
  # that's a no-op (--needed) if ridk already did its job.
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc 'pacman --noconfirm -S --needed mingw-w64-ucrt-x86_64-toolchain'", env: env

  # Every theory tried for cc1.exe's STATUS_ENTRYPOINT_NOT_FOUND crash
  # from the MSYS2-provided toolchain was directly disproven with hard
  # evidence: no local file corruption (pacman -Qkk), every DLL it loads
  # resolves to a real file, a corrected symbol diff shows every import
  # it needs is actually exported where it looks (checked against
  # ucrtbase.dll/kernel32.dll/ws2_32.dll too, not just the mingw-side
  # DLLs), and disabling Windows Defender made no difference.
  #
  # Checked the actual Jenkins build history: the last known-good build
  # (#508, 2026-12-12) used mingw-w64-ucrt-x86_64-gcc 14.2.0. By the next
  # build that got past the (separately already-fixed) pacman mirror-
  # desync issue, MSYS2's live ucrt64 repo had moved to gcc 16.2.0 - a
  # two-major-version jump in the few days between. This also reproduces
  # on Jenkins' own Vagrant-based Windows VM, not just GitHub-hosted
  # runners, ruling out a GitHub runner-image change as the cause. Other
  # MSYS2 users have independently reported gcc 15.x/16.x crashing like
  # this on Windows (msys2/MINGW-packages#24355, #27465 - the latter
  # recommending a downgrade to 13.2.0), and confirmed directly here: a
  # self-contained GCC 13.2.0 UCRT build from WinLibs (a standalone,
  # non-MSYS2 mingw-w64 distribution with its own matched runtime -
  # https://winlibs.com) compiles a trivial program successfully on this
  # exact runner, where MSYS2's gcc 16.2.0 crashes every time.
  #
  # gcc's own MSYS2 package only retains its single latest build on the
  # live mirror (unlike crt/headers/winpthreads, which keep dozens of old
  # builds), so pinning an old MSYS2 gcc isn't viable - use WinLibs'
  # self-contained build as the actual compiler instead.
  block "Install WinLibs GCC 13.2.0 (replaces MSYS2's gcc for compiling)" do
    winlibs_dir = "#{embedded_dir}/winlibs-gcc"
    winlibs_zip = "#{install_dir}/winlibs-gcc.zip"
    winlibs_url = "https://github.com/brechtsanders/winlibs_mingw/releases/download/13.2.0posix-18.1.5-11.0.1-ucrt-r8/winlibs-x86_64-posix-seh-gcc-13.2.0-mingw-w64ucrt-11.0.1-r8.zip"
    winlibs_sha256 = "8332dbad378edc4b3defc46fca76087a980dec28010adeb39dd8f967c2e75dda"

    shellout!("curl -fsSL -o \"#{winlibs_zip}\" \"#{winlibs_url}\"")
    actual_sha256 = shellout("certutil -hashfile \"#{winlibs_zip}\" SHA256").stdout.lines[1]&.strip
    unless actual_sha256 == winlibs_sha256
      raise "winlibs zip sha256 mismatch: expected #{winlibs_sha256}, got #{actual_sha256.inspect}"
    end

    FileUtils.mkdir_p(winlibs_dir)
    shellout!("powershell -Command \"Expand-Archive -Path '#{winlibs_zip}' -DestinationPath '#{winlibs_dir}' -Force\"")
    File.delete(winlibs_zip)

    # Native extensions compiled with WinLibs' gcc need WinLibs' own
    # runtime DLLs (libwinpthread-1.dll, libgcc_s_seh-1.dll, etc) to
    # actually load afterwards, not just to link against - Ruby's own
    # DLL search (AddDllDirectory-based, registered by ruby_installer/
    # runtime for MSYS2's ucrt64/bin specifically) doesn't know about
    # winlibs_bin at all. embedded/bin is always on the search path for
    # anything this Ruby loads, so copy them there directly instead of
    # relying on PATH ordering surviving through every nested process.
    FileUtils.mkdir_p("#{embedded_dir}/bin")
    Dir.glob("#{winlibs_dir}/mingw64/bin/*.dll").each do |dll|
      FileUtils.cp(dll, "#{embedded_dir}/bin/#{File.basename(dll)}")
    end

    # WinLibs only ships plain tool names (gcc.exe, ar.exe, ...), not the
    # triple-prefixed aliases (x86_64-w64-mingw32-gcc.exe, ...) MSYS2's
    # ucrt64 toolchain also provides for cross-compilation convenience.
    # Gems with autotools-based vendored builds (e.g. nokogiri's bundled
    # zlib via mini_portile2) invoke the triple-prefixed name directly,
    # which only resolves in msys64/ucrt64/bin - silently falling back to
    # MSYS2's broken gcc for just that one build step. Add matching
    # aliases here so every tool name resolves to the same toolchain.
    winlibs_bin = "#{winlibs_dir}/mingw64/bin"
    %w[gcc g++ cc c++ ar as ld nm objcopy objdump ranlib strip windres dlltool size strings readelf gcov].each do |tool|
      plain = "#{winlibs_bin}/#{tool}.exe"
      prefixed = "#{winlibs_bin}/x86_64-w64-mingw32-#{tool}.exe"
      FileUtils.cp(plain, prefixed) if File.exist?(plain) && !File.exist?(prefixed)
    end
  end
end
