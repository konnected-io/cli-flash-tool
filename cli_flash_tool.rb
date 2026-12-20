# Konnected flash station console: flash, self-test, pre-register and label boards.
#
#   bundle exec ruby cli_flash_tool.rb          # live
#   bundle exec ruby cli_flash_tool.rb --demo   # simulated boards, nothing flashed/registered/printed

demo = ARGV.delete('--demo')

require 'dotenv'
require 'zebra/zpl'
require 'stringio'
require 'json'
require 'net/http'
require 'open-uri'
require 'active_support'
require 'active_support/core_ext'
require 'aws-sdk-lambda'

Dir.chdir(__dir__)
Dotenv.load

%w[
  config shell ports results_sheet self_test_report generic_preflight gdo_preflight gdo_self_test
  pro_preflight ap_preflight gdo_v1s_preflight gdo_v2s_preflight gdo_v2q_preflight
  console/ui console/app
].each { |file| require_relative "lib/#{file}" }

# zebra-zpl announces every print job on stdout
UI.mute(/Sending file to printer/)

if demo
  require_relative 'lib/console/demo'
  Console::Demo.install!
end
Console::App.new(demo: !!demo).run
