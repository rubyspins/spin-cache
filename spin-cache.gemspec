require_relative "lib/spin_cache/version"

Gem::Specification.new do |s|
  s.name = "spin-cache"
  s.version = SpinCache::VERSION
  s.summary = "A small cache in its own disposable SQLite file, for CRuby and Spinel"
  s.description = "read, write, fetch, delete and prune String values per namespace, with " \
                  "millisecond TTLs, on spin-off. Compiles natively with Spinel."
  s.authors = ["SpinCache contributors"]
  s.license = "MIT"
  s.homepage = "https://github.com/rubyspins/spin-cache"
  s.metadata = { "changelog_uri" => "https://github.com/rubyspins/spin-cache/blob/main/CHANGELOG.md",
                "source_code_uri" => "https://github.com/rubyspins/spin-cache",
"rubygems_mfa_required" => "true" }
  s.files = Dir["lib/**/*.rb"] + Dir["sig/**/*.rbs"] + ["spin_cache.rb", "spin-cache.rb", "README.md", "LICENSE", "CHANGELOG.md"]
  s.required_ruby_version = ">= 3.4"
  # 0.8.3 fixed a native connection left locked out of writing after a busy write.
  s.add_dependency "spin-off", ">= 0.8.3", "< 1"
  # rbs -I sig validate checks the signatures in sig/ (CI runs it).
  s.add_development_dependency "rbs", ">= 3.4", "< 5"
end
