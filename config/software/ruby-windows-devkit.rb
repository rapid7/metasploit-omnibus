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

  # The "MINGW development toolchain" group above (gcc/binutils/make/...)
  # does not pull in openssl, libxml2, libxslt, zlib, libiconv or xz as
  # dependencies, and none of them are transitive dependencies of each
  # other either (e.g. libxml2 only depends on libiconv/zlib, not xz).
  # Install them all explicitly: metasploit-framework.rb's bundle install
  # step builds nokogiri and the openssl gem against these as system
  # libraries, and its post-bundle-install step copies their DLLs out of
  # embedded/msys64/ucrt64/bin into embedded/bin for the packaged runtime
  # (every gem that links against them needs that at runtime too).
  # --needed makes this a no-op if a later ridk/toolchain step already
  # pulled one of them in.
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc 'pacman --noconfirm -S --needed mingw-w64-ucrt-x86_64-openssl mingw-w64-ucrt-x86_64-libxml2 mingw-w64-ucrt-x86_64-libxslt mingw-w64-ucrt-x86_64-zlib mingw-w64-ucrt-x86_64-libiconv mingw-w64-ucrt-x86_64-xz mingw-w64-ucrt-x86_64-pkgconf'", env: env

  # The openssl and nokogiri gems' extconf.rb check install_dir/embedded/
  # {include,lib} (already on every gem's CFLAGS/LDFLAGS) before ever
  # trying pkg-config, so copy just the headers/import libs for the
  # packages installed above into those directories. Deliberately not a
  # broad -L for the whole msys64/ucrt64/lib directory on global LDFLAGS:
  # that risks the linker picking up an MSYS2 library ahead of a
  # different, matching one elsewhere on LDFLAGS, a CRT mismatch that can
  # break unrelated gems (e.g. ffi, sqlite3) that don't need any of this.
  # Two MSYS2 packaging quirks that plain dir_config/have_library
  # wouldn't paper over on their own, so handled explicitly on copy:
  # zlib's import lib is named libzlib1.dll.a, not libz.a/libz.dll.a as
  # have_library("z", ...) expects; libxml2's headers live a level deeper
  # (include/libxml2/libxml/*.h) than the #include <libxml/parser.h>
  # nokogiri's extconf uses.
  block "Copy MSYS2 openssl/zlib/libxml2/libxslt/libiconv headers and import libs into embedded/{include,lib}" do
    msys_ucrt64 = "#{embedded_dir}/msys64/ucrt64"
    embedded_include = "#{embedded_dir}/include"
    embedded_lib = "#{embedded_dir}/lib"

    FileUtils.mkdir_p("#{embedded_include}/openssl")
    Dir.glob("#{msys_ucrt64}/include/openssl/*").each { |f| FileUtils.cp_r(f, "#{embedded_include}/openssl/") }
    Dir.glob(["#{msys_ucrt64}/lib/libssl*", "#{msys_ucrt64}/lib/libcrypto*"]).each do |f|
      FileUtils.cp(f, "#{embedded_lib}/#{File.basename(f)}")
    end

    FileUtils.cp("#{msys_ucrt64}/include/zlib.h", "#{embedded_include}/zlib.h")
    FileUtils.cp("#{msys_ucrt64}/lib/libzlib1.dll.a", "#{embedded_lib}/libz.dll.a")

    %w[iconv.h libcharset.h localcharset.h].each do |h|
      FileUtils.cp("#{msys_ucrt64}/include/#{h}", "#{embedded_include}/#{h}")
    end
    Dir.glob(["#{msys_ucrt64}/lib/libiconv.*", "#{msys_ucrt64}/lib/libcharset.*"]).each do |f|
      FileUtils.cp(f, "#{embedded_lib}/#{File.basename(f)}")
    end

    FileUtils.mkdir_p("#{embedded_include}/libxml")
    Dir.glob("#{msys_ucrt64}/include/libxml2/libxml/*").each do |f|
      FileUtils.cp(f, "#{embedded_include}/libxml/#{File.basename(f)}")
    end
    Dir.glob("#{msys_ucrt64}/lib/libxml2.*").each do |f|
      FileUtils.cp(f, "#{embedded_lib}/#{File.basename(f)}")
    end

    %w[libxslt libexslt].each do |name|
      FileUtils.mkdir_p("#{embedded_include}/#{name}")
      Dir.glob("#{msys_ucrt64}/include/#{name}/*").each do |f|
        FileUtils.cp(f, "#{embedded_include}/#{name}/#{File.basename(f)}")
      end
    end
    Dir.glob(["#{msys_ucrt64}/lib/libxslt.*", "#{msys_ucrt64}/lib/libexslt.*"]).each do |f|
      FileUtils.cp(f, "#{embedded_lib}/#{File.basename(f)}")
    end
  end
end
