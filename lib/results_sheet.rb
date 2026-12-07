require 'google/apis/sheets_v4'
require 'googleauth'
require 'json'
require 'socket'

# Appends one row per self-tested unit to a shared Google Sheet, and returns
# the row number so a failed unit's label can point at it.
#
# Auth uses Google Application Default Credentials: set
# GOOGLE_APPLICATION_CREDENTIALS in .env to a service account key file, and
# share the sheet with that service account's email as an Editor.
#
# Every row is also appended to self-test-results.jsonl next to this tool, so
# a network or API failure never loses a result.
class ResultsSheet
  SCOPE = 'https://www.googleapis.com/auth/spreadsheets'.freeze
  LOCAL_LOG = File.expand_path('../self-test-results.jsonl', __dir__)

  # Each model's own test columns go between these two groups.
  LEADING_COLUMNS = [
    ['Timestamp',       :timestamp],
    ['Device ID',       :device_id],
    ['Result',          :result],
    ['Failure',         :failure],
    ['Details',         :details],
  ].freeze

  TRAILING_COLUMNS = [
    ['WiFi',            :wifi],
    ['LED / buzzer',    :operator],
    ['Self-test FW',    :selftest_fw],
    ['Stock FW',        :stock_fw],
    ['Batch',           :batch],
    ['Station',         :station],
    ['Repair notes',    :notes],
  ].freeze

  # `test_columns`: [[header, KTEST name], ...] for the model being tested.
  def initialize(sheet_id:, test_columns:, tab: 'Results')
    @sheet_id = sheet_id
    @tab = tab
    @columns = LEADING_COLUMNS + test_columns.map { |header, name| [header, name.to_sym] } + TRAILING_COLUMNS
    @mutex = Mutex.new
    @header_checked = false
  end

  # Returns the 1-based sheet row number, or nil if the sheet couldn't be
  # written (the row is still in the local log).
  def append(row)
    row = { timestamp: Time.now.strftime('%Y-%m-%d %H:%M:%S'), station: Socket.gethostname }.merge(row)
    File.open(LOCAL_LOG, 'a') { |f| f.puts(row.to_json) }
    return nil if @sheet_id.blank?

    @mutex.synchronize do
      ensure_header
      body = Google::Apis::SheetsV4::ValueRange.new(values: [@columns.map { |_, key| row[key].to_s }])
      resp = service.append_spreadsheet_value(
        @sheet_id, "#{@tab}!A1", body,
        value_input_option: 'RAW', insert_data_option: 'INSERT_ROWS'
      )
      # e.g. "Results!A142:O142"
      resp.updates.updated_range[/![A-Z]+(\d+)/, 1]&.to_i
    end
  rescue StandardError => e
    @last_error = e
    nil
  end

  attr_reader :last_error

  private

  def service
    @service ||= Google::Apis::SheetsV4::SheetsService.new.tap do |s|
      s.authorization = Google::Auth.get_application_default([SCOPE])
    end
  end

  # Writes the header into an empty tab. A tab that already has one must have
  # this model's columns: rows under another model's header would land under
  # the wrong names, so refuse (the row is still in the local log).
  def ensure_header
    return if @header_checked

    headers = @columns.map(&:first)
    existing = service.get_spreadsheet_values(@sheet_id, "#{@tab}!1:1").values&.first
    if existing.blank?
      body = Google::Apis::SheetsV4::ValueRange.new(values: [headers])
      service.update_spreadsheet_value(@sheet_id, "#{@tab}!A1", body, value_input_option: 'RAW')
    elsif existing.first(headers.size) != headers
      raise "#{@tab} has another model's columns; give this model its own sheet_id / sheet_tab"
    end
    @header_checked = true
  end
end
