# Endpoint files, crash reports and traces go to the user's cache directory. One of this run's
# own keeps the tests out of it, and the apps the developer has running out of the tests. On Linux
# only: macOS and Windows have no such variable.
cache = Path.join(System.tmp_dir!(), "hob_dev-test-#{System.pid()}")
System.put_env("XDG_CACHE_HOME", cache)
ExUnit.after_suite(fn _results -> File.rm_rf!(cache) end)

# `test/e2e` starts real hob apps: see "End-to-end tests" in AGENTS.md.
ExUnit.start(exclude: [:e2e])
