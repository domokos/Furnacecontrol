# frozen_string_literal: true

require 'rake/testtask'

# The simulation tests of the heating logic - no hardware is needed
Rake::TestTask.new(:test) do |t|
  t.libs << 'test'
  t.test_files = FileList['test/test_*.rb']
  t.warning = false
end

task default: :test
