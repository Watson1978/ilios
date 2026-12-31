# frozen_string_literal: true

require_relative 'lib/ilios/version'

Gem::Specification.new do |spec|
  spec.name = 'ilios'
  spec.version = Ilios::VERSION
  spec.authors = ['Watson']
  spec.email = ['watson1978@gmail.com']

  spec.summary = 'Cassandra driver written by C language'
  spec.description = 'Cassandra driver written by C language'
  spec.homepage = 'https://github.com/Watson1978/ilios'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.4.0'

  spec.requirements << 'cmake'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = 'https://github.com/Watson1978/ilios'
  spec.metadata['bug_tracker_uri'] = 'https://github.com/Watson1978/ilios/issues'
  spec.metadata['documentation_uri'] = "https://www.rubydoc.info/gems/ilios/#{Ilios::VERSION}"
  spec.metadata['changelog_uri'] = 'https://github.com/Watson1978/ilios/blob/main/CHANGELOG.md'
  spec.metadata['rubygems_mfa_required'] = 'true'

  # Specify which files should be added to the gem when it is released.
  # The `git ls-files -z` loads the files in the RubyGem that have been added into git.
  spec.files = IO.popen(%w[git ls-files -z -- ext lib sig *.md LICENSE .yardopts], chdir: __dir__) do |ls|
    ls.readlines("\x0", chomp: true)
  end
  spec.require_paths = ['lib']
  spec.extensions << 'ext/ilios/extconf.rb'

  spec.add_dependency('mini_portile2', '~> 2.8', '>= 2.8.7')
end
