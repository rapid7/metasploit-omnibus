#
# This file is used to configure the metasploit project. It contains
# some minimal configuration examples for working with Omnibus. For a full list
# of configurable options, please see the documentation for +omnibus/config.rb+.
#

# Build internally
# ------------------------------
# By default, Omnibus uses system folders (like +/var+ and +/opt+) to build and
# cache components. If you would to build everything internally, you can
# uncomment the following options. This will prevent the need for root
# permissions in most cases.
#
# Uncomment this line to change the default base directory to "local"
# -------------------------------------------------------------------
# base_dir './local'

#
# Alternatively you can tune the individual values
# ------------------------------------------------
 cache_dir     './local/cache'
 git_cache_dir './local/cache/git_cache'
 source_dir    './local/src'
 build_dir     './local/build'
# package_dir   './local/omnibus/pkg'
# package_tmp   './local/omnibus/pkg-tmp'

# Disable git caching
# ------------------------------
use_git_caching false

# Enable S3 asset caching
# ------------------------------
# use_s3_caching true
# s3_access_key  ENV['AWS_ACCESS_KEY_ID']
# s3_secret_key  ENV['AWS_SECRET_ACCESS_KEY']
# s3_bucket      ENV['AWS_S3_BUCKET']

# Customize compiler bits
# ------------------------------
# solaris_compiler 'gcc'
# build_retries 5 uses an exponential backoff (5s, 10s, 20s, 40s...) that
# would burn through most of a 180-minute job timeout sleeping rather than
# actually retrying by around the 10th attempt. See metasploit-framework.rb
# for a tighter, fixed-delay retry loop used for the Windows bundle install
# specifically instead.
# build_retries 5
# fetcher_read_timeout 120

# Load additional software
# ------------------------------
# software_gems ['omnibus-software', 'my-company-software']
# local_software_dirs ['/path/to/local/software']

# The default arch is :x64 on 64-bit build machines
windows_arch :x64
