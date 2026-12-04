# frozen_string_literal: true

source 'https://rubygems.org'

gem 'finite_machine'
gem 'robustthread'

# Needed on the controller host only: serial bus and heat pump Modbus access
group :hardware, optional: true do
  gem 'rmodbus'
  gem 'serialport'
end

# Needed on the controller host only: the REST API
group :restapi, optional: true do
  gem 'sinatra'
  gem 'thin'
end

group :test do
  gem 'logger'
  gem 'rake'
  gem 'test-unit'
end
